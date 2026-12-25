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
    flush = function() settings_written = (settings_written or 0) + 1 last_steps = "write" end,
}
local function widget(kind) return { new = function(_, o) o.kind = kind; return o end } end
local base = { extend = function(_, o) o.__index = o; o.new = function(c, x) return setmetatable(x, c) end; return o end }
local http = { request = nil }
local mods = {
    ["ui/widget/buttondialog"] = widget("overlay"), ["ui/widget/infomessage"] = widget("info"),
    ["ui/widget/inputdialog"] = { new = function(_, o) o.kind = "input"; o.getInputText = function() return o.typed end; o.onShowKeyboard = function() end; return o end },
    ["ui/widget/notification"] = widget("note"), ["ui/widget/confirmbox"] = widget("confirm"),
    device = { input = { inhibitInputUntil = function(self, how) assert(how == 0.8 and last_steps == "show paint" or how == true); last_steps = "pause"; self.dropped = (self.dropped or 0) + 1 end }, isKindle = function() return true end, screen = { scaleBySize = function(_, n) return n * 2 end, getWidth = function() return 1000 end, getHeight = function() return 1500 end } }, pluginshare = {},
    dispatcher = { registerAction = function() end },
    ["ui/widget/container/widgetcontainer"] = base,
    ["ui/uimanager"] = {
        show = function(_, w) table.insert(shown, w) last_steps = "show" end,
        close = function(_, w) for i = #shown, 1, -1 do if shown[i] == w then table.remove(shown, i) end end end,
        getTopmostVisibleWidget = function() return shown[#shown] end, forceRePaint = function() last_steps = last_steps .. " paint" end,
        isWidgetShown = function(_, w) for _, s in ipairs(shown) do if s == w then return true end end return false end,
        scheduleIn = function(_, s, f) delay = s; table.insert(queue, f) end, nextTick = function(_, f) table.insert(queue, 1, f) end,
        unschedule = function(_, f) for i = #queue, 1, -1 do if queue[i] == f then table.remove(queue, i) end end end,
        preventStandby = function() awake = awake + 1 end, allowStandby = function() awake = awake - 1; assert(awake >= 0) end,
    },
    ["libs/libkoreader-lfs"] = {
        attributes = function(p, k) if p == "/var/tmp/quickshare" then return "directory" end; if files[p] then return k == "mode" and "file" or k == "size" and #files[p] or {} end end,
        dir = function(d) local names = {}; for p in pairs(files) do local n = p:match("^" .. d .. "/([^/]+)$"); if n then names[#names + 1] = n end end
            local i = 0; return function() i = i + 1; return names[i] end end,
    },
    ["ffi/sha2"] = { md5 = function(s) local n = 7; for i = 1, #s do n = (n * 31 + s:byte(i)) % 2 ^ 40 end return "sum" .. n end },
    gettext = function(s) return s end, logger = { info = function() end, warn = function(...) warned = table.concat({ ... }, " ") end },
    socketutil = { set_timeout = function() end }, socket = { gettime = function() return 0 end },
    datastorage = { getSettingsDir = function() return "/settings" end },
    luasettings = { open = function() return { readSetting = function(_, k) return settings["places_" .. k] end, saveSetting = function(_, k, v) settings["places_" .. k] = v end, flush = function() end } end },
    util = { shell_escape = function(a) return "'" .. table.concat(a, "' '") .. "'" end, diskUsage = function() return { available = settings.room } end },
    ["apps/reader/readerui"] = { showReader = function(_, p) table.insert(shown, { opened_file = p }) end },
}
for k, v in pairs(mods) do package.preload[k] = function() return v end end
setmetatable(mods["ui/uimanager"], { __index = function(_, k) if k == "_window_stack" then local t = {} for i, w in ipairs(shown) do t[i] = { widget = w } end return t end end })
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
os.remove = function(p) if p ~= stuck then files[p] = nil end end
io.open = function(p, mode)
    if mode and mode:find("w") then return { write = function(_, t) files[p] = t return true end, close = function() return true end } end
    local s, at = files[p], 0
    if not s or broken == "open" and mode == "r+" then return end
    local function works(what) return mode ~= "r+" or broken ~= what end
    return { read = function(_, n) return s:sub(at + 1, type(n) == "number" and at + n or -1) end,
        close = function() return works("close") end, flush = function() return works("flush") end,
        write = function(_, t) assert(mode == "r+") if works("write") then s = s:sub(1, at) .. t .. s:sub(at + #t + 1) files[p] = s return true end end,
        seek = function(_, whence, o) if not works("seek") then return end at = (whence == "end" and #s or 0) + (o or 0); return at end }
end
local function ran(what) local n = 0; for _, c in ipairs(commands) do if c:find(what) then n = n + 1 end end; return n end
local function top() return shown[#shown] or {} end
--- Answers the question about a link: "Open", "Read later" or "Decline"; `sheet`: as SimpleUI does, closed first.
local function answer(word, sheet)
    local box, tap = shown[#shown], nil
    assert(box.kind == "confirm" and box.no_ok_button and box.cancel_text == "Decline" and box.dismissable == nil, "not a question about a link")
    if word == "Decline" then tap = box.cancel_callback end
    for _, b in ipairs(box.other_buttons[1]) do if b.text == word then tap = b.callback end end
    if sheet then mods["ui/uimanager"]:close(box) tap() else tap() mods["ui/uimanager"]:close(box) end
end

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
assert(top().kind == "confirm" and top().text:find("Link from Pixel, 1 more after it") and top().text:find("a.example/x%?q=1"))
assert(mods.device.input.dropped == 1, "waiting taps can answer the question")
local box; answer("Open"); run(3)
assert(opened[1] == "https://a.example/x?q=1" and #opened == 1 and top().page, "the next question or the overlay covers the page")
receive("link\thttps://now.example/\tB\tPixel\n"); run(); assert(top().text:find("now.example"), "a link sent while reading waits"); answer("Decline"); run(2); assert(top().page)
table.remove(shown); run(1); assert(top().kind == "confirm" and top().text:find("Pixel\n\nb.example"), "second link not asked")
local list = files[LIST]; answer("Decline", true); run(2)
assert(#opened == 1 and #files[LIST] == #list and not files[LIST]:find("b.example") and files[LIST]:find("a.example") and top().kind == "overlay", "declined link still listed, or no overlay")
receive("text\tShared text.txt\t\tPixel\n"); run()
assert(top().kind == "confirm" and top().text:find("Text from Pixel") and top().text:find("Shared text.txt"))
files["/mnt/us/received/Shared text.txt"] = "text"; answer("Decline"); assert(not files["/mnt/us/received/Shared text.txt"] and not files[LIST]:find("Shared text"), "declined text kept")
receive("link\thttps://long.example/\t" .. string.rep("x", 256 * 1024)); run(2)
assert(top().kind == "overlay", "unfinished line")
receive("\tPixel\n"); run(); assert(top().text:find("long.example")); files[LIST] = files[LIST]:gsub("long.ex", "LONG.ex"); answer("Decline"); assert(files[LIST]:find("LONG.example"), "blanked a line that is not the same")
-- a declined item that could not be deleted: says so
local function said() for i, w in ipairs(shown) do if w.kind == "info" and w.text:find("could not be deleted. You can still find it") then table.remove(shown, i) return true end end end
assert(said()); run(1)
for _, what in ipairs{ "open", "seek", "write", "flush", "close" } do
    receive("link\thttps://stays.example/\t\tPixel\n"); run(1); assert(top().text:find("stays.example")); broken = what; answer("Decline", what == "seek"); broken = nil; assert(said(), what .. " failed in silence"); run(1)
end
receive("text\tStuck.txt\t\tPixel\n"); files["/mnt/us/received/Stuck.txt"], stuck = "text", "/mnt/us/received/Stuck.txt"; run(1)
answer("Decline"); assert(said() and files[LIST]:find("Stuck.txt"), "a text that is still there has left the list"); files[stuck], stuck = nil, nil; run(1)
receive("text\tGone.txt\t\tPixel\n"); run(1); answer("Decline"); assert(not said() and not files[LIST]:find("Gone.txt")); run(1)
-- a long address: where it leads stays visible, whole characters only, and the full one is opened
local function asked(url) receive("link\t" .. url .. "\t\tPixel\n"); run(1); local t = top().text:match("\n\n(.*)$"); answer("Decline"); run(1); return t end
local far = "https://www.news.example/caf\195\169/" .. ("\226\130\172"):rep(2000)
local text = asked(far); assert(text == "news.example/caf\195\169/" .. ("\226\130\172"):rep(101) .. "\226\128\166", text)
assert(asked("https://bank.example" .. ("x"):rep(300) .. "@other.example/a") == "other.example/a", "hides where it leads")
text = asked("https://" .. ("a."):rep(200) .. "owner.example/path/" .. ("b"):rep(500)); assert(text:find("^\226\128\166.*owner%.example/path/b+\226\128\166$") and #text < 130, text)
text = asked("https://x.example/\255\128\128\128" .. ("\128"):rep(900)); assert(#text < 30, "stray bytes")
receive("link\t" .. far .. "\t\tPixel\n"); run(1); answer("Open"); run(3); assert(table.remove(opened) == far, "not the whole address"); table.remove(shown); run(1)
-- read later: kept by the Reading mode plugin; without it the link stays in the list
receive("link\thttps://later.example/\t\tPixel\n"); run(); answer("Read later"); run(1)
assert(top().text:find("Received items") and top().text:find("later.example") and files[LIST]:find("later.example"), "link lost"); table.remove(shown); run(1)
local kept_later = {}; fm_ui.readingmode = { readLater = function(_, what) table.insert(kept_later, what) return true end }
receive("text\tNote.txt\t\tPixel\n"); run(1); assert(top().text:find("Text from Pixel")); answer("Read later", true); run(1); assert(kept_later[1] == "/mnt/us/received/Note.txt" and top().kind == "note" and #opened == 1); table.remove(shown); run(1)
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
    -- something else closes all windows: that is no answer, and it blocks nothing
    receive("link\thttps://zero.example/\t\tPixel\n"); run(); assert(top().text:find("zero.example")); table.remove(shown); run(2)
    assert(top().kind == "confirm" and top().text:find("zero.example") and files[LIST]:find("zero.example"), "a closed question counts as an answer"); answer("Decline"); run(1); assert(top() == home_ui)
    -- the question comes back after sleep, and later links are asked about too
    receive("link\thttps://one.example/\t\tPixel\n"); run(); assert(top().kind == "confirm" and top().text:find("one.example"))
    table.remove(shown) -- SimpleUI closes it by itself
    fm:onSuspend(); run(2); assert(top() == home_ui and #queue == 0)
    fm:onResume(); run(1); assert(top().kind == "confirm" and top().text:find("one.example"), "question lost in sleep")
    answer("Decline")
    receive("link\thttps://two.example/\t\tPixel\n"); run(); assert(top().text:find("two.example"), "no more questions")
    answer("Decline"); files[OUT .. "/client.log"] = "1 ANNOUNCING"; run(2)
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
    -- a text kept for later is read; a file with that place in the list is not ours to take out
    local read_now = {}; receive("file\tn.txt\t\tPixel\n"); run(1); assert(top().text:find("no longer")); table.remove(shown)
    receive("text\tNote.txt\t\tPixel\n"); fm.ui.readingmode = { notLater = function(_, f) table.insert(read_now, f) end }
    for _, f in ipairs{ "/mnt/us/received/n.txt", "/mnt/us/books/Note.txt", "/mnt/us/received/Note.txt" } do fm.ui.document = { file = f }; fm:onReaderReady(); table.remove(shown) end
    fm.ui.document = nil; assert(#read_now == 1 and read_now[1] == "/mnt/us/received/Note.txt", "text read"); run(1); answer("Decline"); run(1); assert(top() == home_ui)
    local item = menu.quickshare_settings.sub_item_table[5]; assert(#menu.quickshare_settings.sub_item_table == 6 and item.checked_func())
    item.callback(); assert(#tabs == 5 and not item.checked_func()); run(2); assert(top().kind == "overlay" and not top().dismissable, "nothing on screen without the button")
    max = 5; item.callback(); assert(#tabs == 5 and top().text:find("full")); table.remove(shown); max = 6
    local other = make(); run(2); assert(#tabs == 5, "put back although the user took it out")
    other:onExit(); run(3); settings = {}
    -- KOReader starts again: questions that nobody answered are asked once more, in their order, others never
    local function restart()
        fm:onExit(); fm:onCloseWidget(); run(3); shown, queue = {}, {}
        QS = dofile(dir .. "/quickshare.koplugin/main.lua"); fm = make(); fm.ui.readingmode = { readLater = function() return true end }; run(2)
    end
    files[LIST] = nil; shown, queue, opened = {}, {}, {}; restart()
    receive("link\thttps://before.example/\t\tPixel\n"); restart(); assert(#queue == 0 and top().kind == nil, "asked about an old link")
    fm:onShowQuickShare(); for _, l in ipairs{ "no", "opened", "kept", "first", "second" } do receive("link\thttps://" .. l .. ".example/\t\tPixel\n") end run(2)
    assert(#settings.quickshare_unanswered == 5 and last_steps ~= "write", "settings written while the question waits")
    for _, one in ipairs(settings.quickshare_unanswered) do for _, v in pairs(one) do assert(not tostring(v):find("example"), "the address is in the settings") end end local writes = settings_written; run(3); assert(settings_written == writes, "writes the settings all the time")
    answer("Decline"); assert(#settings.quickshare_unanswered == 4, "noted too late"); run(1); answer("Open"); run(2); assert(#opened == 1); table.remove(shown); run(2); answer("Read later"); run(2)
    assert(shown[#shown - 1].text == "Link saved in To Be Read" and top().text:find("first.example") and #settings.quickshare_unanswered == 2)
    restart(); assert(top().text:find("Link from Pixel, 1 more after it\n\nfirst.example") and #settings.quickshare_unanswered == 1, "not asked again")
    -- SimpleUI's Home opens over the question at the start: the question comes back on top, once
    shown[#shown + 1] = { covers_fullscreen = true, kind = "home" }; run(1); local count = 0 for _, w in ipairs(shown) do if w.text and w.text:find("first.example") then count = count + 1 end end
    assert(count == 1 and top().text:find("first.example"), "the question is behind Home"); shown[#shown + 1] = { kind = "small" }; run(1); assert(top().kind == "small", "asked again over a small window"); table.remove(shown)
    fm:onSuspend(); fm:onResume(); run(1); assert(top().text:find("first.example"), "sleep is no answer the second time either")
    restart(); assert(top().text:find("second.example") and settings.quickshare_unanswered == nil, "asked a third time, or the other one was forgotten")
    restart(); assert(#queue == 0 and top().kind == nil and #opened == 1, "asked for ever")
    -- notes from before there were checksums, or damaged ones: not asked about, and gone at once
    receive("link\thttps://earlier.example/\t\tPixel\n"); restart(); local at = files[LIST]:find("link\thttps://earlier", 1, true) - 1
    for _, old in ipairs{ { { at = at, what = "https://earlier.example/" } }, { { at = at } }, { { sum = "x" } }, { 5 }, "x", { { at = {}, sum = {} } } } do
        settings.quickshare_unanswered = old; restart(); assert(top().kind == nil and settings.quickshare_unanswered == nil, "old notes kept: " .. tostring(top().text) .. tostring(settings.quickshare_unanswered))
    end
    -- not when questions are turned off meanwhile
    fm:onShowQuickShare(); receive("link\thttps://third.example/\t\tPixel\n"); run(2); assert(top().text:find("third.example"))
    settings.quickshare_ask = false; restart(); assert(#queue == 0 and top().kind == nil and #opened == 1); fm:onExit(); settings = {}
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
lv = setmetatable({}, { __index = viewer }); lv:init()
do
    local box = lv.scroll_widget.htmlbox_widget
    local load = box.setContent
    function box:setContent(html) if html == long then error("layout failed") end load(self, html) end
    run()
    assert(box.document and lv.readingmode_rest == long and lv.readingmode_partial, "excerpt counted as a whole article")
end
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
-- the disk in memory: too little room for pictures, or none at all; the queue makes way for a page
do
    local function upvalue(f, name, new)
        for i = 1, 60 do
            local n, value = debug.getupvalue(f, i)
            if n == name then if new ~= nil then debug.setupvalue(f, i, new) end return value end
        end
        error("no " .. name)
    end
    local article, told = upvalue(RM.onSuspend, "article"), {}
    local before = upvalue(article, "articles")
    upvalue(article, "articles", { queue = function(what) told[#told + 1] = what end, swapped = function() told[#told + 1] = "swapped" end })
    if not sub[3].checked_func() then sub[3].callback() end
    commands, queue, started = {}, {}, 0
    os.execute = function(c) table.insert(commands, c) output = c:match("'(/var/tmp/readingmode%.11%-%d+%.html)'") if output then files[output] = "<p>x</p>" return 512 end end
    settings.room = 5 * 1024 * 1024 v = page() assert(told[1] == "pause" and #told == 1) run()
    assert(started == 0 and told[2] == "swapped" and #queue == 0 and not v.readingmode_loading and seen.html == "<p>x</p>", "pictures without room")
    settings.room = nil v = page() run() assert(started == 1 and running) v:onClose()
    told = {} pages["https://a.example/it's"] = "<html>" settings.readingmode_default, settings.readingmode_fallback = "reader", "none"
    os.execute = function(c) table.insert(commands, c) if c:find("--format", 1, true) then files["/var/tmp/readingmode.md"] = "# Article" end end
    assert(get(G) == "# Article" and told[1] == "pause", "the queue goes on while a page is loaded")
    -- a write that does not fit says nothing, or only closing the file does
    local open = io.open
    for _, short in ipairs{ "write", "close" } do
        io.open = function(p, mode) if mode and mode:find("w") then files[p] = "ha" return { write = function() return short ~= "write" or nil end, close = function() return short ~= "close" or nil end } end return open(p, mode) end
        commands = {} t, code = get(G) assert(t == "" and code:find("not saved") and ran("%-%-format") == 0 and not files["/var/tmp/readingmode.html"], "converted half a page: " .. tostring(code))
        viewer.init({ markdown = "a < b" }) assert(seen.html == "<pre>a &lt; b</pre>" and ran("%-%-cached") == 0, "showed half a page")
        io.open = open
    end
    -- for the queue: with pictures, or text only
    local fetch_later = upvalue(RM.init, "fetch_later")
    os.execute = function(c)
        table.insert(commands, c)
        if c:find("--format", 1, true) then files["/later/1/page.md"] = "# Article" else files["/later/1/page.html"] = '<img src="1a.img">' end
    end
    commands = {} local text, _, html = fetch_later("https://a.example/it's", "/later/1") assert(text == "# Article" and html:find("1a.img") and ran("'%-%-background'.*'/later/1'") == 1)
    settings.room = 5 * 1024 * 1024 files["/later/1/page.html"] = nil commands = {} text, _, html = fetch_later("https://a.example/it's", "/later/1") assert(text == "# Article" and not html and ran("%-%-background") == 0, "pictures without room")
    settings.room = nil upvalue(fetch_later, "TMP", "/var/tmp/readingmode") upvalue(article, "articles", before)
end
print("readingmode: all checks passed")

-- Saved articles
do
    local disk, history, places, reset, full = {}, {}, {}, {}, false
    local hold, held = false, nil -- a process that takes a while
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
    local stuck -- a file that cannot be deleted
    os.remove = function(p) if p ~= stuck then disk[p] = nil end end
    os.rename = function(a, b) if not disk[a] then return end disk[b], disk[a] = disk[a], nil return true end
    local function basename(p) return p:match("[^/]+$") end
    local function copy(t) if type(t) ~= "table" then return t end local c = {} for k, v in pairs(t) do c[k] = copy(v) end return c end
    local stored, list_full = nil, false -- KOReader's file of collections
    local written = disk -- settings files hold the table that dofile would return
    local load_file = dofile dofile = function(p) if p == "/settings/collection.lua" then return stored end if p:find("^/settings/") then return written[p] end return load_file(p) end
    local modules = {
        ["document/document"] = { extend = function(_, t) return t end }, ["ffi/blitbuffer"] = {},
        docsettings = { hasSidecarFile = function(_, p) return places[p] ~= nil end, open = function(_, p) local data = copy(places[p] or {}) return {
            readSetting = function(_, k) return data[k] end, saveSetting = function(_, k, v) data[k] = v end, delSetting = function(_, k) data[k] = nil end,
            flush = function() if not full then places[p] = copy(data) end return true end, purge = function() places[p] = nil end } end }, -- "written" on a full disk too, as KOReader's
        readhistory = { hist = history, getIndexByFile = function(_, p) for i, h in ipairs(history) do if h.file == p then return i end end end,
            addItem = function(self, p) local i = self:getIndexByFile(p) if i then table.remove(history, i) end table.insert(history, 1, { file = p, select_enabled = true }) end,
            removeItem = function(_, _, i) table.remove(history, i) end, _flush = function() end, ensureLastFile = function() end },
        datetime = { secondsToDate = tostring, secondsToDateTime = tostring },
        readcollection = { coll = {}, coll_settings = {}, addCollection = function(self, n) self.coll[n] = {} end, write = function(self, which) assert(which["To Be Read"]) if not list_full then local t = {} for f, i in pairs(self.coll["To Be Read"] or {}) do t[#t + 1] = { file = f, order = i.order } end stored = { ["To Be Read"] = t } end self.writes = (self.writes or 0) + 1 end,
            updateItem = function(self, a, b) for _, c in pairs(self.coll) do if c[a] then c[b], c[a] = c[a], nil c[b].file = b end end end, favorite = {}, isFileInCollections = function(self, p, any) assert(any) for _, c in pairs(self.coll) do if c[p] then return true end end return self.favorite[p] end, removeItem = function(self, p) self.favorite[p] = nil for _, c in pairs(self.coll) do c[p] = nil end end },
        ["ui/widget/booklist"] = { resetBookInfoCache = function(p) reset[basename(p)] = true end },
        ["document/documentregistry"] = { addProvider = function(self, ending, _, provider) self[ending] = provider end },
        ["ffi/util"] = { template = function(s, ...) local a = { ... } return (s:gsub("%%(%d)", function(n) return tostring(a[tonumber(n)]) end)) end, realpath = function(p) return p end,
            fsyncOpenedFile = function() end, usleep = function() end, fsyncDirectory = function() end, runInSubProcess = function(f) if hold then held = f else f() end return 5 end, isSubProcessDone = function() return not held end,
            terminateSubProcess = function() held = nil end, purgeDir = function(d) for p in pairs(disk) do if p:sub(1, #d + 1) == d .. "/" then disk[p] = nil end end end },
        ["libs/libkoreader-lfs"] = { mkdir = function(p) disk[p] = disk[p] or true end, attributes = function(p, k) local d = disk[p] if d then return k == "size" and (type(d) == "string" and #d) or k == "modification" and 7 or type(d) == "string" and "file" or "directory" end end,
            dir = function(d) local names = {} for p in pairs(disk) do if p:sub(1, #d + 1) == d .. "/" then names[#names + 1] = basename(p) end end table.sort(names) local i = 0 return function() i = i + 1 return names[i] end end },
        util = { fixUtf8 = function(s) return s end, diskUsage = function() return { available = 1e9 } end, getFriendlySize = function(n) return n .. " B" end },
        luasettings = { open = function(_, file) return { data = copy(written[file]) or {}, readSetting = function(self, k) return self.data[k] end, saveSetting = function(self, k, v) self.data[k] = v end, delSetting = function(self, k) self.data[k] = nil end, flush = function(self) written[file] = full and "short write" or copy(self.data) end } end },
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
    local net = { up = false, busy = false, asked = {} } -- for articles to read later
    local Loading = dofile(dir .. "/readingmode.koplugin/loading.lua")
    local host = { show = "/show", ui = function() return ui end, save_place = function(v) M.save_place(v, v.at or 1, 10) end,
        explain = Loading.explain, later = "/later", connected = function() return net.up end, loading = function() return net.busy end,
        fetch = function(url, folder)
            table.insert(net.asked, url) assert(not url:find("explode"), "boom")
            local page = net[url] if not page then return nil, { "Reader: HTTP 404", "Jina: HTTP 404" } end
            if type(page) == "string" and page:find("^!") then return nil, { page:sub(2) } end
            disk[folder .. "/1a.img"] = "first"
            return page[1], page[2] or url, '<img src="1a.img">'
        end }
    M.start(host)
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
    assert(v.readingmode_meta.missing == "pictures" and not v.readingmode_save_failed, "picture failure not reported")
    full = true v = read_page("https://a.example/full") assert(not v.readingmode_article and not M.save_place(v, 3, 9), "saved on a full disk") full = false
    -- the page says so, and tries again
    full = true assert(v.readingmode_save_failed and not M.save_retry(v) and v.readingmode_save_failed, "failed save not told") M.page_menu(v) assert(top().buttons[1][1].text == "Try saving again") table.remove(shown) full = false
    assert(M.save_retry(v) and not v.readingmode_save_failed and Article.read(v.readingmode_article).whole and history[1].file == v.readingmode_article and M.save_retry(v), "not saved the second time") M.remove(v.readingmode_article)
    -- to be read later
    full = false require("util").diskUsage = function() return { available = 1e9 } end
    for p in pairs(disk) do if p:find("%.webarticle") then disk[p] = nil end end for i = #history, 1, -1 do history[i] = nil end
    for k in pairs(places) do places[k] = nil end
    settings.readingmode_articles = nil queue = {} for _ = 1, 3 do M.menu().sub_item_table_func()[2].callback() end
    local coll = require("readcollection").coll
    local function row() local t = {} for p, i in pairs(coll["To Be Read"] or {}) do assert(p == i.file) t[#t + 1] = i end table.sort(t, function(a, b) return a.order < b.order end) for i, v in ipairs(t) do t[i] = v.file:match("([^/]*) %(") end return table.concat(t, ",") end
    local function waits(name) return Article.read(DIR .. "/" .. name .. ".webarticle", true).pending end
    assert(M.later("ftp://x/") == false and M.later("/nowhere.txt") == false and not coll["To Be Read"])
    full = true assert(M.later("https://a.example/one") == false, "said yes on a full disk") full = false
    assert(M.later("https://www.a.example/one?utm_source=x") and M.later("https://a.example/two") and row() == "a.example_two,www.a.example_one", row())
    for _ = 1, 5 do run() end assert(#net.asked == 0 and waits("a.example_two (a.example)") and #history == 0 and M.next_unread() == nil, "asked without Wi-Fi")
    assert(M.is_pending("https://a.example/two") and not M.is_pending("https://a.example/three"))
    -- KOReader starts again, then there is Wi-Fi; oldest first, one at a time, not while a page gets its pictures
    net["https://www.a.example/one"], net["https://a.example/two"] = { "# First: story\n\ntext" }, { "# Second\n\ntext", "https://b.example/2?utm_medium=y" }
    M.queue("sleep") for _ = 1, 3 do run() end assert(#queue == 0, "looks for Wi-Fi during sleep")
    net.up = true M.queue("connected") run() assert(#queue == 0 and #net.asked == 0, "Wi-Fi woke the queue during sleep")
    net.up, net.busy = true, true M.queue("wake") for _ = 1, 3 do run() end assert(#net.asked == 0) net.busy = false
    run() assert(#net.asked == 1 and net.asked[1] == "https://www.a.example/one") for _ = 1, 6 do run() end
    local two = DIR .. "/Second (b.example).webarticle"
    assert(#net.asked == 2 and row() == "Second,First_ story" and Article.read(two).whole and #Article.read(two).pictures == 1 and not Article.read(two).pending and #history == 0, row())
    assert(#queue == 0, "keeps looking with nothing left") for p in pairs(disk) do assert(not p:find("^/later/") and not p:find("a.example_"), p) end
    assert(M.next_unread(two).title == "First: story" and M.next_unread().file == two and M.next_unread().site == "b.example")
    -- opened: leaves the list, enters History; the address of the link is known
    v = read_page("https://b.example/2", "# Second\n\ntext", 10) assert(v.readingmode_article == two and row() == "First_ story" and history[1].file == two and M.next_unread(two).title == "First: story" and M.next_unread(M.next_unread(two).file) == nil, "opened")
    assert(M.later("https://a.example/two") == true) for _ = 1, 3 do run() end -- the short link again: found by its own address only, then recognised
    assert(row() == "Second,First_ story" and Article.read(two).whole, row())
    local files_left = 0 for p in pairs(disk) do if p:find("%.webarticle") then files_left = files_left + 1 end end assert(files_left == 2, "the same article twice: " .. files_left)
    -- finished: 100 %, off the list, still in History; stays so when its last page is saved again, not when an earlier one is
    assert(M.finish(two) and places[two].percent_finished == 1 and places[two].summary.status == "complete" and row() == "First_ story" and history[1].file == two)
    M.save_place(v, 10, 10) assert(places[two].percent_finished == 1) M.save_place(v, 3, 10) assert(places[two].percent_finished == 0.3 and places[two].summary.status == "reading")
    M.finish(two) M.later("https://b.example/2") assert(places[two].percent_finished == 0 and not places[two].readingmode_place and row() == "Second,First_ story", "read again")
    M.remove(two) assert(not disk[two] and not places[two] and #history == 0 and row() == "First_ story" and M.place("https://b.example/2") == nil, "removed")
    -- failures: gone for good is not tried again, a website that did not answer is, later and later; a crash is no end either
    net["https://a.example/slow"] = "!Reader: timeout" net.asked = {}
    M.later("https://a.example/gone") M.later("https://a.example/slow") M.later("https://a.example/explode") for _ = 1, 8 do run() end
    local function times(what) local n = 0 for _, u in ipairs(net.asked) do if u:find(what) then n = n + 1 end end return n end
    assert(times("gone") == 1 and times("slow") == 1 and times("explode") == 1, "tried again at once")
    clock = clock + 200 for _ = 1, 6 do run() end assert(times("gone") == 1 and times("slow") == 2)
    clock = clock + 200 for _ = 1, 4 do run() end assert(times("slow") == 2, "no longer pause") M.queue("wake") for _ = 1, 6 do run() end assert(times("slow") == 3 and times("gone") == 1)
    shown = {} disk[DIR .. "/a.example_gone (a.example).webarticle"] = disk[DIR .. "/a.example_gone (a.example).webarticle"] or error("the link is lost")
    -- opened while it downloads: the queue lets go of it
    M.remove(DIR .. "/a.example_slow (a.example).webarticle") M.remove(DIR .. "/a.example_explode (a.example).webarticle")
    net["https://a.example/now"] = { "# Now\n\ntext" } hold = true M.later("https://a.example/now") for _ = 1, 3 do run() end assert(held, "not started")
    hold = false v = read_page("https://a.example/now", "# Now\n\ntext") assert(not held and v.readingmode_article == DIR .. "/Now (a.example).webarticle" and row() == "a.example_gone,First_ story" and history[1].file == v.readingmode_article, row())
    -- sleep in the middle of a download: it is wanted again
    hold = true net["https://a.example/sleep"] = { "# Sleep\n\ntext" } M.later("https://a.example/sleep") for _ = 1, 3 do run() end assert(held) M.queue("sleep") assert(not held)
    hold = false M.queue("wake") for _ = 1, 4 do run() end assert(row():find("^Sleep,"), row())
    -- Taken off the list and saved by the reader: stop downloading, keep the link on disk.
    local slow = DIR .. "/a.example_slow (a.example).webarticle"
    M.later("https://a.example/slow") coll["To Be Read"][slow] = nil require("readcollection"):write{ ["To Be Read"] = true }
    local asks = times("slow") for _ = 1, 3 do run() end assert(disk[slow] and times("slow") == asks, "removed or still wanted")
    M.later("https://a.example/slow") local old = coll["To Be Read"] coll["To Be Read"] = nil for _ = 1, 3 do run() end assert(disk[DIR .. "/a.example_slow (a.example).webarticle"], "link lost") coll["To Be Read"] = old
    -- unread ones do not count towards the limit
    settings.readingmode_articles = 10 for i = 1, 12 do net["https://u.example/" .. i] = { "# Unread " .. i .. "\n\ntext" } M.later("https://u.example/" .. i) for _ = 1, 4 do run() end end
    for i = 1, 14 do read_page("https://c.example/" .. i, "# Story " .. i .. "\n\ntext") end
    local unread, read = 0, 0 for p in pairs(disk) do if p:find("/Unread %d+ .*%.webarticle$") then unread = unread + 1 elseif p:find("/Story %d+ .*%.webarticle$") then read = read + 1 end end
    assert(unread == 12 and read == 10, "limit with unread ones " .. unread .. " " .. read)
    -- a link that waits stays as it is until its page is really saved
    queue, net.up = {}, false local function state_of(name) return Article.read(DIR .. "/" .. name .. ".webarticle", true).pending end
    assert(M.later("https://w.example/1") and state_of("w.example_1 (w.example)") == "waiting")
    full = true v = read_page("https://w.example/1", "# Wait\n\ntext") assert(v.readingmode_save_failed and state_of("w.example_1 (w.example)") == "waiting" and M.is_pending("https://w.example/1") and row():find("^w.example_1,"), "a failed save lost the link")
    full = false assert(M.save_retry(v) and v.readingmode_article == DIR .. "/Wait (w.example).webarticle" and not disk[DIR .. "/w.example_1 (w.example).webarticle"] and not row():find("w.example_1") and not row():find("Wait"), "saved, but still waiting")
    -- finished only when that is on the disk, in both places
    M.later("https://w.example/1") assert(row():find("^Wait,")) full = true assert(M.finish(v.readingmode_article) == false and row():find("^Wait,") and places[v.readingmode_article].summary.status ~= "complete", "finished on a full disk") full = false
    list_full = true assert(M.finish(v.readingmode_article) == false and row():find("^Wait,"), "not taken off the list on the disk") list_full = false assert(M.finish(v.readingmode_article) == true and not row():find("Wait"))
    assert(M.finish(v.readingmode_article) == true, "not in the list at all")
    -- cards: waiting, blocked, failed
    net.up, net["https://w.example/403"], net["https://w.example/503"] = true, "!Reader: HTTP 403\nJina: HTTP 403", "!Reader: HTTP 503"
    M.later("https://w.example/403") M.later("https://w.example/404") M.later("https://w.example/503") for _ = 1, 8 do run() end
    local blocked, gone = "w.example_403 (w.example)", "w.example_404 (w.example)" assert(state_of(blocked) == "blocked" and state_of(gone) == "failed" and state_of("w.example_503 (w.example)") == "waiting", "cards")
    assert(M.later("https://w.example/403") and state_of(blocked) == "waiting", "wanted again") for _ = 1, 5 do run() end assert(state_of(blocked) == "blocked")
    net.asked = {} assert(M.is_pending("https://w.example/403", "Reader: HTTP 403") == DIR .. "/" .. blocked .. ".webarticle" and M.is_pending("https://w.example/503", "Reader: HTTP 403")) for _ = 1, 5 do run() end
    assert(state_of("w.example_503 (w.example)") == "blocked" and #net.asked == 0) assert(M.is_pending("https://w.example/503") and state_of("w.example_503 (w.example)") == "waiting", "timeout after a refusal")
    assert(M.later("https://w.example/keep", "Reader: HTTP 403") and state_of("w.example_keep (w.example)") == "blocked" and row():find("^w.example_keep,")) for _ = 1, 5 do run() end for _, u in ipairs(net.asked) do assert(not u:find("keep"), "downloaded by itself") end
    -- a page that could not be loaded: what is offered
    local kept, why, there = {}, nil, false local Web = { handleFetchError = function() error("the browser's own message") end } Web.__index = Web
    function Web:runWhenReachable(_, action) action() end function Web:openDirectUrl(url) self:runWhenReachable(url, function() Loading.failed(url, why) self:handleFetchError(why) end) end
    local web = setmetatable({}, Web) queue, shown = {}, {} Loading.start({ later = function(u, w) kept = { u, w } return true end, pending = function() return there end, remove = function() end }, function() return web end) run()
    local function offers(reason) why, shown = reason, {} web:openDirectUrl("https://a.example/x") local words = {} for _, b in ipairs((top().other_buttons or { {} })[1]) do words[#words + 1] = b.text end return table.concat(words, ",") .. " " .. top().text end
    assert(offers("Reader: timeout"):find("^Read later,Try again ") and not top().text:find("yourself")) top().other_buttons[1][1].callback() assert(kept[1] == "https://a.example/x" and kept[2] == nil and top().text == "Link saved in To Be Read")
    assert(offers("Reader: HTTP 403\nJina: HTTP 403"):find("^Keep link,Try again .*does not allow.*try again yourself")) top().other_buttons[1][1].callback() assert(kept[2]:find("403"))
    assert(offers("Reader: HTTP 404"):find("^Try again .*no longer there") and not top().text:find("keep"))
    there = "/f" assert(offers("Reader: HTTP 403"):find("^Try again .*It stays in To Be Read. You will have to")) assert(offers("Reader: timeout"):find("It stays in To Be Read.$")) assert(offers("Reader: HTTP 404"):find("^Remove,Try again "))
    -- reasons in plain words: text, again, useless
    for why, is in pairs{ ["Reader: HTTP/1.1 404 Not Found\nJina: HTTP 404"] = "no longer there.*false true", ["Reader: HTTP 403\nJina: HTTP 403"] = "does not allow.*false false true", ["Reader: timeout\nJina: host not found"] = "did not answer.*true false",
        ["Reader: HTTP 503"] = "problem.*true false", ["Reader: no article found\nJina: Jina answered HTTP/1.1 429"] = "no text.*true false", ["Reader: not a web page"] = "not a web page.*false true", ["Jina: Jina answered HTTP/1.1 422"] = "online reader.*false false false" } do
        local text, again, useless, refused = Loading.explain(why) local all = text .. " " .. tostring(again) .. " " .. tostring(useless) .. " " .. tostring(refused) assert(all:find(is), why .. " -> " .. all)
    end
    -- KOReader's store of cards is locked by the process that makes them: no error, and the card comes later
    local store, locked, made = { subprocesses_pids = {} }, true, {}
    local function open() if store.db_conn then return assert(store.ready, "a half opened store was used") end store.db_conn = true if locked then error("database is locked") end store.ready = true end
    function store:closeDbConnection() store.db_conn, store.ready = nil, nil end function store:deleteBookInfo(f) open() made[f] = nil end
    function store:getBookInfo(f) open() return made[f] and { has_cover = "Y", in_progress = 0 } end function store:extractInBackground(files) open() made[files[1].filepath] = true return true end
    package.loaded.bookinfomanager, queue = store, {} net.up, net["https://w.example/lock"] = false, nil
    v = read_page("https://w.example/lock", "# Locked\n\ntext") local file = DIR .. "/Locked (w.example).webarticle" assert(disk[file] and not made[file])
    assert(M.later("https://w.example/lock2")) run() locked = false for _ = 1, 8 do run() end assert(made[file] and made[DIR .. "/w.example_lock2 (w.example).webarticle"], "no card after the lock")
    locked = true store:closeDbConnection() M.remove(file) M.remove(DIR .. "/w.example_lock2 (w.example).webarticle") assert(not disk[file], "not removed while locked") for _ = 1, 60 do run() end assert(#queue <= 1, "tries for ever") package.loaded.bookinfomanager = nil
    for i = #history, 1, -1 do history[i] = nil end queue = {}
    -- KOReader is stopped, at any moment, and starts again: nothing is lost
    for p in pairs(disk) do if p:find("%.webarticle") then disk[p] = nil end end for k in pairs(places) do places[k] = nil end
    for p in pairs(net) do if p:find("^https") then net[p] = nil end end net.up, hold, held, settings.readingmode_articles, shown = false, false, nil, 10, {}
    require("readcollection").coll = {} coll = require("readcollection").coll stored, written["/settings/readingmode_articles.lua"] = nil, nil
    local function restart()
        queue, held = {}, nil coll = {} require("readcollection").coll = coll -- the list drops files that are not there
        if stored then coll["To Be Read"] = {} for _, item in ipairs(stored["To Be Read"]) do if disk[item.file] then coll["To Be Read"][item.file] = { file = item.file, order = item.order } end end end
        M = dofile(dir .. "/readingmode.koplugin/articles.lua") M.start(host)
    end
    local function name(s) return DIR .. "/" .. s .. ".webarticle" end
    local function index() return written["/settings/readingmode_articles.lua"] end
    local function parts() local t = {} for p in pairs(disk) do if p:find("%.part$") then t[#t + 1] = p end end return t end
    local function listed(f) for _, i in ipairs(stored["To Be Read"]) do if i.file == f then return true end end return false end
    local function count(what) local n = 0 for p in pairs(disk) do if p:find("%.webarticle$") and p:find(what) then n = n + 1 end end return n end
    restart()
    -- the list is lost, or one of its files: put back in the same order, whatever the limit
    net.up = true for i = 1, 12 do net["https://r.example/" .. i] = { "# R" .. i .. "\n\ntext" } assert(M.later("https://r.example/" .. i)) for _ = 1, 4 do run() end end
    net.up = false assert(M.later("https://r.example/link")) local all = row() assert(all:find("^r.example_link,R12,R11,") and count("") == 13, all)
    assert(index()["https://r.example/3"].unread and index()["https://r.example/link"].unread, "not in the index")
    stored = nil restart() assert(row() == all and count("") == 13 and listed(name("R3 (r.example)")), "the list lost: " .. row())
    for i, item in ipairs(stored["To Be Read"]) do if item.file == name("R3 (r.example)") then table.remove(stored["To Be Read"], i) break end end
    restart() assert(row():find("^R3,") and count("") == 13, "one file lost: " .. row())
    for i = 1, 14 do read_page("https://s.example/" .. i, "# S" .. i .. "\n\ntext") end assert(count("/R%d") == 12 and count("/S%d") == 10 and count("link") == 1, "unread ones removed")
    -- A partially reloaded list, or a completely lost list, can't discard unread copies.
    coll["To Be Read"] = { [name("R12 (r.example)")] = coll["To Be Read"][name("R12 (r.example)")] }
    for _ = 1, 4 do run() end read_page("https://s.example/15", "# S15\n\ntext")
    assert(count("/R%d") == 12 and count("/S%d") == 10 and count("link") == 1, "removed from a partial list")
    coll["To Be Read"] = nil read_page("https://s.example/16", "# S16\n\ntext") assert(count("/R%d") == 12 and count("/S%d") == 10 and count("link") == 1, "removed without a list")
    restart() assert(select(2, row():gsub(",", "")) == 12, "not repaired: " .. row())
    -- taken off by the reader: stays off
    coll["To Be Read"][name("R5 (r.example)")] = nil require("readcollection"):write{ ["To Be Read"] = true }
    M.queue("sleep") assert(index()["https://r.example/5"].unlisted and index()["https://r.example/5"].unread)
    restart() read_page("https://s.example/17", "# S17\n\ntext")
    assert(not row():find("R5") and disk[name("R5 (r.example)")], "unlisted article came back or was evicted")
    -- opened or finished: also not unread in the index
    read_page("https://r.example/6", "# R6\n\ntext") assert(M.finish(name("R7 (r.example)")) and M.remove(name("R8 (r.example)")) == true) stored = nil restart()
    assert(not row():find("R[5678]") and row():find("R9") and not index()["https://r.example/6"].unread and not index()["https://r.example/7"].unread and not index()["https://r.example/8"], row())
    -- the list could not be written: a link is safe in the index, for a file there is only the list
    list_full = true assert(M.later("https://r.example/short") and not listed(name("r.example_short (r.example)"))) disk["/book.epub"] = "x" assert(M.later("/book.epub") == false and not row():find("book")) list_full = false
    restart() assert(row():find("^r.example_short,") and listed(name("r.example_short (r.example)")), "a short write lost a link: " .. row())
    -- the other way round: the list can be written and the index not
    full = true assert(M.later("https://r.example/6") == false and M.later("https://r.example/none") == false) full = false assert(not row():find("R6") and not row():find("none") and count("none") == 0, row())
    assert(index()["https://r.example/short"].unread and not index()["https://r.example/6"].unread, "short write damaged the index")
    -- stopped while an article gets its name: before and after the file had it, the list still has the old one
    for _, moved in ipairs{ false, true } do
        local url, old, new = "https://n.example/" .. tostring(moved), name("n.example_" .. tostring(moved) .. " (n.example)"), name("N" .. tostring(moved) .. " (n.example)")
        assert(M.later(url)) local rename = os.rename
        os.rename = function(a, b) if a ~= old then return rename(a, b) end if moved then rename(a, b) end error("power off") end
        read_page(url, "# N" .. tostring(moved) .. "\n\ntext") os.rename = rename
        assert(index()[url].was and listed(old)) restart()
        assert(disk[new] and not disk[old] and listed(new) and not listed(old) and row():find("N" .. tostring(moved)) and not index()[url].was and index()[url].unread, "a rename was lost: " .. row())
        assert(M.place(url) == nil and M.next_unread().file == new)
    end
    -- stopped after the text was put in place, before anything else
    M.later("https://n.example/late") assert(Article.write(name("n.example_late (n.example)"), { url = "https://n.example/late", title = "Late", site = "n.example", saved = 1 }, "text")) restart()
    assert(row():find("^Late,") and disk[name("Late (n.example)")] and listed(name("Late (n.example)")), row())

    -- two articles with one title: the second gets the name of the first after that was removed, and Back shows the first
    local page = { markdown = "# Same\n\nfirst", readingmode_article = name("Same (t.example)"), readingmode_meta = { url = "https://t.example/1", title = "Same", site = "t.example", saved = 1 } }
    read_page("https://t.example/1", page.markdown) assert(disk[page.readingmode_article]) M.remove(page.readingmode_article)
    read_page("https://t.example/2", "# Same\n\nsecond", 7) assert(M.place("https://t.example/2").page == 7 and Article.read(page.readingmode_article).text == "# Same\n\nsecond")
    assert(not M.remove(page.readingmode_article, false, "https://t.example/1") and not M.finish(page.readingmode_article, "https://t.example/1"))
    assert(not M.save_place({ readingmode_article = page.readingmode_article, readingmode_url = "https://t.example/1" }, 1, 1))
    v = { readingmode_url = "https://t.example/1", markdown = page.markdown, scroll_widget = { html_body = "" }, at = 2 } M.opened(v, page) assert(not v.readingmode_article, "bound to the file of another page") for _ = 1, 3 do run() end
    assert(v.readingmode_article == name("Same (t.example) 2") and Article.read(page.readingmode_article).text == "# Same\n\nsecond" and M.place("https://t.example/2").page == 7 and M.place("https://t.example/1").page == 2, "wrote in the file of another page")
    -- two addresses for one file, from an older version: the file stays, for the address in it
    index()["https://t.example/1"].name = index()["https://t.example/2"].name restart() for _ = 1, 3 do read_page("https://t.example/3", "# Third\n\ntext") end
    assert(Article.read(page.readingmode_article).text == "# Same\n\nsecond" and index()["https://t.example/2"].name == "Same (t.example).webarticle" and index()["https://t.example/1"].name == "Same (t.example) 2.webarticle", "removed for its double")
    index()["https://t.example/4"] = { name = "Same (t.example).webarticle", time = 1 } restart()
    assert(M.later("https://t.example/4") and waits("t.example_4 (t.example)") == "waiting" and row():find("^t.example_4,") and not row():find("Same") and Article.read(page.readingmode_article).text == "# Same\n\nsecond", "the file of another page to be read later")
    M.remove(page.readingmode_article) assert(disk[name("Same (t.example) 2")])

    -- a process for each download: it lives on after KOReader was killed
    for u, e in pairs(index()) do if e.pending then M.remove(DIR .. "/" .. e.name) end end
    net.up, hold, net.asked = true, true, {} net["https://p.example/1"] = { "# P1\n\n" .. ("long "):rep(50) } M.later("https://p.example/1") for _ = 1, 3 do run() end
    local survivor = assert(held, "no download") disk[DIR .. "/later-9-9-9.part"], disk[DIR .. "/later-9-9-9.part.part"], disk["/later/9-9-9/1a.img"] = "half", "half", "x" restart()
    assert(#parts() == 0 and not disk["/later/9-9-9/1a.img"] and waits("p.example_1 (p.example)") == "waiting", "leftovers") for _ = 1, 3 do run() end assert(held and held ~= survivor, "not wanted any more")
    survivor() local theirs = parts() assert(#theirs == 1 and waits("p.example_1 (p.example)") == "waiting", "wrote over a file that is not its own")
    held() assert(#parts() == 2) read_page("https://t.example/3", "# Third\n\ntext") local mine = parts() assert(#mine == 1 and mine[1] ~= theirs[1], "tidied the file of a running download")
    disk[mine[1]] = disk[mine[1]]:sub(1, -200) held = nil run() assert(waits("p.example_1 (p.example)") == "waiting" and #parts() == 0, "took a cut file")
    -- complete, but not put in place yet when the device goes to sleep: not downloaded again
    M.queue("wake") for _ = 1, 3 do run() end held() M.queue("sleep") assert(Article.read(name("p.example_1 (p.example)")).whole and #parts() == 0, "thrown away")
    net.asked, hold = {}, false M.queue("wake") for _ = 1, 3 do run() end assert(#net.asked == 0 and disk[name("P1 (p.example)")] and row():find("^P1,"), "downloaded twice")
    -- the link was removed while it came, or its file is gone: nothing appears, nothing fails
    hold = true net["https://p.example/2"] = { "# P2\n\ntext" } M.later("https://p.example/2") for _ = 1, 3 do run() end held() M.remove(name("p.example_2 (p.example)")) held = nil for _ = 1, 3 do run() end assert(count("[pP]2") + count("example_2") == 0 and #parts() == 0)
    M.later("https://p.example/2") for _ = 1, 3 do run() end held() held = nil
    coll["To Be Read"][name("p.example_2 (p.example)")] = nil require("readcollection"):write{ ["To Be Read"] = true }
    for _ = 1, 3 do run() end assert(waits("p.example_2 (p.example)") == "waiting" and not disk[name("P2 (p.example)")] and #parts() == 0, "published a link removed from the collection")
    M.later("https://p.example/2") for _ = 1, 3 do run() end held() disk[name("p.example_2 (p.example)")] = nil held = nil for _ = 1, 3 do run() end assert(#parts() == 0) M.remove(name("p.example_2 (p.example)"))
    local read = Article.read assert(read("/gone") == nil and M.open("/gone.webarticle") == false)
    -- a page is loaded meanwhile: the download makes room, and goes on afterwards
    net["https://p.example/3"] = { "# P3\n\ntext" } M.later("https://p.example/3") for _ = 1, 3 do run() end assert(held) net.busy = true M.queue("pause") assert(not held and #parts() == 0) run() run() assert(not held, "two at once")
    net.busy = false for _ = 1, 2 do run() end assert(held, "not started again") hold = false held() held = nil run() assert(row():find("^P3,"), row())
    -- a reason nobody knows: five times
    host.explain = function(why) return why, "perhaps" end net["https://p.example/odd"], net.asked = "!odd", {} M.later("https://p.example/odd")
    for _ = 1, 12 do clock = clock + 1e5 for _ = 1, 4 do run() end end assert(times("odd") == 5 and #queue == 0 and waits("p.example_odd (p.example)") == "failed", "tries for ever: " .. times("odd")) host.explain = Loading.explain M.remove(name("p.example_odd (p.example)"))

    -- a fresh copy with another text cannot be written: the old one stays, and the page says so
    v = read_page("https://q.example/1", "# Q\n\nold", 5) file = v.readingmode_article full = true
    v = read_page("https://q.example/1", "# Q\n\nnew") assert(not v.readingmode_article and v.readingmode_save_failed and Article.read(file).text == "# Q\n\nold" and M.place("https://q.example/1").page == 5, "old copy lost")
    assert(not M.save_retry(v)) full = false assert(M.save_retry(v) and v.readingmode_article == file and Article.read(file).text == "# Q\n\nnew" and not v.readingmode_save_failed)
    -- its pictures come after the text
    disk["/show/1a.img"] = "first" v = { readingmode_url = "https://q.example/1", markdown = "# Q\n\nnewer", scroll_widget = { html_body = '<img src="1a.img">' } } hold = true M.opened(v, {}) run()
    assert(held and Article.read(file).text == "# Q\n\nnewer" and #Article.read(file).pictures == 0) held() held, hold = nil, false run() assert(#Article.read(file).pictures == 1 and not v.readingmode_meta.missing)
    -- A picture writer left behind by a restart cannot replace a newer revision.
    hold = true v = { readingmode_url = "https://q.example/1", markdown = "# Q\n\nolder", scroll_widget = { html_body = '<img src="1a.img">' } }
    M.opened(v, {}) run() local orphan = assert(held) hold = false restart()
    read_page("https://q.example/1", "# Q\n\nlatest") orphan()
    assert(Article.read(file).text == "# Q\n\nlatest", "orphan replaced newer text")
    -- cannot be deleted: everything about it stays
    stuck, shown = file, {} assert(M.remove(file) == false and disk[file] and places[file] and index()["https://q.example/1"] and require("readhistory"):getIndexByFile(file) and #shown == 0, "forgot a file that is there")
    assert(M.remove(file, true) == false and top().text:find("Couldn't remove")) stuck = nil assert(M.remove(file) == true and not disk[file] and not places[file] and not index()["https://q.example/1"])
    -- a short link leads to an article that was finished: that one is unread again, from the beginning; by the queue and by opening it
    file = read_page("https://q.example/end", "# End\n\ntext", 9).readingmode_article
    for i, way in ipairs{ "queue", "open" } do
        assert(M.finish(file) and places[file].percent_finished == 1) local short = "https://sh.example/" .. i net[short], net.up = { "# End\n\ntext", "https://q.example/end" }, way == "queue"
        assert(M.later(short)) for _ = 1, 4 do run() end
        if way == "open" then -- the text is there, but KOReader slept before it was filed
            local link = name("sh.example_2 (sh.example)") assert(Article.write(link, { url = "https://q.example/end", title = "End", site = "q.example", saved = 1 }, "# End\n\ntext"))
            local got ui.webbrowser = { showMarkdownPage = function(self, p) got = p self.markdown_viewer = {} end } assert(M.open(link)) ui.webbrowser = nil
            assert(got.readingmode_article == file and got.readingmode_meta.url == "https://q.example/end", "opened a file that is gone")
        end
        assert(places[file].percent_finished == 0 and places[file].summary.status == "reading" and not places[file].readingmode_place and index()["https://q.example/end"].unread and row():find("^End,") and count("sh.example") == 0 and count("/End") == 1, way .. ": " .. row())
    end
    -- A redirect whose link cannot be removed must not block the next download.
    stuck, net.up = name("sh.example_3 (sh.example)"), true
    net["https://sh.example/3"] = { "# End\n\ntext", "https://q.example/end" }
    net["https://q.example/next"] = { "# Next\n\ntext" }
    M.later("https://sh.example/3") M.later("https://q.example/next") for _ = 1, 8 do run() end
    assert(disk[stuck] and disk[name("Next (q.example)")], "could not remove a duplicate, queue stopped")
    stuck = nil clock = clock + 1e5 for _ = 1, 5 do run() end assert(count("sh.example") == 0, "duplicate not retried")
    net.up = false
    -- names and addresses
    assert(M.later("HTTPS://[2001:db8::1]:8080/" .. ("x"):rep(400)) and row():find("^2001_db8") or row():find("^%[2001_db8"), row()) for p in pairs(disk) do assert(not basename(p):find('[:*?"<>|]') and #basename(p) + 5 <= 255, p) end
    v = read_page("https://" .. ("long."):rep(40) .. "example/1", "# " .. ("\195\169"):rep(80) .. "\n\ntext") assert(v.readingmode_article and #basename(v.readingmode_article) + 5 <= 255)
    for i = #history, 1, -1 do history[i] = nil end queue = {}
    -- the last book is a book
    table.insert(history, { file = "/b.epub", select_enabled = true }) settings.lastfile = history[1].file
    require("readhistory"):ensureLastFile() assert(settings.lastfile == "/b.epub", "last book")
    -- something fails in what KOReader calls later: it goes on, and so do the other articles
    net.up, net.asked, net["https://z.example/1"], net["https://z.example/2"] = true, {}, { "# Z1\n\ntext" }, { "# Z2\n\ntext" }
    local fork, tries = require("ffi/util").runInSubProcess, 0
    require("ffi/util").runInSubProcess = function(f) tries = tries + 1 if tries == 1 then error("no memory") end return fork(f) end
    M.later("https://z.example/1") for _ = 1, 9 do run() end assert(tries > 1 and row():find("^Z1,"), "stopped after an error: " .. row()) require("ffi/util").runInSubProcess = fork
    net["https://z.example/2"] = nil host.explain = function() error("odd") end M.later("https://z.example/2") for _ = 1, 6 do run() end assert(times("z.example/2") == 1 and waits("z.example_2 (z.example)") == "waiting", "given up, or no pause after an error")
    host.explain, net["https://z.example/2"] = Loading.explain, { "# Z2\n\ntext" } clock = clock + 1e5 for _ = 1, 9 do run() end assert(row():find("^Z2,"), "lost after an error: " .. row())
    local process = require("ffi/util")
    local done = process.isSubProcessDone
    process.isSubProcessDone = function() process.isSubProcessDone = done error("poll failed") end
    net["https://z.example/3"] = { "# Z3\n\ntext" }
    M.later("https://z.example/3") for _ = 1, 6 do run() end assert(row():find("^Z3,"), "queue stopped during poll")
    net["https://z.example/4"] = "!Reader: HTTP 503"
    M.later("https://z.example/4") for _ = 1, 4 do run() end assert(times("z.example/4") == 1)
    M.remove(name("z.example_4 (z.example)")) net["https://z.example/4"] = { "# Z4\n\ntext" }
    M.later("https://z.example/4") for _ = 1, 4 do run() end assert(row():find("^Z4,"), "new share inherited the retry delay")
    -- When the queue has room only for text the notice travels with the saved copy.
    local usage = require("util").diskUsage
    require("util").diskUsage = function() return { available = 1 } end
    net["https://z.example/5"] = { "# Z5\n\ntext" }
    M.later("https://z.example/5") for _ = 1, 4 do run() end
    require("util").diskUsage = usage
    local z5 = name("Z5 (z.example)")
    assert(Article.read(z5).whole and Article.read(z5).missing == "pictures")
    local got
    ui.webbrowser = { showMarkdownPage = function(self, p) got = p self.markdown_viewer = {} end }
    assert(M.open(z5) and got.readingmode_meta.missing == "pictures") ui.webbrowser = nil
    v = { readingmode_url = "https://z.example/5", markdown = got.markdown, scroll_widget = { html_body = '<img src="1a.img">' } }
    M.opened(v, got) for _ = 1, 4 do run() end
    assert(not v.readingmode_meta.missing and not Article.read(z5).missing and #Article.read(z5).pictures == 1, "stale notice")
    -- the menu of a page with a very long title
    v = read_page("https://z.example/long", "# " .. ("long "):rep(200) .. "\n\ntext") M.page_menu(v) assert(#top().title < 250 and top().title:find("…\nSaved copy", 1, true), top().title)
    -- To Be Read on SimpleUI's Home: the rows get smaller once, and not when the reader chose a size. With the row of tabs, which is taller, more so
    local function home(rows, had, done)
        for _, k in ipairs{ "simpleui_layout", "readingmode_tbr_placed", "readingmode_tbr_fits" } do settings[k] = nil end
        local ui_settings = had or {} ui_settings.simpleui_layout = { pages = { { modules = rows } } }
        package.loaded["infra/sui_store"] = { get = function(_, k) return ui_settings[k] end, readSetting = function(_, k) return ui_settings[k] end, saveSetting = function(_, k, x) ui_settings[k] = x end }
        package.loaded["infra/sui_config"] = { setModuleScale = function(size, id, prefix) ui_settings[prefix .. id .. "_scale"] = size end }
        package.loaded["infra/sui_layout"] = { load = function() return ui_settings.simpleui_layout end, save = function(l) ui_settings.simpleui_layout = l end, entryId = function(e) return type(e) == "table" and e.id or e end,
            findPage = function(l, id) for _, page in ipairs(l.pages) do for _, e in ipairs(page.modules) do if (type(e) == "table" and e.id or e) == id then return page end end end end }
        local List, changed = load_file(dir .. "/readingmode.koplugin/toberead.lua"), nil
        if done then settings.readingmode_tbr_placed = true changed = List.fit_row() else assert(not List.fit_row()) List.show_row() end
        assert(not List.fit_row() and settings.readingmode_tbr_fits, "not once") local names, sizes = {}, {}
        for i, e in ipairs(rows) do names[i] = type(e) == "table" and e.id or e sizes[i] = tostring(ui_settings["simpleui_hs_" .. names[i] .. "_scale"]) end
        return table.concat(names, ",") .. " " .. table.concat(sizes, ","), changed
    end
    local function is(got, want) assert(got == want, tostring(got) .. " instead of " .. want) end
    local old = { simpleui_hs_currently_scale = 85, simpleui_hs_recent_scale = 85, simpleui_hs_tbr_scale = 85 }
    is(home{ "currently", "recent" }, "currently,tbr,recent 85,85,85") is(home{ "currently", { id = "tab_grid_glance" } }, "currently,tbr,tab_grid_glance 75,75,75")
    is(home({ "currently", "recent" }, { simpleui_hs_recent_scale = 110 }), "currently,tbr,recent nil,nil,110") is(home({ "currently", "tab_grid" }, { simpleui_hs_tab_grid_scale = 90 }), "currently,tbr,tab_grid nil,nil,90")
    is(home({ "currently", "tab_grid" }, { simpleui_hs_module_scale = 95 }), "currently,tbr,tab_grid nil,nil,nil") is(home{ "tab_grid", "tbr", "currently" }, "tab_grid,tbr,currently nil,nil,nil")
    is(home({ "currently", "tbr", "tab_grid_glance" }, copy(old), true), "currently,tbr,tab_grid_glance 75,75,75") is(home({ "currently", "tbr", "recent" }, copy(old), true), "currently,tbr,recent 85,85,85")
    local own = copy(old) own.simpleui_hs_tbr_scale = 100 is(home({ "currently", "tbr", "tab_grid_glance" }, own, true), "currently,tbr,tab_grid_glance 85,100,nil")
    for _, m in ipairs{ "infra/sui_store", "infra/sui_config", "infra/sui_layout" } do package.loaded[m] = nil end
end
print("articles: all checks passed")
