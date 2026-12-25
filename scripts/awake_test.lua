-- Quick Share keeps the idle timer running without blocking the Kindle's power button.
-- Usage (LuaJIT): luajit awake_test.lua PLUGINS_DIR
local dir = arg[1]
local OUT = "/var/tmp/quickshare"
local now, standby, resets, starts, stops = 1000, 0, 0, 0, 0
local files, settings, queue, windows = {}, {}, {}, {}
local slow_stop
local power = { resetT1Timeout = function() resets = resets + 1 end }
local function nothing() end
local function widget() return { new = function(_, o) return o end } end
local base = { extend = function(_, o) o.__index = o; o.new = function(c, x) return setmetatable(x, c) end; return o end }
local mods = {
    ["ui/widget/buttondialog"] = widget(), ["ui/widget/infomessage"] = widget(), ["ui/widget/inputdialog"] = widget(),
    ["ui/widget/notification"] = widget(), ["ui/widget/confirmbox"] = widget(), ["ui/widget/container/widgetcontainer"] = base,
    device = { getPowerDevice = function() return power end, isKindle = function() return true end, input = { inhibitInputUntil = nothing } },
    dispatcher = { registerAction = nothing }, gettext = function(s) return s end,
    ["ui/uimanager"] = {
        show = function(_, box) table.insert(windows, box) end,
        close = function(_, box) for i, w in ipairs(windows) do if w == box then table.remove(windows, i) break end end end,
        getTopmostVisibleWidget = function() return windows[#windows] end, forceRePaint = nothing,
        scheduleIn = function(_, _, f) table.insert(queue, f) end, nextTick = function(_, f) table.insert(queue, 1, f) end,
        unschedule = function(_, f) for i = #queue, 1, -1 do if queue[i] == f then table.remove(queue, i) end end end,
        preventStandby = function() standby = standby + 1; assert(standby == 1) end,
        allowStandby = function() standby = standby - 1; assert(standby == 0) end, _window_stack = {},
    },
    ["libs/libkoreader-lfs"] = {
        attributes = function(p, k) if p == OUT then return "directory" end if files[p] then return k == "mode" and "file" or k == "size" and #files[p] or {} end end,
        dir = function(d) local names, i = {}, 0
            for p in pairs(files) do names[#names + 1] = p:match("^" .. d .. "/([^/]+)$") end
            return function() i = i + 1; return names[i] end end,
    },
    ["ffi/sha2"] = { md5 = function(s) return s end },
}
for k, v in pairs(mods) do package.preload[k] = function() return v end end
G_reader_settings = { isTrue = function(_, k) return settings[k] == true end, nilOrTrue = function(_, k) return settings[k] ~= false end,
    readSetting = function(_, k) return settings[k] end, saveSetting = function(_, k, v) settings[k] = v end, flush = nothing }
os.time = function() return now end
os.remove = function(p) files[p] = nil end
local function stopped()
    files[OUT .. "/pid"], files["/proc/77/cmdline"] = nil, nil
    files[OUT .. "/receiving-a"], files[OUT .. "/ask-b"], files[OUT .. "/phone"] = nil, nil, nil
end
os.execute = function(c)
    assert(not c:find("preventScreenSaver"), "power button disabled")
    if c:find("bt%-run") and not c:find(" recover ") then
        starts = starts + 1
        files[OUT .. "/pid"], files["/proc/77/cmdline"] = "77\n", "sh\0plugins/quickshare.koplugin/bt-run.sh\0000\0"
    elseif c:find("^kill 77") then
        stops = stops + 1
        if not slow_stop then stopped() end
    end
end
io.popen = function() error("no shell queries needed") end
local real_open = io.open
io.open = function(p, m)
    if p:find("%.lua$") then return real_open(p, m) end
    if m and m:find("w") then return { write = function(_, t) files[p] = t return true end, close = nothing } end
    local s = files[p]
    return s and { read = function(_, n) local r = s; s = nil return r end, seek = function() return 0 end, close = nothing } or nil
end

local tinta = {}
function tinta:isOpen() return self.window ~= nil end
function tinta:open() self.last_touch, self.window = now, {} end
function tinta:close() self.window = nil end

local plugin
local function run(n)
    for _ = 1, n or 1 do
        local all = queue
        queue = {}
        now = now + 2
        for _, f in ipairs(all) do f() end
    end
end
local function start(minutes, always)
    queue, files, settings = {}, {}, { quickshare_minutes = minutes or 0, quickshare_always = always }
    tinta.window, tinta.sleeping, slow_stop = nil, false, false
    package.loaded["ui/host"] = tinta
    standby, resets, starts, stops = 0, 0, 0, 0
    local QS = dofile(dir .. "/quickshare.koplugin/main.lua")
    plugin = QS:new{ ui = { menu = { registerToMainMenu = nothing } } }
    windows = { plugin.ui }
    plugin:init()
    run()
end
local function on() plugin:startSession() run(2) end
local function off() plugin:stop() run(2) end
local function idle()
    assert(standby == 0 and #queue == 0 and #windows == 1 and not files[OUT .. "/pid"], "left running")
end

start() idle() on()
assert(resets == 1 and standby == 1 and #windows == 2 and starts == 1)
run(27) assert(resets == 1, "reset too soon")
run(1) assert(resets == 2) run(60) assert(resets == 4, "not once a minute")
now = now - 600 run() assert(resets == 5, "clock went back")
off() idle() assert(stops == 1 and resets == 5)

-- Suspend closes the overlay and cancels unanswered file offers. A quick wake can arrive
-- before the old receiver finishes cleaning up.
start() on()
files[OUT .. "/ask-b"] = "Phone\n1234\nbook.pdf\n"
run() assert(#windows == 3)
slow_stop = true
plugin:onSuspend() run(2)
assert(#windows == 1 and standby == 0 and stops == 1 and not files[OUT .. "/answer-b"])
plugin:onResume() run()
assert(starts == 1 and #windows == 2 and standby == 1, "old offer or duplicate receiver")
slow_stop = false stopped() run(2)
assert(starts == 2 and resets == 2 and #windows == 2, "session not restored")
off() idle()

-- A transfer keeps even the always-available receiver awake, but does not survive sleep.
start(0, true) assert(starts == 1 and standby == 0 and resets == 0)
files[OUT .. "/receiving-a"], files[OUT .. "/phone"] = "", ""
run(31) assert(standby == 1 and resets == 2)
slow_stop = true plugin:onSuspend() run(2)
assert(standby == 0 and stops == 1 and resets == 2)
plugin:onResume() run() assert(standby == 0 and resets == 2, "old transfer kept the Kindle awake")
slow_stop = false stopped() run(2) assert(starts == 2 and standby == 0)
files[OUT .. "/receiving-a"] = "" run() assert(standby == 1 and resets == 3)
files[OUT .. "/receiving-a"] = nil run() assert(standby == 0)
plugin:onExit() run() idle()

start(10) on() files[OUT .. "/receiving-a"] = "" run()
plugin:onSuspend() run(2) idle()
now = now + 601 plugin:onResume() run(2) idle()
assert(starts == 1 and resets == 1, "expired session restarted on wake")

-- Tinta tells KOReader about Resume before clearing its own sleeping flag.
for _, first in ipairs{ true, false } do
    start()
    if first then tinta:open() on() else on() tinta:open() end
    run(70) assert(tinta.last_touch == now and resets == 3)
    tinta.sleeping = true
    local touched = tinta.last_touch
    run() plugin:onSuspend() run(35) idle()
    plugin:onResume() run()
    assert(starts == 1 and resets == 3 and standby == 0 and touched == tinta.last_touch, "active over Tinta's sleep page")
    tinta.sleeping = false run(2)
    assert(starts == 2 and resets == 4 and standby == 1 and tinta.last_touch == now)
    off() idle() touched = tinta.last_touch run(35) assert(touched == tinta.last_touch and resets == 4)
    tinta:close()
end
start() on() tinta:open() run() tinta:close() run(30) assert(resets == 2) plugin:onRestart() run(2) idle()

-- Missing power API and a racing screensaver must not end KOReader.
local get = mods.device.getPowerDevice
for _, f in ipairs{ false, function() return {} end, function() return { resetT1Timeout = function() error("asleep") end } end } do
    mods.device.getPowerDevice = f
    start() on() run(31) assert(standby == 1) off() idle()
end
mods.device.getPowerDevice = get
start() package.loaded["ui/host"] = { isOpen = function() error("x") end } on() assert(resets == 1) off() idle()
print("awake: all checks passed")
