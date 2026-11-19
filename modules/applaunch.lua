-- 异步启动应用并等待窗口获得焦点。open -g 保留 reopen 语义，聚焦由当前请求负责。
local application = require "hs.application"
local axuielement = require "hs.axuielement"
local task        = require "hs.task"
local timer       = require "hs.timer"
local alert       = require "hs.alert"
local log         = require("hs.logger").new("applaunch", "info")

local M = {}
local POLL_INTERVAL = 0.15
local RETRY_INTERVAL = 0.5 -- 聚焦未生效时限频重试，等待期间只确认结果
local READY_TIMEOUT = 8
local AX_TIMEOUT = 0.1 -- 单次辅助功能调用的最长等待时间(秒)
local FOCUS_BUDGET = 0.1 -- 每轮 AX 时间预算，耗尽后保留进度并让出主线程
local BUDGET_EPSILON = 0.001
local LOG_FIELD_LIMIT = 256
local WINDOW_ROLES = {AXStandardWindow = true, AXDialog = true, AXSystemDialog = true}

-- 当前请求持有任务、定时器、观察器和协程；身份校验使迟到回调失效。
local current
local requestSequence = 0

local function now()
  return timer.absoluteTime() / 1e9
end

-- 非AX调用抛错时保留自身操作名；正常返回后还原上下文，避免覆盖真正失败的AX操作。
local function callRuntime(request, operation, fn, ...)
  local previousOperation, previousKind = request.operation, request.operationKind
  request.operation, request.operationKind = operation, "runtime-error"
  local result = fn(...)
  request.operation, request.operationKind = previousOperation, previousKind
  return result
end

local function findExact(appName, bundleID)
  if bundleID then
    return application.applicationsForBundleID(bundleID)[1]
  end
  local target = appName:lower()
  for _, app in ipairs(application.runningApplications()) do
    local name = app:name()
    if name and name:lower() == target then
      return app
    end
  end
end

local function showLaunchProgress(request, feedback)
  local app = findExact(request.appName, request.bundleID)
  if request.alertID then
    alert.closeSpecific(request.alertID, 0)
    request.alertID = nil
  end
  if app then
    -- 应用已在运行: 首次按键不提示(聚焦成功后统一提示), 重复按键时给一次回应,
    -- 否则提示被关掉之后就完全没有反馈了
    if feedback then
      request.alertID = alert.show(request.appName .. " 聚焦中...", 1.2)
    end
    return
  end
  request.alertID = alert.show(request.appName .. " 启动中...", 1.5)
end

local function logField(value)
  if value == nil then value = "-" end
  local text = tostring(value):gsub("[%c]", " ")
  if #text > LOG_FIELD_LIMIT then
    local boundary = utf8.offset(text, 0, LOG_FIELD_LIMIT + 1)
    text = text:sub(1, boundary - 1)
  end
  return string.format("%q", text)
end

local function appTag(app)
  if not app then return "-" end
  return (app:bundleID() or "unknown") .. "#" .. tostring(app:pid())
end

local function recordFailure(request, kind, operation, message)
  request.lastFailure = {kind = kind, operation = operation, message = message, phase = request.phase}
  if kind:sub(1, 3) == "ax-" then request.axFailures = (request.axFailures or 0) + 1 end
end

-- 每个请求只在结束时输出一次；保留失败摘要，不逐轮打印，也不查询窗口标题。
local function logOutcome(request, reason, via)
  local failure = request.lastFailure or {}
  local emit = (reason == "timeout" or reason == "open-failed") and log.wf or log.f
  emit("request=%d reason=%s via=%s target=%s pid=%s elapsed_ms=%d " ..
    "phase=%s waiting=%s open_done=%s open_exit=%s attempts=%d ax_failures=%d " ..
    "last_failure=%s failure_phase=%s operation=%s error=%s from=%s to=%s replacement=%s",
    request.id or 0, reason, via or "-", logField(request.bundleID or request.appName),
    tostring(request.targetPID or "-"), math.floor((now() - (request.startedAt or now())) * 1000),
    request.phase or "open", request.waitingFor or "open-exit", tostring(request.opened == true),
    tostring(request.openExitCode or "-"), request.focusAttempts or 0, request.axFailures or 0,
    failure.kind or "-", failure.phase or "-", logField(failure.operation), logField(failure.message),
    logField(request.changeFrom or request.initialFront), logField(request.changeTo or request.frontmostTag),
    logField(request.replacedBy))
end

local function finish(request, reason, message, via)
  if current ~= request then return end
  current = nil
  for _, field in ipairs({"pollTimer", "timeoutTimer", "watcher"}) do
    if request[field] then
      request[field]:stop()
      request[field] = nil
    end
  end
  request.worker = nil
  if request.task then
    request.task:setCallback(nil)
    if request.task:isRunning() then request.task:terminate() end
    request.task = nil
  end
  if request.alertID then
    alert.closeSpecific(request.alertID, 0)
    request.alertID = nil
  end
  logOutcome(request, reason, via)
  if message then alert.show(message, 2.0) end
end

