-- Runs both plugins' main.lua with stand-ins for KOReader.
-- Usage (LuaJIT): luajit plugin_test.lua PLUGINS_DIR
local dir = arg[1]
local LIST, OUT = "/mnt/us/received/inbox.tsv", "/var/tmp/quickshare"
local CMD, SCRIPT = "/proc/77/cmdline", "sh\0plugins/quickshare.koplugin/bt-run.sh\0000\0"
local delay
local shown, queue, commands, files, settings, awake = {}, {}, {}, {}, {}, 0
G_reader_settings = {
    isTrue = function(_, k) return settings[k] == true end, nilOrTrue = function(_, k) return settings[k] ~= false end,
    readSetting = function(_, k) return settings[k] end, saveSetting = function(_, k, v) settings[k] = v end,
}
local function widget(kind) return { new = function(_, o) o.kind = kind; return o end } end
local base = { extend = function(_, o) o.__index = o; o.new = function(c, x) return setmetatable(x, c) end; return o end }
local http = { request = nil }
local mods = {
    ["ui/widget/buttondialog"] = widget("overlay"), ["ui/widget/infomessage"] = widget("info"),
    ["ui/widget/inputdialog"] = { new = function(_, o) o.kind = "input"; o.getInputText = function() return o.typed end; o.onShowKeyboard = function() end; return o end },
    ["ui/widget/notification"] = widget("note"), ["ui/widget/confirmbox"] = widget("confirm"),
    device = { input = { inhibitInputUntil = function(self, how) assert(how == true); self.dropped = (self.dropped or 0) + 1 end }, isKindle = function() return true end, screen = { scaleBySize = function(_, n) return n * 2 end, getWidth = function() return 1000 end, getHeight = function() return 1500 end } }, pluginshare = {},
    dispatcher = { registerAction = function() end },
    ["ui/widget/container/widgetcontainer"] = base,
    ["ui/uimanager"] = {
        show = function(_, w) table.insert(shown, w) end,
        close = function(_, w) for i = #shown, 1, -1 do if shown[i] == w then table.remove(shown, i) end end end,
        getTopmostVisibleWidget = function() return shown[#shown] end,
        scheduleIn = function(_, s, f) delay = s; table.insert(queue, f) end, nextTick = function(_, f) table.insert(queue, 1, f) end,
        unschedule = function(_, f) for i = #queue, 1, -1 do if queue[i] == f then table.remove(queue, i) end end end,
        preventStandby = function() awake = awake + 1 end, allowStandby = function() awake = awake - 1; assert(awake >= 0) end,
    },
    ["libs/libkoreader-lfs"] = {
        attributes = function(p, k) if p == "/var/tmp/quickshare" then return "directory" end; if files[p] then return k == "mode" and "file" or k == "size" and #files[p] or {} end end,
        dir = function(d) local names = {}; for p in pairs(files) do local n = p:match("^" .. d .. "/([^/]+)$"); if n then names[#names + 1] = n end end
            local i = 0; return function() i = i + 1; return names[i] end end,
    },
    gettext = function(s) return s end, logger = { info = function() end, warn = function(...) warned = table.concat({ ... }, " ") end },
    socketutil = { set_timeout = function() end }, socket = { gettime = function() return 0 end },
    datastorage = { getSettingsDir = function() return "/settings" end },
    luasettings = { open = function() return { readSetting = function(_, k) return settings["places_" .. k] end, saveSetting = function(_, k, v) settings["places_" .. k] = v end, flush = function() end } end },
    util = { shell_escape = function(a) return "'" .. table.concat(a, "' '") .. "'" end },
    ["apps/reader/readerui"] = { showReader = function(_, p) table.insert(shown, { opened_file = p }) end },
}
for k, v in pairs(mods) do package.preload[k] = function() return v end end
local now = 1000
os.time = function() return now end
os.date = function() return "12:34" end
os.execute = function(c)
    table.insert(commands, c)
    if c:find(" recover ") then
        files[OUT .. "/restore"], files[OUT .. "/pid"] = nil, nil
    elseif c:find("bt%-run") then
        files[OUT .. "/pid"], files[CMD], files[OUT .. "/restore"] = "77\n", SCRIPT, "ondemand 2"
    elseif c:find("^kill 77") then
        files[OUT .. "/pid"], files[CMD], files[OUT .. "/restore"] = nil, nil, nil
    end
    if c:find("/reader'") and files.article then files["/var/tmp/readingmode.md"] = files.article end
end
os.remove = function(p) files[p] = nil end
io.open = function(p, mode)
    if mode and mode:find("w") then return { write = function(_, t) files[p] = t end, close = function() end } end
    local s, at = files[p], 0
    if not s then return end
    return { read = function() return s:sub(at + 1) end, close = function() end,
        seek = function(_, whence, o) at = (whence == "end" and #s or 0) + (o or 0); return at end }
end
local function ran(what) local n = 0; for _, c in ipairs(commands) do if c:find(what) then n = n + 1 end end; return n end
local function top() return shown[#shown] or {} end

-- Quick Share
local QS = dofile(dir .. "/quickshare.koplugin/main.lua")
local opened = {}
local function make(doc)
    local ui = { menu = { registerToMainMenu = function() end }, document = doc }
    ui.webbrowser = { openDirectUrl = function(_, u) table.insert(opened, u); table.insert(shown, { page = u }) end }
    table.insert(shown, ui); local p = QS:new{ ui = ui }; p:init(); return p, ui
end
local function run(times) for _ = 1, times or 1 do local n = #queue; for _ = 1, n do local f = table.remove(queue, 1); if f then f() end end; now = now + 2 end end
local function receive(line) files[LIST] = (files[LIST] or "") .. line end
receive("link\thttps://old.example/\told\n")
local fm, fm_ui = make(); run(2)
assert(#queue == 0 and ran("bt%-run") == 0, "runs without being asked")
fm:onSuspend(); fm:onResume(); run(2); assert(awake == 0 and #queue == 0, "sleep before any session")

fm:onShowQuickShare(); run(2)
assert(ran("bt%-run") == 1 and awake == 1 and top().kind == "overlay" and top().title:find("Starting") and top().title:find("12:34"))
files[OUT .. "/client.log"] = "1 ANNOUNCING"; run(2); assert(top().title:find("Ready") and #shown == 2, "overlay not updated in place")
assert(#opened == 0, "old item opened again")
receive("link\thttps://a.example/x"); run(); assert(top().kind == "overlay", "half a line used")
receive("?q=1\tA\tPixel\nlink\tfile:///etc/passwd\tbad\tX\nlink\thttps://b.example/\tB\tPixel\n"); run()
assert(top().kind == "confirm" and top().text:find("from Pixel") and top().text:find("a.example/x%?q=1"))
assert(mods.device.input.dropped == 1, "waiting taps can answer the question")
local box = top(); box.ok_callback(); mods["ui/uimanager"]:close(box); run(2)
assert(opened[1] == "https://a.example/x?q=1")
assert(top().kind == "confirm" and top().text:find("b.example"), "second link not asked"); box = top(); box.cancel_callback(); mods["ui/uimanager"]:close(box); run(2)
assert(#opened == 1 and top().page, "overlay covers the page"); table.remove(shown); run(1)
assert(top().kind == "overlay", "overlay did not come back")
receive("text\tShared text.txt\t\tPixel\n"); run()
assert(top().kind == "confirm" and top().text:find("text from Pixel") and top().text:find("Shared text.txt"))
box = top(); box.cancel_callback(); mods["ui/uimanager"]:close(box)
receive("link\thttps://long.example/\t" .. string.rep("x", 256 * 1024)); run(2)
assert(top().kind == "overlay", "unfinished line")
receive("\tPixel\n"); run(); box = top(); assert(box.text:find("long.example"))
box.cancel_callback(); mods["ui/uimanager"]:close(box)
-- files
files[OUT .. "/ask-0a"] = "Pixel\n1234\nbook.pdf (1 MB)\n"; run(2)
assert(top().kind == "confirm" and top().text:find("PIN 1234") and top().text:find("book.pdf") and not top().dismissable)
box = top(); box.ok_callback(); mods["ui/uimanager"]:close(box); run(); assert(files[OUT .. "/answer-0a"] == "yes" and top().kind == "overlay", "asked twice")
files[OUT .. "/ask-0a"] = nil
files[OUT .. "/ask-0b"] = "Pixel\n1\nx.pdf (1 MB)\n"; run(); assert(top().kind == "confirm"); files[OUT .. "/ask-0b"] = nil; run(); assert(top().kind == "overlay", "stale question left on screen")
-- stop and time out
top().buttons[2][2].callback(); run(2); assert(ran("^kill 77") == 1 and #queue == 0 and awake == 0 and top() == fm_ui, "stop")
fm:onShowQuickShare(); run(2); now = now + 601; run(2); assert(ran("^kill 77") == 2 and #queue == 0 and awake == 0 and top() == fm_ui, "timeout")
fm:onShowQuickShare(); run(2); top().buttons[1][1].callback(); run(2); assert(settings.quickshare_minutes == 0 and top().title:find("Stays on"))
now = now + 90000; run(2); assert(top().kind == "overlay"); top().buttons[2][2].callback(); run(2)
-- always on, not asking, sleep
settings.quickshare_always, settings.quickshare_ask = true, false; fm:wake(); run(1)
assert(ran("bt%-run") == 4 and awake == 0 and top() == fm_ui)
receive("link\thttps://c.example/\tC\tPixel\n"); files[OUT .. "/ask-0c"] = "Pixel\n1\nx.pdf (1 MB)\n"; run(); assert(opened[2] == "https://c.example/" and files[OUT .. "/answer-0c"] == "yes")
files[OUT .. "/ask-0c"] = nil; table.remove(shown)
files[OUT .. "/phone"], files[OUT .. "/receiving-a"] = "", ""
files["/mnt/us/received/a.pdf"] = ""
receive("file\ta.pdf\t\tPixel\n"); run(2)
assert(awake == 1 and delay == 0.3 and top() == fm_ui, "opened a file while receiving")
receive("file\tb.pdf\t\tPixel\n"); run()
files[OUT .. "/phone"], files[OUT .. "/receiving-a"] = nil, nil; run()
assert(awake == 0 and delay == 2 and top().buttons[1][1].text == "b.pdf" and top().buttons[2][1].text == "a.pdf", "several files")
table.remove(shown)
-- asleep right after a start, before the script wrote its pid
fm:onSuspend(); run(2); local kills = ran("^kill 77")
fm:onResume(); files[OUT .. "/pid"], files[CMD] = nil, nil; fm:onSuspend()
receive("link\thttps://asleep.example/\t\tPixel\n")
files[OUT .. "/ask-a"] = "Pixel\n1\na.pdf\n"
files[OUT .. "/pid"], files[CMD] = "77\n", SCRIPT; run(2); assert(ran("^kill 77") == kills + 1 and #queue == 0, "left running")
assert(#opened == 2 and not files[OUT .. "/answer-a"] and awake == 0, "handled while suspended")
fm:onResume(); run()
assert(#opened == 3 and opened[3]:find("asleep") and files[OUT .. "/answer-a"] == "yes", "not handled after resume")
files[OUT .. "/ask-a"] = nil; table.remove(shown)
-- a session lets the Kindle sleep, and is back afterwards
fm:onShowQuickShare(); run(2); assert(awake == 1); fm:onSuspend(); run(2); assert(awake == 0 and #queue == 0, "session blocks sleep")
fm:onResume(); run(2); assert(awake == 1 and files[OUT .. "/pid"], "session not back after sleep")
top().buttons[2][2].callback(); run(3); assert(awake == 0)
commands = {}
fm:onSuspend(); run(2); assert(ran("^kill 77") == 1 and #queue == 0, "runs while asleep")
files[OUT .. "/pid"], files[CMD], files[OUT .. "/restore"] = "77\n", "sh\0-c\0echo bt-run.sh\0", "ondemand 2"
fm:wake(); run(5)
assert(ran("^kill 77") == 1 and ran(" recover ") == 1 and #queue == 0, "killed reused pid or repeated recovery")
fm:onResume(); run(); assert(ran("bt%-run") == 2)
local rd
mods["apps/reader/readerui"].showReader = function(_, path)
    assert(path == "/mnt/us/received/a.pdf")
    fm:onCloseWidget()
    rd = make({})
end
receive("file\ta.pdf\t\tPixel\nlink\thttps://next.example/\t\tPixel\n"); run()
assert(rd and #opened == 3, "opened twice in one tick")
run(2); assert(opened[4]:find("next") and ran("^kill 77") == 1 and ran("bt%-run") == 2, "restarted when a book opened")
table.remove(shown)
receive("file\tb.pdf\t\tPixel\n"); run(); assert(top().kind == "note", "closed the book"); table.remove(shown)
files[OUT .. "/pid"] = nil; files[CMD] = nil; run(2); assert(ran("bt%-run") == 3, "did not restart after a crash")
-- cannot start
os.execute = function(c) table.insert(commands, c) end; files[OUT .. "/pid"] = nil; files[OUT .. "/client.log"] = nil; files[OUT .. "/start.log"] = "x STOP: Bluetooth is already in use\n"
run(20); assert(top().text:find("already in use")); local n = ran("bt%-run"); run(20); assert(ran("bt%-run") == n, "keeps retrying"); table.remove(shown)
settings.quickshare_always = false; rd:onExit()
local menu = {}; rd:addToMainMenu(menu); assert(menu.quickshare.callback and #menu.quickshare_settings.sub_item_table == 5)
local naming = menu.quickshare_settings.sub_item_table[3]; assert(naming.text_func() == "Name: Kindle")
naming.callback(); top().typed = " My '$(reboot)' Kindle-2 "; top().buttons[1][2].callback(); assert(naming.text_func() == "Name: My reboot Kindle-2", naming.text_func())
naming.callback(); top().typed = "'\""; top().buttons[1][2].callback(); assert(naming.text_func() == "Name: Kindle")
rd:showList(); assert(top().buttons[1][1].text == "b.pdf")

-- SimpleUI: a button instead of the overlay
do
    local tabs, bar = { "home", "sui_settings", "homescreen", "history", "power" }, { side = {}, order_right = { "wifi", "battery" } }
    local button, icon, redrawn, rebuilt, max = nil, nil, 0, 0, 6
    package.preload["features/sui_quickactions"] = function() return { register = function(d) button = d end, refreshStates = function() redrawn = redrawn + 1 end } end
    package.preload["infra/sui_config"] = function() return {
        loadTabConfig = function() return tabs end, saveTabConfig = function(t) tabs = t end, effectiveMaxTabs = function() return max end,
        getTopbarConfig = function() return bar end, saveTopbarConfig = function(b) bar = b end } end
    package.preload["infra/sui_store"] = function() return { nilOrTrue = function() return true end } end
    package.preload["infra/sui_core"] = function() return { getLivePlugin = function() return { _scheduleRebuild = function() rebuilt = rebuilt + 1 end } end } end
    package.preload["screens/sui_topbar_registry"] = function() return { registerItem = function(_, _, fn) icon = fn end } end
    package.preload["ui/event"] = function() return { new = function(_, n) return n end } end
    mods["ui/uimanager"].broadcastEvent = function() end
    os.execute = function(c)
        table.insert(commands, c)
        if c:find("bt%-run") then files[OUT .. "/pid"], files[CMD] = "77\n", SCRIPT; files[OUT .. "/client.log"] = nil
        elseif c:find("^kill 77") then files[OUT .. "/pid"], files[CMD] = nil, nil end
    end
    files[OUT .. "/pid"], files[CMD], files[OUT .. "/restore"], files[LIST] = nil, nil, nil, nil
    settings, queue, commands, shown, awake = {}, {}, {}, {}, 0
    QS = dofile(dir .. "/quickshare.koplugin/main.lua")
    local home_ui; fm, fm_ui = make(); table.insert(shown, { name = "homescreen" }); home_ui = top(); run(2)
    assert(table.concat(tabs, ",") == "home,sui_settings,homescreen,history,quickshare,power" and bar.order_right[1] == "quickshare" and rebuilt == 1, "button not placed")
    assert(button.get_label() == "Share" and button.is_active() == false and icon() == nil and #queue == 0)
    button.execute(); run(2); assert(button.get_label() == "Starting…" and button.get_icon():find("/on.svg$") and top() == home_ui, "overlay although there is a button")
    files[OUT .. "/client.log"] = "1 ANNOUNCING"; run(2)
    assert(button.get_label() == "Till 12:34" and button.is_active() and icon() == "nerd:E701" and top().kind == "note" and top().text:find("Ready"), "not ready")
    table.remove(shown); local before = redrawn; run(5); assert(redrawn == before and top() == home_ui, "redrawn while nothing changed")
    -- the question comes back after sleep, and later links are asked about too
    receive("link\thttps://one.example/\t\tPixel\n"); run(); assert(top().kind == "confirm" and top().text:find("one.example"))
    table.remove(shown) -- SimpleUI closes it by itself
    fm:onSuspend(); run(2); assert(top() == home_ui and #queue == 0)
    fm:onResume(); run(1); assert(top().kind == "confirm" and top().text:find("one.example"), "question lost in sleep")
    box = top(); box.cancel_callback(); mods["ui/uimanager"]:close(box)
    receive("link\thttps://two.example/\t\tPixel\n"); run(); assert(top().text:find("two.example"), "no more questions")
    box = top(); box.cancel_callback(); mods["ui/uimanager"]:close(box); files[OUT .. "/client.log"] = "1 ANNOUNCING"; run(2)
    -- Tools > Quick Share while on: the overlay, which can be closed
    menu = {}; fm:addToMainMenu(menu); menu.quickshare.callback(); run(2)
    assert(top().kind == "overlay" and top().dismissable and top().buttons[3][1].text == "Close", "no panel")
    top().buttons[3][1].callback(); run(2); assert(top() == home_ui and files[OUT .. "/pid"], "panel closed: still on")
    menu.quickshare.callback(); run(2); fm:onCloseWidget(); table.remove(shown); fm = make(); table.insert(shown, home_ui); run(2); assert(top() == home_ui, "panel came back after a book")
    menu = {}; fm:addToMainMenu(menu); menu.quickshare.callback(); run(2); top().buttons[2][2].callback(); run(2); assert(top() == home_ui and not files[OUT .. "/pid"] and awake == 0 and button.get_label() == "Share", "stop in panel")
    -- receiving: asks before stopping
    button.execute(); run(2); files[OUT .. "/client.log"] = "1 ANNOUNCING"; run(2); table.remove(shown)
    files[OUT .. "/receiving-a"] = ""; run(2); assert(button.get_label() == "Receiving…"); button.execute(); run(1)
    assert(top().kind == "confirm" and top().text:find("arriving") and files[OUT .. "/pid"]); box = top(); files[OUT .. "/receiving-a"] = nil; mods["ui/uimanager"]:close(box); box.ok_callback(); run(2)
    assert(not files[OUT .. "/pid"] and awake == 0)
    -- always available: the button turns that off, after asking
    settings.quickshare_always = true; fm:wake(); files[OUT .. "/client.log"] = "1 ANNOUNCING"; run(2); assert(button.get_label() == "Sharing on" and top() == home_ui)
    button.execute(); run(1); box = top(); assert(box.text:find("always")); mods["ui/uimanager"]:close(box); box.ok_callback(); run(2)
    assert(settings.quickshare_always == false and not files[OUT .. "/pid"] and button.get_label() == "Share")
    -- cannot start: the button says so, a tap offers another try
    local works = os.execute; os.execute = function() end; files[OUT .. "/start.log"] = "x STOP: Bluetooth is in use\n"
    button.execute(); run(15); assert(button.get_label() == "Problem" and top().text:find("in use")); table.remove(shown)
    button.execute(); run(1); assert(top().kind == "confirm" and top().ok_text == "Try again"); box = top(); mods["ui/uimanager"]:close(box)
    os.execute = works; box.ok_callback(); run(1); assert(button.get_label() == "Starting…")
    -- a book opens: a notice; the button taken out: the overlay, also over Home
    fm:onReaderReady(); assert(top().kind == "note"); table.remove(shown)
    local item = menu.quickshare_settings.sub_item_table[5]; assert(#menu.quickshare_settings.sub_item_table == 6 and item.checked_func())
    item.callback(); assert(#tabs == 5 and not item.checked_func()); run(2); assert(top().kind == "overlay" and not top().dismissable, "nothing on screen without the button")
    max = 5; item.callback(); assert(#tabs == 5 and top().text:find("full")); table.remove(shown); max = 6
    local other = make(); run(2); assert(#tabs == 5, "put back although the user took it out")
    other:onExit(); run(3); settings = {}
end
print("quickshare: all checks passed")

-- Reading mode
local running, started, stopped, finished = nil, 0, 0, false
package.loaded.ffi = { C = { getpid = function() return 11 end, setpgid = function() end } }
package.loaded["ffi/util"] = {
    runInSubProcess = function()
        assert(not running, "overlapping downloads")
        started, running, finished = started + 1, 123, false
        return running
    end,
    isSubProcessDone = function(pid)
        assert(pid == 123)
        if finished then running = nil end
        return finished
    end,
    terminateSubProcess = function(pid)
        assert(pid == running)
        stopped, finished = stopped + 1, true
    end,
}
local asked = {}
local pages, jina = {}, "JINA TEXT"
http.request = function(r)
    if type(r) ~= "table" then return 1, 200, {}, "OK" end
    asked[#asked + 1] = r.url
    local body = r.url:find("^https://r.jina.ai/") and jina or pages[r.url]
    if not body then return nil, "timeout" end
    for _, chunk in ipairs(type(body) == "table" and body or { body }) do
        local ok, err = r.sink(chunk)
        if not ok then return nil, err end
    end
    r.sink(nil); return 1, 200, { ["content-type"] = pages.kind or "text/html; charset=UTF-8" }, "HTTP/1.1 200 OK"
end
package.loaded.webbrowser_http = http
os.execute = function(c) table.insert(commands, c); if files.article then files["/var/tmp/readingmode.md"] = files.article end end
local RM = dofile(dir .. "/readingmode.koplugin/main.lua")
local rm = RM:new{ ui = { menu = { registerToMainMenu = function() end } } }; rm:init(); rm:init()
local function get(url) asked = {}; local t = {}; local ok, code = http.request{ url = url, sink = function(c) if c then t[#t + 1] = c end return 1 end }; return table.concat(t), code, #asked end
local G = "https://r.jina.ai/https://a.example/it's"
-- curl: used when it works, LuaSocket when it does not
local lua_execute, info = os.execute, nil
os.execute = function(c)
    if c:find("^'curl'") then files["/var/tmp/readingmode.info"], files["/var/tmp/readingmode.html"] = info, info and "<html>" end
    return lua_execute(c)
end
files.article = "# Article"; info = "0\n200\ntext/html; charset=big5\nhttps://b.example/\n"; commands = {}
local t, code, n = get(G); assert(t == "# Article" and n == 0 and ran("'%-%-charset' 'big5'") == 1 and ran("'%-%-url' 'https://b.example/'") == 1 and not files["/var/tmp/readingmode.html"] and not files["/var/tmp/readingmode.info"], "curl page")
info = "0\n404\ntext/html\nhttps://b.example/\n"; t, _, n = get(G); assert(t == "JINA TEXT" and n == 1, "curl 404")
info = "28\n000\n\n\n"; t, _, n = get(G); assert(t == "JINA TEXT" and n == 1, "asked twice after a timeout")
info = "0\n200\napplication/pdf\nhttps://b.example/\n"; t, _, n = get(G); assert(t == "JINA TEXT" and n == 1, "curl pdf")
info = "60\n000\n\n\n"; pages["https://a.example/it's"] = "<html>"; t, _, n = get(G); assert(t == "# Article" and n == 1, "certificate problem")
info, os.execute = nil, lua_execute
pages["https://a.example/it's"] = "<html>"; files.article = "# Article"
t, code, n = get(G); assert(t == "# Article" and code == 200 and n == 1 and asked[1] == "https://a.example/it's", "reader first")
files.article = nil; t, _, n = get(G); assert(t == "JINA TEXT" and n == 2, "fallback to jina")
pages.kind = "application/pdf"; t = get(G); assert(t == "JINA TEXT", "pdf goes to jina"); pages.kind = nil
pages["https://a.example/it's"] = nil; t = get(G); assert(t == "JINA TEXT", "blocked page goes to jina")
settings.readingmode_fallback = "none"; t, code, n = get(G); assert(t == "" and code:find("timeout") and n == 1, "no fallback")
settings.readingmode_default = "jina"; t, _, n = get(G); assert(t == "JINA TEXT" and n == 1)
local mb = string.rep("a", 1024 * 1024)
jina = { mb, mb, mb, mb, mb, mb, "x" }; t, code = get(G)
assert(t == "" and code:find("page too large"), "oversize Jina response")
settings.readingmode_fallback = "reader"; jina = nil; pages["https://a.example/it's"] = "<html>"; files.article = "# Article"; t = get(G); assert(t == "# Article", "fallback to reader")
t, _, n = get("https://a.example/it's"); assert(t == "<html>" and n == 1, "other downloads changed")
menu = {}; rm:addToMainMenu(menu); local sub = menu.readingmode.sub_item_table
assert(sub[1].text_func():find("Jina") and sub[2].text_func():find("Reader"))
sub[1].sub_item_table[1].callback(); assert(sub[1].text_func():find("Reader") and sub[2].text_func():find("Jina"), "same mode twice")
assert(not sub[2].sub_item_table[1].enabled_func() and sub[2].sub_item_table[2].enabled_func())
sub[2].sub_item_table[4].callback(); assert(sub[2].text_func():find("None"))
-- reader finds no article, whole page works, and the page is downloaded once
sub[2].sub_item_table[3].callback(); os.execute = function(c) if c:find("--whole", 1, true) then files["/var/tmp/readingmode.md"] = "ALL" end end
t, _, n = get(G); assert(t == "ALL" and n == 1, "whole page")
-- viewer: layout settings and conversion, with the Lua converter untouched afterwards
local md = { renderString = function(t) return "LUA" .. t end }
local seen, viewer = nil, nil
local widget = { new = function(_, o) return o end }
local swaps, paints = 0, 0
mods["ui/uimanager"].setDirty = function() paints = paints + 1 end
viewer = {
    init = function(self)
        local body = md.renderString(self.markdown or "x", { tag = "div" })
        self.scroll_widget = widget:new{
            html_body = body, v_scroll_bar = {}, _updateScrollBar = function() end,
            htmlbox_widget = {
                document = true, page_number = 1, page_count = 4,
                free = function(box) box.document = nil end,
                setContent = function(box, html)
                    assert(not box.document, "old page not freed")
                    box.document, box.page_count = true, 6
                    swaps = swaps + 1
                end,
                setPageNumber = function(box, n) box.page_number = n end,
                freeBb = function(box) box.redrawn = true end,
            },
        }
        seen = { dithered = self.dithered, fonts = self.scroll_widget.html_resource_directory, css = self.css, html = body }
    end,
    updatePrevNextButtonState = function() end,
    handleBack = function(self) self.back = true end,
}
local plain = md.renderString
package.loaded["apps/filemanager/lib/md"], package.loaded.webbrowser_markdown_viewer = md, viewer
package.loaded["ui/widget/scrollhtmlwidget"] = widget
rm:init(); rm:init()
local pending, output, long = false
commands, queue = {}, {}
os.execute = function(c)
    table.insert(commands, c)
    if c:find("--cached", 1, true) then
        output = assert(c:match("'(/var/tmp/readingmode%.11%-%d+%.html)'"))
        files[output] = long or "<p>x</p>"
        return pending and 512 or 0
    end
end
viewer.init({}); assert(seen.html == "<p>x</p>" and seen.css:find("32px 56px") and seen.css:find("1.00em") and seen.css:find("NotoSerif-BoldItalic.ttf", 1, true) and seen.fonts == "/var/tmp/readingmode.show" and seen.dithered and ran("%.show' '860' '1000'") == 1 and not widget:new({}).html_resource_directory and md.renderString == plain)
assert(#queue == 0 and started == 0, "cache hit started download")
-- a long article: its beginning first, then all of it on the same page number
long = ("<p>" .. ("word "):rep(100) .. "</p>\n"):rep(200)
local lv = setmetatable({}, { __index = viewer }); lv:init()
assert(#seen.html > 8000 and #seen.html < 9000 and seen.html == long:sub(1, #seen.html) and seen.html:find("</p>\n$") and swaps == 0, "beginning")
lv.scroll_widget.htmlbox_widget.page_number = 2; rm:onSuspend(); run()
assert(swaps == 1 and lv.scroll_widget.html_body == long and lv.scroll_widget.htmlbox_widget.page_number == 2 and #queue == 0, "rest of the article")
lv = setmetatable({}, { __index = viewer }); lv:init(); lv:onCloseWidget(); run(); assert(swaps == 1, "laid out after closing")
-- pictures that arrive first bring the whole article with them
pending = true; lv = setmetatable({}, { __index = viewer }); lv:init(); local rest = table.remove(queue, 1); local other = table.remove(queue, 1)
if not lv.readingmode_rest then error("no rest") end
queue = { rest }; run(); if not running then queue = { other }; run(); rest = other; other = nil end
finished, files[output] = true, long .. '<img src="abc.img">'; run(2); assert(swaps >= 2 and lv.scroll_widget.html_body:find("<img ", 1, true), "pictures")
local count = swaps; lv.readingmode_rest = nil; run(2); assert(swaps == count and not running, "laid out twice")
-- the place in a page is kept, by address
pending, long, queue = false, nil, {}
sub[2].sub_item_table[2].callback()
local function open_page(url, text)
    pages[url], files.article = "<html>", text
    local execute = os.execute
    os.execute = function(c) if c:find("--format", 1, true) then files["/var/tmp/readingmode.md"] = text else return execute(c) end end
    local got = get("https://r.jina.ai/" .. url); os.execute = execute; assert(got == text)
    local v = setmetatable({ markdown = text }, { __index = viewer }); v:init()
    local dropped = mods.device.input.dropped or 0
    v:refreshAfterNavigation(); assert(mods.device.input.dropped == dropped + 1, "taps made while loading turn pages")
    return v, v.scroll_widget.htmlbox_widget
end
local pv, box = open_page("https://a.example/p#part", "# P"); assert(box.page_number == 1 and box.redrawn)
box.page_number = 3; pv:onCloseWidget()
pv, box = open_page("https://a.example/p", "# P, edited"); assert(box.page_number == 3, "place lost")
pv:onCloseWidget(); pv, box = open_page("https://a.example/other", "# O"); assert(box.page_number == 1, "place of another page"); pv:onCloseWidget()
-- same text again without a download, as with Back
pv = setmetatable({ markdown = "# P" }, { __index = viewer }); pv:init(); assert(pv.scroll_widget.htmlbox_widget.page_number == 3, "place lost on Back")
pv.scroll_widget.htmlbox_widget.page_number = 2; rm:onSuspend(); assert(settings.places_places["https://a.example/p"].page == 2, "not saved on sleep")
pv.scroll_widget.htmlbox_widget.page_number = 1; pv:onCloseWidget(); assert(not settings.places_places["https://a.example/p"], "kept the first page")
-- a long article: laid out whole at once when the place is further down, else beginning first
long = ("<p>" .. ("word "):rep(100) .. "</p>\n"):rep(200); queue = {}; count = swaps
settings.places_places["https://a.example/p"] = { page = 3, pages = 4, time = 1 }
pv, box = open_page("https://a.example/p", "# P"); assert(seen.html == long and box.page_number == 3 and #queue == 0, "place needs the whole article"); pv:onCloseWidget()
settings.places_places["https://a.example/p"] = { page = 2, pages = 300, time = 1 }
pv, box = open_page("https://a.example/p", "# P"); assert(#seen.html < 9000 and box.page_number == 2, "beginning is enough"); pv:onCloseWidget(); assert(settings.places_places["https://a.example/p"].page == 2, "closing early lost the place")
-- another page count: same share of the article; a page turned meanwhile stays
long = nil; settings.places_places["https://a.example/p"] = { page = 6, pages = 8, time = 1 }; queue = {}
pv, box = open_page("https://a.example/p", "# P"); assert(box.page_number == 3, "scaled place " .. box.page_number); pv:onCloseWidget()
for i = 1, 250 do local p, b = open_page("https://a.example/n" .. i, "# " .. i); b.page_number = 2; now = now + 1; p:onCloseWidget() end
local kept = 0; for _ in pairs(settings.places_places) do kept = kept + 1 end; assert(kept == 200 and settings.places_places["https://a.example/n250"], "places limit")
sub[2].sub_item_table[3].callback(); files.article = nil
long, pending, swaps, paints, started, stopped, queue = nil, false, 0, 0, 0, 0, {}
local function page()
    local v = setmetatable({}, { __index = viewer })
    v:init()
    return v
end
pending = true
local v = page()
assert(seen.html == "<p>x</p>" and not running, "text waited for pictures")
run(); assert(running and swaps == 0)
v.scroll_widget.htmlbox_widget.page_number = 3
finished, files[output] = true, '<img src="abc.img">'
run(3)
assert(swaps == 1 and paints == 1 and v.scroll_widget.htmlbox_widget.page_number == 3 and v.scroll_widget.v_scroll_bar.enable)
v = page(); run(); local late = queue[1]; local old_output = output
v:handleBack(); assert(v.back and stopped == 1 and not running)
v = page(); run(); assert(old_output ~= output)
late(); assert(running and swaps == 1, "late callback replaced next page")
local previous = v; late = queue[1]; v = page(); run()
previous:onCloseWidget(); late(); assert(stopped == 2 and running and swaps == 1, "wrong page stopped")
v:onCloseWidget(); assert(stopped == 3 and not running)
v = page(); run(); rm:onSuspend(); assert(stopped == 4 and not running)
v = page(); run(); v:onLinkTapped({}); assert(stopped == 5 and not running)
v = page(); run(); rm:onExit(); assert(stopped == 6 and not running)
v = page(); v:onClose(); run(); assert(started == 7 and not running, "closed before download")
v = page(); run(); finished, files[output] = true, "<p>x</p>"; run(2)
assert(not running and swaps == 1 and #queue == 0, "laid out again when all images failed")
v = page(); run(); files[output] = '<img src="a.img">'; run()
assert(running and swaps == 2 and not files[output], "slow pictures: the first ones wait for the others")
files[output], finished = '<img src="a.img"><img src="b.img">', true; run(2); assert(not running and swaps == 3 and #queue == 0, "the others")
assert(sub[3].checked_func()); sub[3].callback(); commands = {}; viewer.init({}); assert(not sub[3].checked_func() and not seen.dithered and ran("%.show' '860'") == 0 and #queue == 0, "images although off")
assert(sub[4].text_func() == "Font: Noto Serif")
sub[4].sub_item_table[3].callback(); viewer.init({})
assert(sub[4].text_func() == "Font: MuPDF default" and seen.css:find("font-family: serif;", 1, true) and not seen.css:find("@font-face", 1, true))
sub[4].sub_item_table[2].callback(); sub[5].sub_item_table[1].callback(); sub[6].sub_item_table[5].callback(); assert(sub[4].text_func() == "Font: Noto Sans" and sub[5].text_func() == "Margins: None" and sub[6].text_func() == "Text size: 130%")
os.execute = function() end; viewer.init({}); assert(seen.html == "<pre>x</pre>" and seen.css:find("0px 0px") and seen.css:find("1.30em") and seen.css:find("NotoSans-Regular.ttf", 1, true), "plain text fallback")
os.execute = function(c) if c:find("--cached", 1, true) then error("helper unavailable") end end
viewer.init({ markdown = "<img src=x>" })
assert(seen.html == "<pre>&lt;img src=x&gt;</pre>", "raw markup in fallback")
print("readingmode: all checks passed")

-- Saved articles
do
    local disk, history, places, reset, full = {}, {}, {}, {}, false
    local DIR = "/mnt/us/koreader/articles"
    disk[DIR] = true -- a folder
    io.open = function(p, mode)
        local data, at, out = disk[p], 0, mode and mode:find("w") and {}
        if not out and type(data) ~= "string" then return end
        local f = {}
        function f:write(...) if full then return nil, "no space left" end for _, s in ipairs{ ... } do out[#out + 1] = s end return f end
        function f:flush() return not full or nil end
        function f:close() if out then disk[p] = table.concat(out) end return true end
        function f:seek(whence, o) if whence == "end" then at = #data elseif whence == "set" then at = o elseif whence == "cur" then at = at + o end return at end
        function f:read(n) if at >= #data then return end local s = data:sub(at + 1, n == "*a" and -1 or at + n) at = at + #s return s end
        function f:lines() return function() if at >= #data then return end local line = data:match("^[^\n]*", at + 1) at = at + #line + 1 return line end end
        return f
    end
    os.remove = function(p) disk[p] = nil end
    os.rename = function(a, b) if not disk[a] then return end disk[b], disk[a] = disk[a], nil return true end
    local function basename(p) return p:match("[^/]+$") end
    local modules = {
        ["document/document"] = { extend = function(_, t) return t end }, ["ffi/blitbuffer"] = {},
        docsettings = { hasSidecarFile = function(_, p) return places[p] ~= nil end, open = function(_, p) return {
            readSetting = function(_, k) return places[p] and places[p][k] end, saveSetting = function(_, k, v) places[p] = places[p] or {} places[p][k] = v end,
            flush = function() return true end, purge = function() places[p] = nil end } end },
        readhistory = { hist = history, getIndexByFile = function(_, p) for i, h in ipairs(history) do if h.file == p then return i end end end,
            addItem = function(self, p) local i = self:getIndexByFile(p) if i then table.remove(history, i) end table.insert(history, 1, { file = p, select_enabled = true }) end,
            removeItem = function(_, _, i) table.remove(history, i) end, _flush = function() end, ensureLastFile = function() end },
        datetime = { secondsToDate = tostring, secondsToDateTime = tostring },
        readcollection = { favorite = {}, isFileInCollections = function(self, p, any) assert(any) return self.favorite[p] end, removeItem = function(self, p) self.favorite[p] = nil end },
        ["ui/widget/booklist"] = { resetBookInfoCache = function(p) reset[basename(p)] = true end },
        ["document/documentregistry"] = { addProvider = function(self, ending, _, provider) self[ending] = provider end },
        ["ffi/util"] = { template = function(s, ...) local a = { ... } return (s:gsub("%%(%d)", function(n) return tostring(a[tonumber(n)]) end)) end, realpath = function(p) return p end,
            fsyncOpenedFile = function() end, usleep = function() end, fsyncDirectory = function() end, runInSubProcess = function(f) f() return 5 end, isSubProcessDone = function() return true end },
        ["libs/libkoreader-lfs"] = { mkdir = function(p) disk[p] = disk[p] or true end, attributes = function(p, k) local d = disk[p] if d then return k == "size" and (type(d) == "string" and #d) or k == "modification" and 7 or type(d) == "string" and "file" or "directory" end end,
            dir = function(d) local names = {} for p in pairs(disk) do if p:sub(1, #d + 1) == d .. "/" then names[#names + 1] = basename(p) end end table.sort(names) local i = 0 return function() i = i + 1 return names[i] end end },
        util = { fixUtf8 = function(s) return s end, diskUsage = function() return { available = 1e9 } end, getFriendlySize = function(n) return n .. " B" end },
        luasettings = { open = function() return { data = {}, readSetting = function(self, k) return self.data[k] end, saveSetting = function(self, k, v) self.data[k] = v end, delSetting = function(self, k) self.data[k] = nil end, flush = function() end } end },
        datastorage = { getSettingsDir = function() return "/settings" end, getFullDataDir = function() return "/mnt/us/koreader" end },
        gettext = setmetatable({ ngettext = function(a, b, n) return n == 1 and a or b end }, { __call = function(_, s) return s end }),
    }
    for k, v in pairs(modules) do package.loaded[k] = v package.preload[k] = nil end
    local UI = require("ui/uimanager") UI._window_stack = {} UI.tickAfterNext = function(_, f) f() end
    UI.scheduleIn = function(_, _, f, ...) local a = { ... } table.insert(queue, function() f(unpack(a)) end) end UI.nextTick = function(self, f, ...) self:scheduleIn(0, f, ...) end
    queue, shown = {}, {}

    local Article = dofile(dir .. "/readingmode.koplugin/articledocument.lua")
    local meta = { url = "https://a.example/x", title = "A: title", site = "a.example", saved = 12 }
    disk["/show/1a.img"], disk["/show/2b.img"] = "first", "second!"
    local pics = { { name = "1a.img", size = 5 }, { name = "2b.img", size = 7 } }
    assert(Article.write("/f", meta, "Some\n\ntext", "/show", pics) and not disk["/f.part"])
    local a = Article.read("/f")
    assert(a.whole and a.url == meta.url and a.title == meta.title and a.saved == 12 and a.text == "Some\n\ntext" and #a.pictures == 2, "round trip")
    disk["/show/1a.img"], disk["/show/2b.img"] = nil, nil
    assert(Article.unpack("/f", a, "/show") == 2 and disk["/show/1a.img"] == "first" and disk["/show/2b.img"] == "second!", "unpack")
    for p in pairs(disk) do assert(not p:find("%.part$"), "half a picture left") end
    local good = disk["/f"]
    disk["/f"] = good:sub(1, -2) a = Article.read("/f") assert(a.whole and #a.pictures == 1, "a cut picture counts as missing")
    disk["/f"] = good:sub(1, -14) a = Article.read("/f") assert(not a.whole and #a.pictures == 0, "cut text")
    for _, bad in ipairs{ "", "\0\1\2", "url: x\nlength: -5\n\n", "length: 3\n\nabc", "url: x\nlength: 99999999999\n\nabc" } do disk["/f"] = bad a = Article.read("/f") assert(a and not a.whole, "damaged") end
    disk["/f"] = "url: x\nlength: 1\npicture: ../a.img 1\npicture: /1a.img 1\n\nabc" assert(#Article.read("/f").pictures == 0, "a path as a picture's name")
    assert(Article.read("/none") == nil and Article.unpack("/none", a, "/show") == 0)
    disk["/f"] = "old" full = true assert(not Article.write("/f", meta, "new")) full = false assert(disk["/f"] == "old", "full disk") disk["/f.part"] = nil
    assert(not Article.write("/f", meta, "new", "/show", { { name = "9.img", size = 1 } }) and disk["/f"] == "old" and not disk["/f.part"], "a missing picture")
    disk["/f"] = nil assert(not Article.write("/f", meta, "new", nil, nil, true) and not disk["/f"] and not disk["/f.part"], "deleted meanwhile")

    local M = dofile(dir .. "/readingmode.koplugin/articles.lua")
    for from, to in pairs{
        ["HTTP://A.Example/X?utm_source=m&id=7&fbclid=z#part"] = "http://a.example/X?id=7", ["https://a.example"] = "https://a.example/", ["https://a.example?utm_medium=x"] = "https://a.example",
        ["https://a.example/#/story/1"] = "https://a.example/#/story/1", ["https://a.example/p?ref=1&s=2"] = "https://a.example/p?ref=1&s=2", ["https://a.example/p?"] = "https://a.example/p",
    } do assert(M.address(from) == to or from:find("%?utm_medium"), from .. " -> " .. M.address(from)) end
    local ui = { webbrowser = nil }
    M.start{ show = "/show", ui = function() return ui end, save_place = function(v) M.save_place(v, v.at or 1, 10) end }
    assert(require("document/documentregistry").webarticle.callback == M.open)
    local clock = 100 os.time = function() clock = clock + 1 return clock end
    local function read_page(url, text, at)
        local v = { readingmode_url = M.address(url), markdown = text or "# Title\n\ntext", at = at, scroll_widget = { html_body = "" } }
        M.opened(v, { markdown = v.markdown }) for _ = 1, 3 do run() end
        return v
    end
    local v = read_page("https://a.example/1", nil, 4)
    assert(v.readingmode_article == DIR .. "/Title (a.example).webarticle" and history[1].file == v.readingmode_article and M.place("https://a.example/1").page == 4, "saved")
    assert(places[v.readingmode_article].percent_finished == 0.4 and places[v.readingmode_article].summary.exclude_from_goals)
    assert(read_page("https://a.example/1#x").readingmode_article == v.readingmode_article and #history == 1, "twice")
    assert(read_page("https://a.example/2").readingmode_article == DIR .. "/Title (a.example) 2.webarticle", "same title")
    assert(basename(read_page("https://www.b.example:80/3", "Title: a/b\\c:*?\"<>|. \n\ntext").readingmode_article) == "a_b_c______ (b.example).webarticle", "file name")
    -- pictures that come later
    disk["/show/1a.img"] = "first" v = read_page("https://a.example/1") v.scroll_widget.html_body = '<img src="1a.img" width="5"><img src="1a.img">'
    M.swapped(v) for _ = 1, 3 do run() end
    assert(#Article.read(v.readingmode_article).pictures == 1 and not M.busy(), "pictures saved")
    -- the oldest go, favorites stay
    settings.readingmode_articles = 10
    local fav = read_page("https://a.example/fav", "# Favorite\n\ntext").readingmode_article require("readcollection").favorite[fav] = true
    for i = 1, 14 do read_page("https://c.example/" .. i, "# Story " .. i .. "\n\ntext") end
    local left = 0 for p in pairs(disk) do if p:find("%.webarticle$") then left = left + 1 end end
    assert(left == 11 and disk[fav] and not disk[DIR .. "/Story 4 (c.example).webarticle"] and disk[DIR .. "/Story 5 (c.example).webarticle"] and #history == 11 and places[DIR .. "/Story 4 (c.example).webarticle"] == nil and reset["Story 4 (c.example).webarticle"], "limit")
    -- menu
    local items = M.menu().sub_item_table_func()
    assert(items[1].text == "10" and items[1].checked_func() and items[2].text == "30 (default)" and items[5].text_func():find("11 articles"))
    items[3].callback() assert(settings.readingmode_articles == 50 and #shown == 0, "more is no question")
    items[1].callback() assert(settings.readingmode_articles == 10 and #shown == 0, "nothing to remove")
    disk[DIR .. "/half.webarticle.part"] = "x" disk[DIR .. "/other.txt"] = "x"
    items[6].callback() assert(top().kind == "confirm" and top().text:find("all 11") and disk[fav]) top().ok_callback()
    left = 0 for p in pairs(disk) do if p:find("^" .. DIR:gsub("%p", "%%%0") .. "/") then left = left + 1 assert(p:find("other.txt")) end end
    assert(left == 1 and #history == 0 and next(places) == nil and not items[6].enabled_func(), "remove all")
    -- no space: text only; no folder: not at all
    v = read_page("https://a.example/1") require("util").diskUsage = function() return { available = 100 * 1024 * 1024 } end
    v.scroll_widget.html_body = '<img src="1a.img">' M.swapped(v) for _ = 1, 3 do run() end
    assert(#Article.read(v.readingmode_article).pictures == 0, "saved pictures without space")
    full = true v = read_page("https://a.example/full") assert(not v.readingmode_article and not M.save_place(v, 3, 9), "saved on a full disk") full = false
    -- the last book is a book
    table.insert(history, { file = "/b.epub", select_enabled = true }) settings.lastfile = history[1].file
    require("readhistory"):ensureLastFile() assert(settings.lastfile == "/b.epub", "last book")
end
print("articles: all checks passed")
