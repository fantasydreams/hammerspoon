local hotkey    = require "hs.hotkey"
local fnutils   = require "hs.fnutils"
local applaunch = require "modules/applaunch"

-- bundleid 必须填: 应用运行后 hs.application:name() 返回的是本地化名称
-- (如 "访达"、"QQ音乐"、"UU远程"), 与这里写的英文名对不上,
-- 只有 bundle ID 才是稳定的标识
local applist = {
    {shortcut = 'A', appname = 'Activity Monitor',   bundleid = 'com.apple.ActivityMonitor'},  -- Activity A
    {shortcut = 'B', appname = 'CodeBuddy CN',       bundleid = 'com.tencent.codebuddycn'},   -- codebuddy B
    {shortcut = 'C', appname = 'ego lite',           bundleid = 'com.citrolabs.ego.lite'},    -- ego lite C
    {shortcut = 'D', appname = 'DeepSeek Harness',   bundleid = 'com.deepseek.dsh'},          -- DeepSeek dsh D
    {shortcut = 'F', appname = 'Finder',             bundleid = 'com.apple.finder'},          -- Finder F
    {shortcut = 'I', appname = 'QQ',                 bundleid = 'com.tencent.qq'},            -- IM I
    {shortcut = 'K', appname = 'iTerm'},                                                      -- iterm K, 本机未安装
    {shortcut = 'L', appname = '网易有道翻译',        bundleid = 'com.youdao.YoudaoDict'},     -- Lexicon L
    {shortcut = 'M', appname = 'NeteaseMusic',       bundleid = 'com.netease.163music'},      -- Music M
    {shortcut = 'N', appname = 'Obsidian',           bundleid = 'md.obsidian'},               -- Note N
    {shortcut = 'O', appname = 'WorkBuddy',          bundleid = 'com.tencent.workbuddy.mac'}, -- WorkBuddy O
    {shortcut = 'P', appname = 'Postman',            bundleid = 'com.postmanlabs.mac'},       -- postman P
    {shortcut = 'Q', appname = 'QQMusic',            bundleid = 'com.tencent.QQMusicMac'},    -- QQMusic Q
    {shortcut = 'R', appname = 'UURemote',           bundleid = 'com.netease.uuremote'},      -- remote desktop R
    {shortcut = 'S', appname = 'Cursor'},                                                     -- Cursor S, 本机未安装
    {shortcut = 'T', appname = 'Terminal',           bundleid = 'com.apple.Terminal'},        -- mac os inner terminal T
    {shortcut = 'V', appname = 'Visual Studio Code', bundleid = 'com.microsoft.VSCode'},      -- vscode V
    {shortcut = 'W', appname = '企业微信',            bundleid = 'com.tencent.WeWorkMac'},     -- Wework W
    {shortcut = 'X', appname = 'WeChat',             bundleid = 'com.tencent.xinWeChat'},     -- WeChat X
    {shortcut = 'Z', appname = 'Zotero',             bundleid = 'org.zotero.zotero'},         -- Zotero Z
}

-- 启动/聚焦走异步实现, 冷启动不会再卡住主线程
fnutils.each(applist, function(entry)
    hotkey.bind(CA, entry.shortcut, function()
        applaunch.launchOrFocus(entry.appname, entry.bundleid)
    end)
end)