local function isTarget(request, app)
  if request.bundleID then return app:bundleID() == request.bundleID end
  local name = app:name()
  return name and name:lower() == request.appName:lower()
end

-- 自身激活允许改变前台；切到其他应用视为新的用户意图，包括迟到的观察器事件。
local function checkRequest(request, timeoutSource)
  if current ~= request then return false end
  local front = callRuntime(request, "application.frontmostApplication", application.frontmostApplication)
  if front then
    local pid = callRuntime(request, "application:pid", front.pid, front)
    if pid ~= request.frontmostPID and not isTarget(request, front) then
      request.changeFrom, request.changeTo = request.frontmostTag, appTag(front)
      finish(request, "foreground-changed", nil, "snapshot")
      return false
    end
    if pid ~= request.frontmostPID then request.frontmostTag = appTag(front) end
    request.frontmostPID = pid
  end
  if request.expiresAt and now() >= request.expiresAt then
    finish(request, "timeout", "启动超时: " .. request.appName, timeoutSource or "deadline")
    return false
  end
  return true
end

local function watchFocus(request)
  if request.watcher then request.watcher:stop() end
  local observedPID, observedTag = request.frontmostPID, request.frontmostTag
  local watcher
  watcher = application.watcher.new(function(_, event, app)
    if current ~= request or request.watcher ~= watcher or event ~= application.watcher.activated then return end
    if app then
      local pid = app:pid()
      if pid ~= observedPID and not isTarget(request, app) then
        request.changeFrom, request.changeTo = observedTag, appTag(app)
        finish(request, "foreground-changed", nil, "watcher")
        return
      end
      if pid ~= observedPID then observedTag = appTag(app) end
      observedPID = pid
    end
    checkRequest(request)
  end)
  request.watcher = watcher
  watcher:start()
end

-- 在协程内分片执行 AX 调用，预算耗尽只暂停，不丢弃窗口选择和结果确认的进度。
local function callAX(request, element, method, ...)
  local attribute = ...
  local operation = method .. ":" .. tostring(attribute)
  local kind = method == "attributeValue" and "ax-query" or method == "performAction" and "ax-action"
    or attribute == "AXFrontmost" and "ax-activation" or "ax-window-write"
  local retried = false
  while true do
    if not checkRequest(request) then error("聚焦请求已取消", 0) end
    local remaining = request.sliceDeadline - now()
    if remaining <= BUDGET_EPSILON then
      coroutine.yield(POLL_INTERVAL)
    else
      local timeout = math.min(AX_TIMEOUT, remaining)
      request.operation, request.operationKind = operation, "ax-timeout-setup"
      assert(element:setTimeout(timeout))
      request.operationKind = kind
      local value, err = element[method](element, ...)
      if not checkRequest(request) then error("聚焦请求已取消", 0) end
      if err and timeout < AX_TIMEOUT and now() >= request.sliceDeadline and not retried then
        -- 剩余预算不足造成的失败，在下一轮给同一调用一次完整时间片。
        retried = true
        coroutine.yield(POLL_INTERVAL)
      else
        if err then request.axError = true end
        if err or (method ~= "attributeValue" and not value) then
          recordFailure(request, kind, operation, err or "operation rejected")
        end
        return value, err
      end
    end
  end
end

