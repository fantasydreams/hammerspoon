local tests = {}

local function test(name, fn)
  tests[#tests + 1] = {name = name, run = fn}
end

local function equal(actual, expected, message)
  assert(actual == expected, (message or "unexpected value") ..
    ": expected " .. tostring(expected) .. ", got " .. tostring(actual))
end

local function newHarness()
  local h = {
    now = 0, timers = {}, tasks = {}, alerts = {}, visibleAlerts = {}, logs = {}, apps = {}, accesses = {},
    watchers = {}, maxCallbackDuration = 0,
  }

  function h:runCallback(callback, ...)
    local startedAt = self.now
    callback(...)
    self.maxCallbackDuration = math.max(self.maxCallbackDuration, self.now - startedAt)
  end

  function h:advance(seconds)
    local target = self.now + seconds
    while true do
      local nextTimer
      for _, candidate in ipairs(self.timers) do
        if candidate.active and candidate.at <= target and (not nextTimer or candidate.at < nextTimer.at) then
          nextTimer = candidate
        end
      end
      if not nextTimer then break end
      self.now = math.max(self.now, nextTimer.at)
      nextTimer.active = false
      self:runCallback(nextTimer.callback)
    end
    self.now = math.max(self.now, target)
  end

  function h:setFrontmost(app, notify)
    if self.frontmost == app then return end
    self.frontmost = app
    if notify == false then return end
    for _, watcher in ipairs(self.watchers) do
      if watcher.active then watcher.callback(app and app:name(), 1, app) end
    end
  end

  function h:activeWatchers()
    local count = 0
    for _, watcher in ipairs(self.watchers) do
      if watcher.active then count = count + 1 end
    end
    return count
  end

  function h:activeTimers()
    local count = 0
    for _, candidate in ipairs(self.timers) do
      if candidate.active then count = count + 1 end
    end
    return count
  end

  function h:alertCount(text)
    local count = 0
    for _, message in ipairs(self.alerts) do
      if message == text then count = count + 1 end
    end
    return count
  end

  local function access(element, operation)
    h.accesses[#h.accesses + 1] = {timeout = element.timeout, operation = operation}
    if element.delay then
      local elapsed = math.min(element.delay, element.timeout or element.delay)
      h.now = h.now + elapsed
      if elapsed < element.delay then return false end
    end
    return true
  end

  function h:addApp(name, bundleID)
    local app = {
      appName = name, appID = bundleID, processID = #self.apps + 1, windows = {}, hidden = false,
      activations = 0, axActivations = 0,
    }
    function app:name() return self.appName end
    function app:bundleID() return self.appID end
    function app:pid() return self.processID end
    function app:isFrontmost() return h.frontmost == self end
    function app:isHidden() return self.hidden end
    function app:unhide() self.hidden = false; return true end
    function app:activate()
      self.activations = self.activations + 1
      if self.rejectActivation then return false end
      h:setFrontmost(self)
      return true
    end
    function app:allWindows()
      access(self, "allWindows")
      return self.windows
    end
    function app:focusedWindow() return self.focused end
    function app:mainWindow() return self.main end

    local root = {}
    function root:setTimeout(value)
      if self.failTimeout then return nil, "cannot set timeout" end
      self.timeout = value
      return self
    end
    function root:attributeValue(attribute)
      if not access(self, attribute) then return nil, "AX messaging timeout" end
      if attribute == "AXWindows" then return app.windows end
      if attribute == "AXFocusedWindow" then return app.focused end
      if attribute == "AXMainWindow" then return app.main end
    end
    function root:setAttributeValue(attribute, value)
      if not access(self, attribute) then return nil, "AX messaging timeout" end
      if attribute == "AXFrontmost" and value then
        app.axActivations = app.axActivations + 1
        if app.rejectActivation then return nil, "activation temporarily unavailable" end
        if not app.ignoreActivation then h:setFrontmost(app) end
      end
      if self.onSet then self.onSet(attribute, value) end
      return self
    end
    app.element = root
    self.apps[#self.apps + 1] = app
    return app
  end

  function h:addWindow(app, options)
    options = options or {}
    local win = {
      windowRole = options.role or "AXWindow",
      windowSubrole = options.subrole or "AXStandardWindow",
      minimized = options.minimized or false,
      focusCalls = 0,
      restoreCalls = 0,
    }
    function win:setTimeout(value)
      if self.failTimeout then return nil, "cannot set timeout" end
      self.timeout = value
      return self
    end
    function win:attributeValue(attribute)
      if not access(self, attribute) then return nil, "AX messaging timeout" end
      if attribute == "AXRole" then return self.windowRole end
      if attribute == "AXSubrole" then return self.windowSubrole end
      if attribute == "AXMinimized" then return self.minimized end
    end
    function win:setAttributeValue(attribute, value)
      if not access(self, attribute) then return nil, "AX messaging timeout" end
      if attribute == "AXMinimized" and not value then
        self.restoreCalls = self.restoreCalls + 1
        if self.throwRestore then error("window was destroyed") end
        if not self.ignoreRestore then self.minimized = false end
      end
      if attribute == "AXMain" and value then app.main = self end
      return self
    end
    function win:performAction(action)
      if not access(self, action) then return nil, "AX messaging timeout" end
      equal(action, "AXRaise")
      self.focusCalls = self.focusCalls + 1
      if self.throwFocus then error("AX focus error") end
      if not self.ignoreFocus then app.focused = self end
      return self
    end
    function win:isMinimized() return self.minimized end
    function win:unminimize() return self:setAttributeValue("AXMinimized", false) end
    function win:focus()
      h.frontmost = app
      self:performAction("AXRaise")
      return self
    end
    app.windows[#app.windows + 1] = win
    app.main = app.main or win
    return win
  end

  local modules = {
    ["hs.application"] = {
      runningApplications = function() return h.apps end,
      applicationsForBundleID = function(bundleID)
        local matches = {}
        for _, app in ipairs(h.apps) do
          if app.appID == bundleID then matches[#matches + 1] = app end
        end
        return matches
      end,
      frontmostApplication = function() return h.frontmost end,
      watcher = {
        activated = 1,
        new = function(callback)
          local watcher = {callback = callback, active = false}
          function watcher:start() self.active = true; return self end
          function watcher:stop() self.active = false; return self end
          h.watchers[#h.watchers + 1] = watcher
          return watcher
        end,
      },
    },
    ["hs.axuielement"] = {applicationElement = function(app) return app.element end},
    ["hs.timer"] = {
      absoluteTime = function() return h.now * 1e9 end,
      secondsSinceEpoch = function() return h.now end,
      doAfter = function(seconds, callback)
        local t = {at = h.now + seconds, callback = callback, active = true}
        function t:stop() self.active = false end
        h.timers[#h.timers + 1] = t
        return t
      end,
    },
    ["hs.alert"] = {
      show = function(message)
        h.alerts[#h.alerts + 1] = message
        local id = tostring(#h.alerts)
        h.visibleAlerts[id] = message
        return id
      end,
      closeSpecific = function(id) h.visibleAlerts[id] = nil end,
    },
    ["hs.logger"] = {
      new = function(id, level)
        h.loggerID, h.loggerLevel = id, level
        local function capture(severity)
          return function(format, ...)
            h.logs[#h.logs + 1] = {level = severity, message = string.format(format, ...)}
          end
        end
        return {f = capture("info"), wf = capture("warning")}
      end,
    },
    ["hs.task"] = {
      new = function(path, callback, args)
        if h.failNew then return nil end
        local t = {path = path, callback = callback, originalCallback = callback, args = args, running = false,
          terminations = 0}
        function t:start()
          if h.failStart then return false end
          self.running = true
          return self
        end
        function t:isRunning() return self.running end
        function t:setCallback(fn) self.callback = fn end
        function t:terminate()
          self.terminations = self.terminations + 1
          self.running = false
          if h.callbackOnTerminate and self.callback then self.callback(15, "", "terminated") end
          return self
        end
        function t:complete(code, stderr)
          self.running = false
          if self.callback then h:runCallback(self.callback, code or 0, "", stderr or "") end
        end
        function t:lateExit(code)
          self.running = false
          self.originalCallback(code, "", "late exit")
        end
        h.tasks[#h.tasks + 1] = t
        return t
      end,
    },
  }
  h.modules = modules
  local environment = setmetatable({require = function(name) return assert(modules[name], name) end}, {__index = _G})
  h.launcher = assert(loadfile("modules/applaunch.lua", "t", environment))()
  return h
end

test("open starts before any AX query", function()
  local h = newHarness()
  h:addWindow(h:addApp("企业微信", "wecom"))
  h.launcher.launchOrFocus("企业微信", "wecom")
  equal(#h.tasks, 1)
  equal(h.tasks[1].running, true)
  equal(#h.accesses, 0, "hotkey callback must not perform AX queries")
end)

test("cold launch waits for an actual focused window", function()
  local h = newHarness()
  h.launcher.launchOrFocus("企业微信", "wecom")
  h.tasks[1]:complete()
  local app = h:addApp("企业微信", "wecom")
  h:advance(0.4)
  assert(h:activeTimers() > 0, "process activation must not finish the request")
  equal(h:alertCount("企业微信"), 0)
  local win = h:addWindow(app)
  h:advance(0.7)
  equal(app.focused, win)
  equal(h:alertCount("企业微信"), 1)
  equal(h:activeTimers(), 0)
end)

test("focus exceptions are retried instead of treated as success", function()
  local h = newHarness()
  local app = h:addApp("企业微信", "wecom")
  local win = h:addWindow(app)
  win.throwFocus = true
  h.launcher.launchOrFocus("企业微信", "wecom")
  h.tasks[1]:complete()
  h:advance(0.4)
  assert(h:activeTimers() > 0)
  equal(h:alertCount("企业微信"), 0)
  win.throwFocus = false
  h:advance(0.7)
  equal(app.focused, win)
  equal(h:activeTimers(), 0)
end)

test("an accepted focus action is not proof of focus", function()
  local h = newHarness()
  local app = h:addApp("企业微信", "wecom")
  local win = h:addWindow(app)
  win.ignoreFocus = true
  h.launcher.launchOrFocus("企业微信", "wecom")
  h.tasks[1]:complete()
  assert(h:activeTimers() > 0)
  equal(h:alertCount("企业微信"), 0)
  win.ignoreFocus = false
  h:advance(0.7)
  equal(app.focused, win)
  equal(h:activeTimers(), 0)
end)

test("Finder desktop does not hide a minimized document window", function()
  local h = newHarness()
  local app = h:addApp("访达", "com.apple.finder")
  local desktop = h:addWindow(app, {role = "AXScrollArea", subrole = "AXUnknown"})
  local document = h:addWindow(app, {minimized = true})
  h.launcher.launchOrFocus("Finder", "com.apple.finder")
  h.tasks[1]:complete()
  h:advance(0.7)
  equal(desktop.focusCalls, 0)
  equal(document.minimized, false)
  equal(app.focused, document)
end)

test("auxiliary windows are skipped", function()
  local h = newHarness()
  local app = h:addApp("企业微信", "wecom")
  local auxiliary = h:addWindow(app, {subrole = "AXFloatingWindow"})
  local main = h:addWindow(app)
  h.launcher.launchOrFocus("企业微信", "wecom")
  h.tasks[1]:complete()
  h:advance(0.7)
  equal(auxiliary.focusCalls, 0)
  equal(app.focused, main)
end)

test("the last focused usable window wins over enumeration order", function()
  local h = newHarness()
  local app = h:addApp("Chrome", "chrome")
  local first = h:addWindow(app)
  local focused = h:addWindow(app)
  app.focused = focused
  h.launcher.launchOrFocus("Chrome", "chrome")
  h.tasks[1]:complete()
  h:advance(0.7)
  equal(first.focusCalls, 0)
  equal(app.focused, focused)
end)

test("dialog windows remain valid focus targets", function()
  local h = newHarness()
  local app = h:addApp("Example", "example")
  local dialog = h:addWindow(app, {subrole = "AXDialog"})
  h.launcher.launchOrFocus("Example", "example")
  h.tasks[1]:complete()
  h:advance(0.7)
  equal(app.focused, dialog)
  equal(h:activeTimers(), 0)
end)

test("minimize restoration must be observed", function()
  local h = newHarness()
  local app = h:addApp("Example", "example")
  local win = h:addWindow(app, {minimized = true})
  win.ignoreRestore = true
  h.launcher.launchOrFocus("Example", "example")
  h.tasks[1]:complete()
  assert(h:activeTimers() > 0)
  equal(h:alertCount("Example"), 0)
  win.ignoreRestore = false
  h:advance(0.7)
  equal(win.minimized, false)
  equal(h:activeTimers(), 0)
end)

test("a hidden app is unhidden before successful completion", function()
  local h = newHarness()
  local app = h:addApp("Example", "example")
  local win = h:addWindow(app)
  app.hidden = true
  h.launcher.launchOrFocus("Example", "example")
  h.tasks[1]:complete()
  h:advance(0.7)
  equal(app.hidden, false)
  equal(app.focused, win)
  equal(h:activeTimers(), 0)
end)

test("same pending target is coalesced beyond the old cooldown", function()
  local h = newHarness()
  h.launcher.launchOrFocus("Example", "example")
  h:advance(2)
  h.launcher.launchOrFocus("Example", "example")
  equal(#h.tasks, 1)
  h:advance(6.1)
  equal(h:alertCount("启动超时: Example"), 1, "repeat must not extend the timeout indefinitely")
end)

test("switching targets cancels the old task and ignores its queued callback", function()
  local h = newHarness()
  h.callbackOnTerminate = true
  local appA = h:addApp("A", "a")
  local winA = h:addWindow(appA)
  local appB = h:addApp("B", "b")
  local winB = h:addWindow(appB)
  h.launcher.launchOrFocus("A", "a")
  local oldTask = h.tasks[1]
  h.launcher.launchOrFocus("B", "b")
  equal(oldTask.terminations, 1)
  oldTask:lateExit(0)
  equal(winA.focusCalls, 0)
  h.tasks[2]:complete()
  h:advance(0.7)
  equal(appB.focused, winB)
  equal(h:activeTimers(), 0)
  equal(h:alertCount("启动失败: A"), 0)
end)

test("A B A switches keep only the final request active", function()
  local h = newHarness()
  h.launcher.launchOrFocus("A", "a")
  h.launcher.launchOrFocus("B", "b")
  h.launcher.launchOrFocus("A", "a")
  equal(#h.tasks, 3)
  equal(h.tasks[1].terminations, 1)
  equal(h.tasks[2].terminations, 1)
  h.tasks[1]:lateExit(1)
  h.tasks[2]:lateExit(0)
  local app = h:addApp("A", "a")
  local win = h:addWindow(app)
  h.tasks[3]:complete()
  h:advance(0.7)
  equal(app.focused, win)
  equal(h:alertCount("A"), 1)
  equal(h:alertCount("启动失败: A"), 0)
end)

test("timeout terminates open and produces only one terminal notification", function()
  local h = newHarness()
  h.launcher.launchOrFocus("Example", "example")
  local t = h.tasks[1]
  h:advance(8.1)
  equal(t.terminations, 1)
  equal(h:activeTimers(), 0)
  equal(h:alertCount("启动超时: Example"), 1)
  t:lateExit(1)
  equal(h:alertCount("启动失败: Example"), 0)
  equal(h:alertCount("启动超时: Example"), 1)
end)

test("late success after timeout cannot focus an app", function()
  local h = newHarness()
  h.launcher.launchOrFocus("Example", "example")
  h:advance(8.1)
  local app = h:addApp("Example", "example")
  local win = h:addWindow(app)
  h.tasks[1]:lateExit(0)
  equal(win.focusCalls, 0)
  equal(h:activeTimers(), 0)
end)

for _, failure in ipairs({"failNew", "failStart", "exit"}) do
  test("task failure is cleaned up: " .. failure, function()
    local h = newHarness()
    h.failNew = failure == "failNew"
    h.failStart = failure == "failStart"
    h.launcher.launchOrFocus("Example", "example")
    if failure == "exit" then h.tasks[1]:complete(1, "application not found") end
    equal(h:alertCount("启动失败: Example"), 1)
    equal(h:activeTimers(), 0)
    h:advance(9)
    equal(h:alertCount("启动超时: Example"), 0)
  end)
end

test("process without usable windows times out, not succeeds", function()
  local h = newHarness()
  h:addWindow(h:addApp("Example", "example"), {subrole = "AXFloatingWindow"})
  h.launcher.launchOrFocus("Example", "example")
  h.tasks[1]:complete()
  h:advance(8.1)
  equal(h:alertCount("Example"), 0)
  equal(h:alertCount("启动超时: Example"), 1)
  equal(h:activeTimers(), 0)
end)

test("bundle IDs are authoritative even when names match", function()
  local h = newHarness()
  local wrong = h:addWindow(h:addApp("QQ", "qqmusic"))
  local app = h:addApp("本地化名称", "qq")
  local correct = h:addWindow(app)
  h.launcher.launchOrFocus("QQ", "qq")
  equal(table.concat(h.tasks[1].args, " "), "-g -b qq")
  h.tasks[1]:complete()
  h:advance(0.7)
  equal(wrong.focusCalls, 0)
  equal(app.focused, correct)
end)

test("missing bundle IDs retain exact case-insensitive name matching", function()
  local h = newHarness()
  local wrong = h:addWindow(h:addApp("Cursor Helper", "helper"))
  local app = h:addApp("cursor", "cursor")
  local correct = h:addWindow(app)
  h.launcher.launchOrFocus("Cursor")
  equal(table.concat(h.tasks[1].args, " "), "-g -a Cursor")
  h.tasks[1]:complete()
  h:advance(0.7)
  equal(wrong.focusCalls, 0)
  equal(app.focused, correct)
end)

test("AX operations have local timeouts and a bounded per-poll budget", function()
  local h = newHarness()
  local app = h:addApp("Example", "example")
  app.element.delay = 0.08
  for _ = 1, 20 do
    h:addWindow(app, {subrole = "AXFloatingWindow"}).delay = 0.08
  end
  h.launcher.launchOrFocus("Example", "example")
  local startedAt = h.now
  h.tasks[1]:complete()
  assert(h.now - startedAt <= 0.251, "one poll must not consume seconds on AX calls")
  assert(#h.accesses > 0)
  for _, call in ipairs(h.accesses) do
    assert(call.timeout and call.timeout > 0 and call.timeout <= 0.2, "missing local AX timeout")
  end
  assert(h:activeTimers() > 0)
end)

test("failure to set AX timeout does not allow unbounded queries", function()
  local h = newHarness()
  local app = h:addApp("Example", "example")
  local win = h:addWindow(app)
  app.element.failTimeout = true
  h.launcher.launchOrFocus("Example", "example")
  h.tasks[1]:complete()
  equal(#h.accesses, 0)
  assert(h:activeTimers() > 0)
  app.element.failTimeout = false
  h:advance(0.7)
  equal(app.focused, win)
  equal(h:activeTimers(), 0)
end)

test("a completed target can be reopened on the next key press", function()
  local h = newHarness()
  h:addWindow(h:addApp("Example", "example"))
  h.launcher.launchOrFocus("Example", "example")
  h.tasks[1]:complete()
  h:advance(0.7)
  h.launcher.launchOrFocus("Example", "example")
  equal(#h.tasks, 2)
  h.tasks[2]:complete()
  h:advance(0.7)
  equal(h:activeTimers(), 0)
end)

test("main window takes priority when no window was focused", function()
  local h = newHarness()
  local app = h:addApp("Example", "example")
  local first = h:addWindow(app)
  local main = h:addWindow(app)
  app.main = main
  h.launcher.launchOrFocus("Example", "example")
  h.tasks[1]:complete()
  h:advance(0.7)
  equal(first.focusCalls, 0)
  equal(app.focused, main)
end)

test("a queued poll from a cancelled request cannot rearm itself", function()
  local h = newHarness()
  h.launcher.launchOrFocus("A", "a")
  h.tasks[1]:complete()
  local queuedPoll = h.timers[#h.timers].callback
  h.launcher.launchOrFocus("B", "b")
  local timerCount = #h.timers
  queuedPoll()
  equal(#h.timers, timerCount)
  h:advance(8.1)
  equal(h:alertCount("启动超时: A"), 0)
  equal(h:alertCount("启动超时: B"), 1)
  equal(h:activeTimers(), 0)
end)

test("activation can make a previously unavailable window discoverable", function()
  local h = newHarness()
  local app = h:addApp("企业微信", "wecom")
  local win
  app.element.onSet = function(attribute)
    if attribute == "AXFrontmost" and not win then win = h:addWindow(app) end
  end
  h.launcher.launchOrFocus("企业微信", "wecom")
  h.tasks[1]:complete()
  equal(h:alertCount("企业微信"), 0)
  h:advance(0.7)
  equal(app.focused, win)
  equal(h:alertCount("企业微信"), 1)
  equal(h:activeTimers(), 0)
end)

test("terminal notifications replace only their own progress alert", function()
  local h = newHarness()
  h.visibleAlerts.external = "unrelated alert"
  h.launcher.launchOrFocus("Example", "example")
  equal(h:alertCount("Example 启动中..."), 1)
  local progressID = tostring(#h.alerts)
  h:addWindow(h:addApp("Example", "example"))
  h.tasks[1]:complete()
  h:advance(0.7)
  equal(h.visibleAlerts[progressID], nil)
  equal(h.visibleAlerts.external, "unrelated alert")
  equal(h:alertCount("Example"), 1)
  h:advance(9)
  equal(h:alertCount("启动超时: Example"), 0)
end)

for _, entry in ipairs({
  {name = "QQMusic", localized = "QQ音乐", bundleID = "com.tencent.QQMusicMac"},
  {name = "WeChat", localized = "微信", bundleID = "com.tencent.xinWeChat"},
  {name = "企业微信", localized = "企业微信", bundleID = "com.tencent.WeWorkMac"},
}) do
  test("running app never shows startup progress: " .. entry.name, function()
    local h = newHarness()
    local app = h:addApp(entry.localized, entry.bundleID)
    h.launcher.launchOrFocus(entry.name, entry.bundleID)
    equal(#h.alerts, 0)
    h:advance(0.2)
    h.launcher.launchOrFocus(entry.name, entry.bundleID)
    h:advance(0.5)
    equal(h:alertCount(entry.name .. " 启动中..."), 0)
    equal(h:alertCount(entry.name .. " 聚焦中..."), 1)
    equal(#h.tasks, 1)
    equal(#h.accesses, 0, "checking the process must not query AX windows")
    local win = h:addWindow(app)
    h.tasks[1]:complete()
    h:advance(0.7)
    equal(app.focused, win)
    equal(h:alertCount(entry.name), 1)
    equal(h:activeWatchers(), 0)
  end)
end

test("cold launch shows progress immediately and replaces it on success", function()
  local h = newHarness()
  h.launcher.launchOrFocus("Example", "example")
  equal(#h.alerts, 1)
  equal(h.alerts[1], "Example 启动中...")
  h:advance(0.1)
  h:addWindow(h:addApp("Example", "example"))
  h.tasks[1]:complete()
  h:advance(0.7)
  equal(#h.alerts, 2)
  equal(h.alerts[2], "Example")
  equal(h.visibleAlerts["1"], nil)
  equal(h:activeTimers(), 0)
end)

test("repeated cold presses refresh progress without restarting open", function()
  local h = newHarness()
  h.launcher.launchOrFocus("Example", "example")
  equal(h.alerts[1], "Example 启动中...")
  h:advance(0.2)
  h.launcher.launchOrFocus("Example", "example")
  equal(#h.tasks, 1)
  equal(#h.alerts, 2)
  equal(h.alerts[2], "Example 启动中...")
  equal(h.visibleAlerts["1"], nil)
  equal(h.visibleAlerts["2"], "Example 启动中...")
end)

test("repeated presses after the process starts do not show startup progress again", function()
  local h = newHarness()
  h.launcher.launchOrFocus("Example", "example")
  equal(h.alerts[1], "Example 启动中...")
  h:advance(0.2)
  h:addApp("Example", "example")
  h.launcher.launchOrFocus("Example", "example")
  h:advance(0.5)
  equal(h:alertCount("Example 启动中..."), 1)
  equal(h:alertCount("Example 聚焦中..."), 1)
  equal(h.visibleAlerts["1"], nil)
  equal(#h.tasks, 1)
end)

test("running apps without a bundle ID also suppress startup progress", function()
  local h = newHarness()
  h:addApp("cursor", "cursor")
  h.launcher.launchOrFocus("Cursor")
  h:advance(0.5)
  equal(#h.alerts, 0)
end)

test("cancelling a request closes its progress notification", function()
  local h = newHarness()
  h.launcher.launchOrFocus("A", "a")
  equal(h.visibleAlerts["1"], "A 启动中...")
  h:advance(0.2)
  h.launcher.launchOrFocus("B", "b")
  equal(h.visibleAlerts["1"], nil)
  equal(h.visibleAlerts["2"], "B 启动中...")
  h:advance(0.5)
  equal(#h.alerts, 2)
end)

test("a failed request replaces its progress with the failure notification", function()
  local h = newHarness()
  h.launcher.launchOrFocus("Example", "example")
  equal(h.alerts[1], "Example 启动中...")
  h.tasks[1]:complete(1)
  h:advance(0.5)
  equal(#h.alerts, 2)
  equal(h.alerts[2], "启动失败: Example")
  equal(h.visibleAlerts["1"], nil)
  equal(h:activeTimers(), 0)
end)

test("running GUI app waits for its delayed reopen window", function()
  local h = newHarness()
  local app = h:addApp("企业微信", "wecom")
  h.launcher.launchOrFocus("企业微信", "wecom")
  h.tasks[1]:complete()
  h:advance(2)
  equal(h:alertCount("企业微信"), 0)
  assert(h:activeTimers() > 0)
  local win = h:addWindow(app)
  h:advance(1)
  equal(app.focused, win)
  equal(h:alertCount("企业微信"), 1)
end)

test("cold GUI startup longer than one second still waits for a window", function()
  local h = newHarness()
  h.launcher.launchOrFocus("QQMusic", "music")
  local app = h:addApp("QQMusic", "music")
  h.tasks[1]:complete()
  h:advance(3)
  equal(h:alertCount("QQMusic"), 0)
  local win = h:addWindow(app)
  h:advance(1)
  equal(app.focused, win)
  equal(h:alertCount("QQMusic"), 1)
end)

test("failed activation can recover without waiting for timeout", function()
  local h = newHarness()
  local browser = h:addApp("Browser", "browser")
  local app = h:addApp("Example", "example")
  h:setFrontmost(browser)
  h:addWindow(app)
  app.rejectActivation = true
  h.launcher.launchOrFocus("Example", "example")
  h.tasks[1]:complete()
  h:advance(0.2)
  equal(h:alertCount("Example"), 0)
  app.rejectActivation = false
  h:advance(1.5)
  equal(h.frontmost, app)
  equal(h:alertCount("Example"), 1)
  equal(h:alertCount("启动超时: Example"), 0)
end)

test("explicit repeated hotkey retries activation without restarting open", function()
  local h = newHarness()
  local browser = h:addApp("Browser", "browser")
  local app = h:addApp("Example", "example")
  h:setFrontmost(browser)
  h:addWindow(app)
  app.rejectActivation = true
  h.launcher.launchOrFocus("Example", "example")
  h.tasks[1]:complete()
  app.rejectActivation = false
  h.launcher.launchOrFocus("Example", "example")
  h:advance(0.7)
  equal(#h.tasks, 1)
  equal(h.frontmost, app)
  equal(h:alertCount("Example"), 1)
end)

test("user switching away cancels focus and the timeout fallback", function()
  local h = newHarness()
  local browser = h:addApp("Browser", "browser")
  local app = h:addApp("Slow", "slow")
  local win = h:addWindow(app)
  win.ignoreFocus = true
  h:setFrontmost(browser)
  h.launcher.launchOrFocus("Slow", "slow")
  h.tasks[1]:complete()
  h:advance(0.2)
  equal(h.frontmost, app)
  local raises = win.focusCalls
  h:setFrontmost(browser)
  h:advance(9)
  equal(h.frontmost, browser)
  equal(win.focusCalls, raises)
  equal(h:alertCount("启动超时: Slow"), 0)
  equal(h:activeTimers(), 0)
  equal(h:activeWatchers(), 0)
end)

test("switching apps before cold startup completes cancels the request", function()
  local h = newHarness()
  local editor = h:addApp("Editor", "editor")
  local browser = h:addApp("Browser", "browser")
  h:setFrontmost(editor)
  h.launcher.launchOrFocus("Slow", "slow")
  h:setFrontmost(browser)
  local app = h:addApp("Slow", "slow")
  local win = h:addWindow(app)
  h.tasks[1]:lateExit(0)
  h:advance(9)
  equal(h.frontmost, browser)
  equal(win.focusCalls, 0)
  equal(h:activeTimers(), 0)
  equal(h:activeWatchers(), 0)
end)

test("foreground snapshot catches a switch before its watcher event arrives", function()
  local h = newHarness()
  local browser = h:addApp("Browser", "browser")
  local app = h:addApp("Slow", "slow")
  local win = h:addWindow(app)
  win.ignoreFocus = true
  h:setFrontmost(browser)
  h.launcher.launchOrFocus("Slow", "slow")
  h.tasks[1]:complete()
  h:advance(0.2)
  h:setFrontmost(browser, false)
  local raises = win.focusCalls
  h:advance(9)
  equal(h.frontmost, browser)
  equal(win.focusCalls, raises)
  equal(h:alertCount("启动超时: Slow"), 0)
end)

for _, delay in ipairs({0.01, 0.04, 0.08}) do
  test("AX progress survives budget boundaries at " .. delay .. "s per call", function()
    local h = newHarness()
    local app = h:addApp("Example", "example")
    app.element.delay = delay
    local win = h:addWindow(app)
    win.delay = delay
    h.launcher.launchOrFocus("Example", "example")
    h.tasks[1]:complete()
    h:advance(7.8)
    equal(h:alertCount("Example"), 1)
    equal(h:alertCount("启动超时: Example"), 0)
    equal(app.focused, win)
    assert(h.maxCallbackDuration <= 0.101, "AX work must yield within the per-callback budget")
    equal(h:activeTimers(), 0)
    equal(h:activeWatchers(), 0)
  end)
end

test("pending asynchronous focus is verified before resending actions", function()
  local h = newHarness()
  local app = h:addApp("Example", "example")
  local win = h:addWindow(app)
  win.ignoreFocus = true
  h.launcher.launchOrFocus("Example", "example")
  h.tasks[1]:complete()
  h:advance(0.2)
  equal(win.focusCalls, 1)
  app.focused = win
  h:advance(0.3)
  equal(win.focusCalls, 1)
  equal(h:alertCount("Example"), 1)
end)

test("a valid focused window avoids a full AXWindows scan", function()
  local h = newHarness()
  local app = h:addApp("Example", "example")
  local win = h:addWindow(app)
  app.focused = win
  h:setFrontmost(app)
  h.launcher.launchOrFocus("Example", "example")
  h.tasks[1]:complete()
  h:advance(0.7)
  for _, call in ipairs(h.accesses) do
    assert(call.operation ~= "AXWindows", "a valid focused window must use the fast discovery path")
  end
  equal(app.activations, 0, "the unrestricted activate wrapper must not be called")
  equal(win.focusCalls, 0)
  equal(h:alertCount("Example"), 1)
end)

test("timeout never invokes the unrestricted activate wrapper", function()
  local h = newHarness()
  local app = h:addApp("Example", "example")
  h:addWindow(app).ignoreFocus = true
  h.launcher.launchOrFocus("Example", "example")
  h.tasks[1]:complete()
  h:advance(8.1)
  equal(app.activations, 0)
  equal(h:alertCount("启动超时: Example"), 1)
  equal(h:activeWatchers(), 0)
end)

test("late activation events preserve an intervening user app switch", function()
  local h = newHarness()
  local editor = h:addApp("Editor", "editor")
  local browser = h:addApp("Browser", "browser")
  h:setFrontmost(editor)
  h.launcher.launchOrFocus("Slow", "slow")
  local watcher = h.watchers[1]
  h:setFrontmost(browser, false)
  h:setFrontmost(editor, false)
  watcher.callback("Browser", 1, browser)
  watcher.callback("Editor", 1, editor)
  local app = h:addApp("Slow", "slow")
  local win = h:addWindow(app)
  h.tasks[1]:lateExit(0)
  h:advance(9)
  equal(h.frontmost, editor)
  equal(win.focusCalls, 0)
  equal(h:activeTimers(), 0)
  equal(h:activeWatchers(), 0)
end)

test("late poll from before an explicit retry cannot create a second timer chain", function()
  local h = newHarness()
  local app = h:addApp("Example", "example")
  local win = h:addWindow(app)
  win.ignoreFocus = true
  h.launcher.launchOrFocus("Example", "example")
  h.tasks[1]:complete()
  local oldPoll = h.timers[#h.timers].callback
  h.launcher.launchOrFocus("Example", "example")
  local timerCount = #h.timers
  local accessCount = #h.accesses
  oldPoll()
  equal(#h.timers, timerCount)
  equal(#h.accesses, accessCount)
  win.ignoreFocus = false
  h:advance(1)
  equal(h:alertCount("Example"), 1)
  equal(h:activeTimers(), 0)
  equal(h:activeWatchers(), 0)
end)

test("late watcher event from before an explicit retry cannot cancel renewed intent", function()
  local h = newHarness()
  local browser = h:addApp("Browser", "browser")
  local app = h:addApp("Example", "example")
  local win = h:addWindow(app)
  win.ignoreFocus = true
  h:setFrontmost(browser)
  h.launcher.launchOrFocus("Example", "example")
  h.tasks[1]:complete()
  local oldWatcher = h.watchers[1]
  h:setFrontmost(browser, false)
  h.launcher.launchOrFocus("Example", "example")
  oldWatcher.callback("Browser", 1, browser)
  equal(h:activeWatchers(), 1)
  win.ignoreFocus = false
  h:advance(1)
  equal(h.frontmost, app)
  equal(h:alertCount("Example"), 1)
  equal(h:activeWatchers(), 0)
end)

local function hasField(message, field)
  assert(message:find(field, 1, true), "missing log field " .. field .. " in " .. message)
end

local function outcome(h, reason, level)
  local matches = {}
  for _, entry in ipairs(h.logs) do
    if entry.message:find("reason=" .. reason .. " ", 1, true) then matches[#matches + 1] = entry end
  end
  equal(#matches, 1, "one terminal log for " .. reason)
  equal(matches[1].level, level)
  return matches[1].message
end

test("success has one info outcome with request identity and timing", function()
  local h = newHarness()
  h:addWindow(h:addApp("Example", "example"))
  h.launcher.launchOrFocus("Example", "example")
  h.tasks[1]:complete()
  h:advance(1)
  local message = outcome(h, "success", "info")
  hasField(message, "request=1 ")
  hasField(message, 'target="example"')
  hasField(message, "elapsed_ms=")
  hasField(message, "waiting=none ")
  equal(h.loggerID, "applaunch")
  equal(h.loggerLevel, "info")
  equal(#h.logs, 1)
  h.tasks[1]:lateExit(1)
  h:advance(9)
  equal(#h.logs, 1)
end)

test("superseding a target logs once without a cancellation alert", function()
  local h = newHarness()
  h.launcher.launchOrFocus("A", "a")
  h.launcher.launchOrFocus("B", "b")
  local message = outcome(h, "superseded", "info")
  hasField(message, "via=hotkey ")
  hasField(message, 'target="a"')
  hasField(message, 'replacement="id:b"')
  equal(#h.alerts, 2)
  h.tasks[1]:lateExit(1)
  equal(#h.logs, 1)
  h:addWindow(h:addApp("B", "b"))
  h.tasks[2]:complete()
  h:advance(1)
  hasField(outcome(h, "success", "info"), "request=2 ")
  equal(#h.logs, 2)
end)

for _, via in ipairs({"watcher", "snapshot"}) do
  test("foreground cancellation records observed apps via " .. via, function()
    local h = newHarness()
    local editor = h:addApp("Editor", "editor")
    local prompt = h:addApp("Permission prompt", "permission.prompt")
    h:setFrontmost(editor)
    h.launcher.launchOrFocus("Slow", "slow")
    local alertsBefore = #h.alerts
    h:setFrontmost(prompt, via == "watcher")
    if via == "snapshot" then h.tasks[1]:complete() end
    local message = outcome(h, "foreground-changed", "info")
    hasField(message, "via=" .. via .. " ")
    hasField(message, 'from="editor#1"')
    hasField(message, 'to="permission.prompt#2"')
    assert(not message:find("user-switched", 1, true), "the cause must not presume a user action")
    equal(#h.accesses, 0, "diagnostics must not inspect AX windows on cancellation")
    equal(#h.alerts, alertsBefore)
    h.tasks[1]:lateExit(0)
    h:advance(9)
    equal(#h.logs, 1)
  end)
end

test("stalled open times out with a single warning identifying the open phase", function()
  local h = newHarness()
  h.launcher.launchOrFocus("Example", "example")
  h:advance(7)
  equal(#h.logs, 0)
  h:advance(1.1)
  local message = outcome(h, "timeout", "warning")
  hasField(message, "phase=open ")
  hasField(message, "waiting=open-exit ")
  hasField(message, "open_done=false ")
  h.tasks[1]:lateExit(1)
  equal(#h.logs, 1)
end)

for _, failure in ipairs({"task-new", "task-start", "open-exit"}) do
  test("open failure records its source: " .. failure, function()
    local h = newHarness()
    h.failNew = failure == "task-new"
    h.failStart = failure == "task-start"
    h.launcher.launchOrFocus("Example", "example")
    if failure == "open-exit" then h.tasks[1]:complete(7, "application unavailable") end
    local message = outcome(h, "open-failed", "warning")
    hasField(message, "via=" .. failure .. " ")
    if failure == "open-exit" then
      hasField(message, "open_exit=7 ")
      hasField(message, 'error="application unavailable"')
    end
    h:advance(9)
    equal(#h.logs, 1)
  end)
end

test("no usable window is distinguishable from activation failure", function()
  local h = newHarness()
  h:addApp("Example", "example")
  h.launcher.launchOrFocus("Example", "example")
  h.tasks[1]:complete()
  h:advance(7)
  equal(#h.logs, 0)
  h:advance(1.1)
  local message = outcome(h, "timeout", "warning")
  hasField(message, "waiting=usable-window ")
  hasField(message, "ax_failures=0 ")
  equal(#h.logs, 1)
end)

test("ignored AX activation is recorded as unconfirmed foreground, not an AX error", function()
  local h = newHarness()
  local browser = h:addApp("Browser", "browser")
  local app = h:addApp("Example", "example")
  h:addWindow(app)
  h:setFrontmost(browser)
  app.ignoreActivation = true
  h.launcher.launchOrFocus("Example", "example")
  h.tasks[1]:complete()
  h:advance(8.1)
  local message = outcome(h, "timeout", "warning")
  hasField(message, "waiting=frontmost ")
  hasField(message, "ax_failures=0 ")
  equal(app.activations, 0)
  equal(#h.tasks, 1, "diagnostics must not add a fallback activation task")
end)

test("repeated AX activation failures are aggregated without per-poll warnings", function()
  local h = newHarness()
  local app = h:addApp("Example", "example")
  h:addWindow(app)
  app.rejectActivation = true
  h.launcher.launchOrFocus("Example", "example")
  h.tasks[1]:complete()
  h:advance(7)
  assert(app.axActivations > 1)
  equal(#h.logs, 0)
  h:advance(1.1)
  local message = outcome(h, "timeout", "warning")
  hasField(message, "last_failure=ax-activation ")
  hasField(message, 'operation="setAttributeValue:AXFrontmost"')
  hasField(message, 'error="activation temporarily unavailable"')
  assert(tonumber(message:match("ax_failures=(%d+)")) > 1)
  equal(#h.logs, 1)
end)

test("window focus confirmation failure is separate from foreground activation", function()
  local h = newHarness()
  h:addWindow(h:addApp("Example", "example")).ignoreFocus = true
  h.launcher.launchOrFocus("Example", "example")
  h.tasks[1]:complete()
  h:advance(8.1)
  local message = outcome(h, "timeout", "warning")
  hasField(message, "waiting=focused-window ")
  hasField(message, "ax_failures=0 ")
  equal(#h.logs, 1)
end)

test("a recovered AX exception remains an info outcome, not a terminal warning", function()
  local h = newHarness()
  local win = h:addWindow(h:addApp("Example", "example"))
  win.throwFocus = true
  h.launcher.launchOrFocus("Example", "example")
  h.tasks[1]:complete()
  equal(#h.logs, 0)
  win.throwFocus = false
  h:advance(1.5)
  local message = outcome(h, "success", "info")
  hasField(message, "last_failure=ax-action ")
  assert(tonumber(message:match("ax_failures=(%d+)")) >= 1)
  equal(#h.logs, 1)
end)

test("AX read failures keep their failing operation in the outcome", function()
  local h = newHarness()
  local app = h:addApp("Example", "example")
  local original = app.element.attributeValue
  app.element.attributeValue = function(element, attribute)
    if attribute == "AXWindows" then return nil, "AX query denied" end
    return original(element, attribute)
  end
  h.launcher.launchOrFocus("Example", "example")
  h.tasks[1]:complete()
  h:advance(8.1)
  local message = outcome(h, "timeout", "warning")
  hasField(message, "last_failure=ax-query ")
  hasField(message, 'operation="attributeValue:AXWindows"')
  equal(#h.logs, 1)
end)

test("diagnostic error fields are bounded and cannot inject new log lines", function()
  local h = newHarness()
  h.launcher.launchOrFocus("Example", "example")
  h.tasks[1]:complete(1, "bad\n\r\t" .. string.rep("x", 2000))
  local message = outcome(h, "open-failed", "warning")
  assert(not message:find("[%c]"), "the terminal record must be a single line")
  assert(#message < 1200, "error text must not produce unbounded log entries")
  equal(#h.logs, 1)
end)

test("deadline and queued timeout callback share one terminal log", function()
  local h = newHarness()
  h.launcher.launchOrFocus("Example", "example")
  local queuedTimeout = h.timers[1].callback
  h.now = 8.1
  h.tasks[1]:complete()
  hasField(outcome(h, "timeout", "warning"), "via=deadline ")
  queuedTimeout()
  equal(#h.logs, 1)
  equal(h:alertCount("启动超时: Example"), 1)
end)

test("AX timeout setup failures are identified without issuing a query", function()
  local h = newHarness()
  local app = h:addApp("Example", "example")
  app.element.failTimeout = true
  h.launcher.launchOrFocus("Example", "example")
  h.tasks[1]:complete()
  h:advance(8.1)
  hasField(outcome(h, "timeout", "warning"), "last_failure=ax-timeout-setup ")
  equal(#h.accesses, 0)
  equal(#h.logs, 1)
end)

test("explicitly rejected AX actions are logged without claiming a query failure", function()
  local h = newHarness()
  local win = h:addWindow(h:addApp("Example", "example"))
  win.performAction = function() return false end
  h.launcher.launchOrFocus("Example", "example")
  h.tasks[1]:complete()
  h:advance(8.1)
  local message = outcome(h, "timeout", "warning")
  hasField(message, "last_failure=ax-action ")
  hasField(message, 'operation="performAction:AXRaise"')
  hasField(message, 'error="operation rejected"')
  equal(#h.logs, 1)
end)

for _, case in ipairs({
  {name = "short Chinese text", input = "测试错误：企业微信", expected = "测试错误：企业微信"},
  {name = "ASCII limit", input = string.rep("x", 257), expected = string.rep("x", 256)},
  {name = "three-byte character cut", input = string.rep("企", 86), expected = string.rep("企", 85)},
  {name = "two-byte exact boundary", input = string.rep("é", 129), expected = string.rep("é", 128)},
  {name = "four-byte exact boundary", input = string.rep(utf8.char(0x20000), 65),
    expected = string.rep(utf8.char(0x20000), 64)},
  {name = "one byte left", input = string.rep("x", 255) .. "企", expected = string.rep("x", 255)},
  {name = "two bytes left", input = string.rep("x", 254) .. "企", expected = string.rep("x", 254)},
  {name = "three bytes left for four-byte character", input = string.rep("x", 253) .. utf8.char(0x20000),
    expected = string.rep("x", 253)},
  {name = "Chinese ends exactly at limit", input = string.rep("x", 253) .. "企业",
    expected = string.rep("x", 253) .. "企"},
}) do
  test("log field preserves UTF-8: " .. case.name, function()
    local h = newHarness()
    h.launcher.launchOrFocus("Example", "example")
    h.tasks[1]:complete(1, case.input)
    local message = outcome(h, "open-failed", "warning")
    assert(utf8.len(message), "log output contains a partial UTF-8 character")
    hasField(message, "error=" .. string.format("%q", case.expected) .. " ")
    equal(#h.logs, 1)
    equal(h:alertCount("启动失败: Example"), 1)
  end)
end

local function runtimeError()
  error("simulated non-AX failure", 0)
end

for _, case in ipairs({
  {name = "bundle ID lookup", operation = "findExact", phase = "wait-process",
    inject = function(h, _) h.modules["hs.application"].applicationsForBundleID = runtimeError end},
  {name = "application PID", operation = "application:pid", phase = "wait-process",
    inject = function(_, app) app.pid = runtimeError end},
  {name = "AX application element creation", operation = "axuielement.applicationElement", phase = "discover-window",
    inject = function(h, _) h.modules["hs.axuielement"].applicationElement = runtimeError end},
  {name = "foreground confirmation", operation = "application:isFrontmost", phase = "confirm-focus",
    inject = function(_, app) app.isFrontmost = runtimeError end},
  {name = "visibility confirmation", operation = "application:isHidden", phase = "confirm-focus", front = true,
    inject = function(_, app) app.isHidden = runtimeError end},
  {name = "visibility before activation", operation = "application:isHidden", phase = "request-focus",
    inject = function(_, app) app.isHidden = runtimeError end},
  {name = "unhide", operation = "application:unhide", phase = "request-focus",
    inject = function(_, app) app.hidden = true; app.unhide = runtimeError end},
  {name = "foreground before activation", operation = "application:isFrontmost", phase = "request-focus",
    inject = function(_, app)
      local calls = 0
      app.isFrontmost = function()
        calls = calls + 1
        if calls % 2 == 0 then runtimeError() end
        return false
      end
    end},
  {name = "foreground snapshot inside AX guard", operation = "application.frontmostApplication", phase = "discover-window",
    inject = function(h, _)
      h.modules["hs.application"].frontmostApplication = function()
        local _, isMain = coroutine.running()
        if not isMain then runtimeError() end
        return h.frontmost
      end
    end},
}) do
  test("runtime error retains its actual operation: " .. case.name, function()
    local h = newHarness()
    local app = h:addApp("Example", "example")
    h:addWindow(app)
    if case.front then h:setFrontmost(app) end
    h.launcher.launchOrFocus("Example", "example")
    case.inject(h, app)
    h.tasks[1]:complete()
    equal(#h.logs, 0)
    h:advance(8.1)
    local message = outcome(h, "timeout", "warning")
    hasField(message, "last_failure=runtime-error ")
    hasField(message, "failure_phase=" .. case.phase .. " ")
    hasField(message, "operation=" .. string.format("%q", case.operation) .. " ")
    hasField(message, 'error="simulated non-AX failure"')
    hasField(message, "ax_failures=0 ")
    equal(#h.logs, 1)
    equal(h:activeTimers(), 0)
  end)
end

test("name lookup failure keeps its runtime context after recovery", function()
  local h = newHarness()
  local app = h:addApp("Example", "example")
  local win = h:addWindow(app)
  h.launcher.launchOrFocus("Example")
  local original = app.name
  app.name = runtimeError
  h.tasks[1]:complete()
  equal(#h.logs, 0)
  app.name = original
  h:advance(1.5)
  local message = outcome(h, "success", "info")
  hasField(message, "last_failure=runtime-error ")
  hasField(message, 'operation="findExact"')
  hasField(message, "failure_phase=wait-process ")
  equal(app.focused, win)
end)

local failures = 0
for _, case in ipairs(tests) do
  local ok, err = pcall(case.run)
  if ok then
    io.write("PASS ", case.name, "\n")
  else
    failures = failures + 1
    io.write("FAIL ", case.name, "\n  ", tostring(err), "\n")
  end
end
io.write(string.format("\n%d tests, %d failures\n", #tests, failures))
if failures > 0 then os.exit(1) end