-- 优先检查焦点窗口和主窗口，只有必要时才查询完整窗口列表。
local function pickWindow(root, call)
  local fallback
  local seen = {}
  local function usable(win)
    if not win then return false end
    for _, previous in ipairs(seen) do
      if previous == win then return false end
    end
    seen[#seen + 1] = win
    if call(win, "attributeValue", "AXRole") ~= "AXWindow"
      or not WINDOW_ROLES[call(win, "attributeValue", "AXSubrole")] then return false end
    local minimized = call(win, "attributeValue", "AXMinimized")
    if minimized == true then fallback = fallback or win end
    return minimized == false
  end
  for _, attribute in ipairs({"AXFocusedWindow", "AXMainWindow"}) do
    local win = call(root, "attributeValue", attribute)
    if usable(win) then return win end
  end
  for _, win in ipairs(call(root, "attributeValue", "AXWindows") or {}) do
    if usable(win) then return win end
  end
  return fallback
end

local function isFocused(request, app, root, win, call)
  request.phase, request.operationKind = "confirm-focus", "runtime-error"
  request.waitingFor = "usable-window"
  if not win then return false end
  request.waitingFor = "frontmost"
  if not callRuntime(request, "application:isFrontmost", app.isFrontmost, app) then return false end
  request.waitingFor = "visible-app"
  if callRuntime(request, "application:isHidden", app.isHidden, app) then return false end
  request.waitingFor = "restored-window"
  if call(win, "attributeValue", "AXMinimized") ~= false then return false end
  request.waitingFor = "focused-window"
  if call(root, "attributeValue", "AXFocusedWindow") ~= win then return false end
  request.waitingFor = "none"
  return true
end

local function applyFocus(request, app, root, win, call)
  if callRuntime(request, "application:isHidden", app.isHidden, app) then
    callRuntime(request, "application:unhide", app.unhide, app)
  end
  if win and call(win, "attributeValue", "AXMinimized") == true then
    call(win, "setAttributeValue", "AXMinimized", false)
  end
  if not callRuntime(request, "application:isFrontmost", app.isFrontmost, app) then
    call(root, "setAttributeValue", "AXFrontmost", true)
  end
  if win then
    call(win, "setAttributeValue", "AXMain", true)
    call(win, "performAction", "AXRaise")
  end
end

local function focusWorker(request)
  local function call(element, method, ...) return callAX(request, element, method, ...) end
  while current == request do
    request.phase, request.waitingFor = "wait-process", "process"
    request.operation, request.operationKind = nil, "runtime-error"
    local app = callRuntime(request, "findExact", findExact, request.appName, request.bundleID)
    request.targetPID = app and callRuntime(request, "application:pid", app.pid, app)
    if app then request.phase, request.waitingFor = "discover-window", "ax-element" end
    local root = app and callRuntime(request, "axuielement.applicationElement", axuielement.applicationElement, app)
    if not root then
      coroutine.yield(POLL_INTERVAL)
    else
      request.waitingFor = "usable-window"
      local win = pickWindow(root, call)
      if isFocused(request, app, root, win, call) then return true end
      if now() >= (request.nextActionAt or 0) then
        request.phase, request.operationKind = "request-focus", "runtime-error"
        request.focusAttempts = (request.focusAttempts or 0) + 1
        applyFocus(request, app, root, win, call)
        request.nextActionAt = now() + RETRY_INTERVAL
      end
      -- 激活接受后先等待并验证；无窗口永远不算成功，失败则限频重试。
      repeat
        local wait = math.min(POLL_INTERVAL, math.max(0, request.nextActionAt - now()))
        coroutine.yield(wait)
        if isFocused(request, app, root, win, call) then return true end
      until not win or now() >= request.nextActionAt
    end
  end
end

local function schedulePoll(request, delay, callback)
  if request.pollTimer then request.pollTimer:stop() end
  local t
  t = timer.doAfter(delay, function()
    if current ~= request or request.pollTimer ~= t then return end
    request.pollTimer = nil
    callback(request)
  end)
  request.pollTimer = t
end

local function poll(request)
  if not checkRequest(request) then return end
  request.sliceDeadline = now() + FOCUS_BUDGET
  request.axError = false
  request.worker = request.worker or coroutine.create(function() return focusWorker(request) end)
  local worker = request.worker
  local ok, result = coroutine.resume(worker)
  if current ~= request then return end
  local delay = POLL_INTERVAL
  if not ok then
    recordFailure(request, request.operationKind or "runtime-error", request.operation, result)
    request.worker = nil
    delay = RETRY_INTERVAL
  elseif coroutine.status(worker) == "dead" then
    finish(request, "success", request.appName, "poll")
    return
  else
    delay = request.axError and RETRY_INTERVAL or result
  end
  schedulePoll(request, delay, poll)
end

local function launchAsync(request)
  local args = {"-g", "-a", request.appName}
  if request.bundleID then args = {"-g", "-b", request.bundleID} end
  request.task = task.new("/usr/bin/open", function(exitCode, _, stderr)
    request.task = nil
    if not checkRequest(request) then return end
    request.openExitCode = exitCode
    if exitCode ~= 0 then
      request.lastFailure = {kind = "open", phase = "open", operation = "exit", message = stderr}
      finish(request, "open-failed", "启动失败: " .. request.appName, "open-exit")
      return
    end
    request.opened = true
    poll(request)
  end, args)
  if not request.task or not request.task:start() then
    finish(request, "open-failed", "启动失败: " .. request.appName, request.task and "task-start" or "task-new")
  end
end

-- launchOrFocus 合并同一目标的启动任务；显式重按可重试聚焦，但不延长总超时。
function M.launchOrFocus(appName, bundleID)
  local key = bundleID and "id:" .. bundleID or "name:" .. appName:lower()
  local front = application.frontmostApplication()
  local frontmostPID = front and front:pid()
  if current and current.key == key then
    local request = current
    request.frontmostPID, request.frontmostTag = frontmostPID, appTag(front)
    request.worker = nil
    request.nextActionAt = 0
    watchFocus(request)
    showLaunchProgress(request, true)
    if request.opened then schedulePoll(request, 0, poll) end
    return
  end
  if current then
    current.replacedBy = key
    finish(current, "superseded", nil, "hotkey")
  end

  requestSequence = requestSequence + 1
  local startedAt = now()
  local request = {
    key = key, appName = appName, bundleID = bundleID, id = requestSequence, startedAt = startedAt,
    frontmostPID = frontmostPID, frontmostTag = appTag(front), initialFront = appTag(front),
    expiresAt = startedAt + READY_TIMEOUT, nextActionAt = 0, phase = "open", waitingFor = "open-exit",
  }
  current = request
  watchFocus(request)
  showLaunchProgress(request)
  request.timeoutTimer = timer.doAfter(READY_TIMEOUT, function()
    if checkRequest(request, "timer") then finish(request, "timeout", "启动超时: " .. appName, "timer") end
  end)
  launchAsync(request)
end

return M
