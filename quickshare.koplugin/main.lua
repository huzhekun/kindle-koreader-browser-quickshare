--[[
Quick Share for Kindle: lets an Android phone send links and documents over
Bluetooth.

* Tools > Quick Share makes the Kindle available while an overlay is shown,
  for 10 minutes or until stopped.
* Settings > Quick Share can keep it available whenever KOReader runs, and
  decides whether to ask before opening links and receiving files.
* A link or text can be opened, kept in To Be Read (by the Reading mode plugin),
  or declined.

The work is done by bt-run.sh and kindle-quickshare next to this file. They
append one line per item to INBOX/inbox.tsv, and ask about files through
OUT/ask-ID and OUT/answer-ID. OUT/receiving-ID exists while files are on their
way, OUT/phone while a phone is connected, and OUT/restore while something needs
cleaning up. A timer here compares what should be running with what is, and
starts or stops the script.

With the SimpleUI plugin, a button in its bottom bar shows the state and turns
it on and off, and the overlay is only shown when asked for (simpleui_link.lua).
]]
local ButtonDialog = require("ui/widget/buttondialog")
local ConfirmBox = require("ui/widget/confirmbox")
local Device = require("device")
local Dispatcher = require("dispatcher")
local InputDialog = require("ui/widget/inputdialog")
local InfoMessage = require("ui/widget/infomessage")
local Notification = require("ui/widget/notification")
local UIManager = require("ui/uimanager")
local WidgetContainer = require("ui/widget/container/widgetcontainer")
local lfs = require("libs/libkoreader-lfs")
local md5 = require("ffi/sha2").md5
local _ = require("gettext")

if not Device:isKindle() then
    return { disabled = true }
end

local HERE = debug.getinfo(1, "S").source:match("^@(.*)/") or "plugins/quickshare.koplugin"
local OUT = "/var/tmp/quickshare"
local INBOX = "/mnt/us/received"
local LIST = INBOX .. "/inbox.tsv"
local POLL, POLL_PHONE = 2, 0.3 -- seconds, normally and while a phone is connected
local SHOWN = 12 -- items in the list
local WAITING = 20 -- links to ask about; more are only listed
local TAP_PAUSE = 0.8 -- seconds a new question ignores taps
local TRIES, PAUSE = 3, 300 -- failed starts in a row before waiting, and how long

-- Shared by the file browser's and the reader's copy of the plugin.
local state = {
    plugin = nil,      -- the copy that is on screen
    timer = false,
    session = false,   -- the overlay was opened and not stopped
    ends = nil,        -- when the session ends, nil: when stopped
    suspended = false,
    awake = false,     -- we want the Kindle to stay awake
    last_reset = nil,  -- when we last restarted the Kindle's idle timer
    launched = nil,    -- when we last started the script
    stopping = false,
    ready = false,
    failures = 0,
    retry = 0,
    offset = nil,      -- how much of the list we have handled
    overlay = nil, overlay_text = nil,
    links = {}, prompt = nil, -- links and texts to open, and the question on screen
    asked = nil,       -- the item that question is about
    window = nil,      -- what shows that question: SimpleUI has its own window for it
    behind = nil,      -- what a link was opened over
    panel = false,     -- the overlay was asked for although there is a button
    problem = nil,     -- why it could not start
    greet = false,     -- say how to send once ready
    drawn = nil,       -- what the button showed last
    files = {},        -- to open once everything has arrived
    receiving = false, -- files are on their way
    noted = "",        -- the unanswered questions in the settings
    questions = {},    -- file questions on screen, by id
}

local link -- to SimpleUI; nil: not tried yet, false: not there

local QuickShare = WidgetContainer:extend{
    name = "quickshare",
    is_doc_only = false,
}

-- Settings ------------------------------------------------------------------

local function always() return G_reader_settings:isTrue("quickshare_always") end
local function ask() return G_reader_settings:nilOrTrue("quickshare_ask") end
local function minutes() return G_reader_settings:readSetting("quickshare_minutes") or 10 end

--- What phones show. Plain characters only: it is part of a shell command.
local function plain_name(text)
    local name = (text or ""):gsub("[^%w %-_]", ""):sub(1, 24):match("^%s*(.-)%s*$")
    return name ~= "" and name or "Kindle"
end
local function name() return plain_name(G_reader_settings:readSetting("quickshare_name")) end

-- Helpers -------------------------------------------------------------------

local function read(path)
    local f = io.open(path, "r")
    if not f then return "" end
    local s = f:read("*a") or ""
    f:close()
    return s
end

--- Reads complete lines from `offset` on; returns the items and the new offset.
--- An item knows its line, so that it can be taken out of the list.
local function items_since(offset)
    local f = io.open(LIST, "r")
    if not f then return {}, 0 end
    local size = f:seek("end")
    if size and size < offset then offset = size end -- the list was shortened
    f:seek("set", offset)
    local text = f:read("*a") or ""
    f:close()
    local items, used = {}, 0
    while true do
        local stop = text:find("\n", used + 1, true)
        if not stop then break end
        local line = text:sub(used + 1, stop - 1)
        used = stop
        local kind, what, rest = line:match("^(%a+)\t([^\t]*)\t(.*)$")
        if (kind == "link" and what:match("^[Hh][Tt][Tt][Pp][Ss]?://"))
            or ((kind == "file" or kind == "text") and what ~= "" and not what:find("/", 1, true)) then
            table.insert(items, { kind = kind, what = what, sender = rest:match("\t([^\t]+)$") or _("a phone"),
                line = line, at = offset + stop - 1 - #line })
        end
    end
    return items, offset + used
end

--- Deletes a declined text, and takes the item out of the list. Its line becomes spaces,
--- because the receiver may be adding to the file. False when it is still in the list.
local function forget(item)
    local function delete_text()
        local path = INBOX .. "/" .. item.what
        if item.kind == "text" then os.remove(path) end
        return item.kind ~= "text" or not lfs.attributes(path)
    end
    if not lfs.attributes(LIST) then return delete_text() end
    local f = io.open(LIST, "r+")
    if not f then return false end
    local blank = (" "):rep(#item.line)
    local line = f:seek("set", item.at) and f:read(#item.line)
    local done = (line == item.line or line == blank) and delete_text()
    if done and line ~= blank then
        done = f:seek("set", item.at) and f:write(blank) and f:flush()
    end
    -- Close it in any case. A full disk may show only here.
    return f:close() and done and true or false
end

--- Notes the questions nobody has answered, to ask them again after a restart of KOReader.
--- Only once: not those that have been asked again already. The settings get a checksum
--- of each: what is declined later must not be left there, or in their backup.
local function remember()
    local open, places = {}, {}
    local function add(item)
        if item.approved or item.asked_again or #open == WAITING then return end
        item.sum = item.sum or md5(item.line)
        table.insert(open, { at = item.at, sum = item.sum })
        table.insert(places, item.at)
    end
    if ask() then
        if state.asked then add(state.asked) end
        for __, item in ipairs(state.links) do add(item) end
    end
    places = table.concat(places, " ")
    if places == state.noted then return end
    state.noted = places
    G_reader_settings:saveSetting("quickshare_unanswered", #open > 0 and open or nil)
    G_reader_settings:flush()
end

local function say(text, timeout)
    UIManager:show(InfoMessage:new{ text = text, timeout = timeout })
end

--- At most `most` characters of a text, never half of one. "…" stands for the rest: the end,
--- or with `from_end` the beginning.
local function shorten(text, most, from_end)
    local chars = {}
    for char in text:gsub("%c", " "):gmatch("[%z\1-\127\194-\244][\128-\191]?[\128-\191]?[\128-\191]?") do
        chars[#chars + 1] = char
    end
    if #chars <= most then return table.concat(chars) end
    if from_end then return "…" .. table.concat(chars, "", #chars - most + 2) end
    return table.concat(chars, "", 1, most - 1) .. "…"
end

--- A file's name, or where a link leads. Not all of a long address: that would push the answers
--- off the screen.
local function label(item)
    if item.kind ~= "link" then return shorten(item.what, 120) end
    local site, rest = item.what:match("^%a+://([^/?#]*)(.*)$")
    -- "https://bank.example@other.example" leads to other.example. And of a long name,
    -- the end says whose site it is.
    site = site:gsub("^.*@", ""):gsub("^www%.", "")
    return shorten(shorten(site, 60, true) .. rest, 120)
end

-- State for the button ------------------------------------------------------

local function status()
    if state.receiving then return "receiving" end
    if state.problem then return "problem" end
    if not (state.session or always()) then return "off" end
    return state.ready and "on" or "starting"
end

--- `short` when the bar has six buttons.
local function button_label(short)
    local now = status()
    if now == "off" then return short and _("Share") or _("Quick Share") end
    if now == "starting" then return _("Starting…") end
    if now == "receiving" then return _("Receiving…") end
    if now == "problem" then return _("Problem") end
    if always() or not state.ends then return _("Sharing on") end
    return string.format(short and _("Till %s") or _("On till %s"), os.date("%H:%M", state.ends))
end

local function has_button() return link and link.shown() or false end

--- Redraws the button when it would look different.
local function update_button()
    if not link or state.suspended then return end
    local look = status() .. button_label()
    if look == state.drawn then return end
    state.drawn = look
    link.changed()
end

-- Running the receiver ------------------------------------------------------

local function wanted()
    return (state.session or always()) and not state.suspended
end

--- The script's process. The number may be old and belong to something else by now.
local function pid()
    local p = read(OUT .. "/pid"):match("^(%d+)")
    if not p then return end
    local cmd = read("/proc/" .. p .. "/cmdline")
    local script = cmd:match("^[^%z]+%z([^%z]+)")
    if script and (script == "bt-run.sh" or script:match("/bt%-run%.sh$")) then return p end
end

--- Cleans up after a script that was killed.
local function recover()
    state.launched, state.stopping = os.time(), false
    os.execute(string.format("setsid sh '%s/bt-run.sh' recover >/dev/null 2>&1 </dev/null &", HERE))
end

local function launch()
    state.launched, state.ready, state.stopping = os.time(), false, false
    -- $PPID is KOReader: the script stops by itself if KOReader is gone.
    os.execute(string.format("mkdir -p %s; : > %s/client.log; : > %s/start.log; setsid sh '%s/bt-run.sh' 0 '%s' %s $PPID ask >/dev/null 2>&1 </dev/null &",
        OUT, OUT, OUT, HERE, name(), INBOX))
end

--- Tinta has its own idle timer, and a sleep page that stays up during scheduled wake-ups.
local function tinta()
    local host = package.loaded["ui/host"]
    if type(host) ~= "table" or type(host.isOpen) ~= "function" then return end
    local fine, open = pcall(host.isOpen, host)
    return fine and open and host or nil
end

--- Reset the idle timer instead of disabling the screensaver: that would disable the
--- power button too. The screensaver may already be up when the request reaches powerd.
local function reset_timeout()
    local power = Device.getPowerDevice and Device:getPowerDevice()
    if power and power.resetT1Timeout then power:resetT1Timeout() end
end

--- Keeps the Kindle awake during a session or while files arrive.
local function update_awake()
    local other = tinta()
    local on = (state.session or state.receiving) and not state.suspended and not (other and other.sleeping) or false
    if on ~= state.awake then
        state.awake, state.last_reset = on, nil
        if on then UIManager:preventStandby() else UIManager:allowStandby() end
    end
    if not on then return end
    local now = os.time()
    if not state.last_reset or now < state.last_reset or now - state.last_reset >= 60 then
        state.last_reset = now
        pcall(reset_timeout)
    end
    if other and other.last_touch then other.last_touch = now end
end

local function end_session()
    state.session, state.ends, state.panel, state.greet = false, nil, false, false
    update_awake()
    if state.overlay then
        UIManager:close(state.overlay)
        state.overlay, state.overlay_text = nil, nil
    end
end

local function supervise()
    local running = pid()
    if not wanted() then
        state.ready = false
        if running and not state.stopping then
            state.stopping = true
            os.execute("kill " .. running)
        elseif not running and state.launched and not state.stopping and os.time() - state.launched < 5 then
            return true -- just started, and about to write its pid
        elseif not running and lfs.attributes(OUT .. "/restore") then
            recover()
            return true
        elseif not running then
            state.launched, state.failures, state.retry = nil, 0, 0
        end
        return running
    end
    if running then
        if not state.ready and not state.stopping and read(OUT .. "/client.log"):find("ANNOUNCING", 1, true) then
            state.ready, state.failures, state.problem = true, 0, nil
        end
        return true
    end
    -- Not running. It needs a moment to write its pid.
    local now = os.time()
    if state.launched and not state.stopping then
        if now - state.launched < 5 then return true end
        state.failures = state.failures + 1
        state.launched, state.ready = nil, false
        if state.failures >= TRIES then
            local why = read(OUT .. "/start.log"):match("STOP: ([^\n]*)") or _("it stopped unexpectedly")
            say(_("Quick Share does not work right now: ") .. why, 8)
            state.failures, state.retry = 0, now + PAUSE
            end_session()
            state.problem = why
            return true
        end
    end
    if now >= state.retry then launch() end
    return true
end

-- What arrived --------------------------------------------------------------

--- Shows a question. Taps meant for what was there before must not answer it:
--- SimpleUI's version of ConfirmBox ignores flush_events_on_show.
--- Returns the window it is in: SimpleUI shows one of its own instead of `box`.
local function show_question(box)
    UIManager:show(box)
    -- The pause counts from when the question can be seen.
    UIManager:forceRePaint()
    Device.input:inhibitInputUntil(TAP_PAUSE)
    for i = #UIManager._window_stack, 1, -1 do
        local widget = UIManager._window_stack[i].widget
        if not widget.toast and not widget.invisible then return widget end
    end
end

--- Whether the page opened from a question, or the message that it failed, is gone.
local function back_from_page()
    local top = UIManager:getTopmostVisibleWidget()
    return not state.behind or state.overlay or top == state.behind or state.plugin:inFront()
end

--- The next link to handle. Those that waited when another one was opened are
--- not asked about over that page; a link sent while reading is.
local function next_link()
    local back = back_from_page()
    if back then state.behind = nil end
    for i, item in ipairs(state.links) do
        if back or not item.waits then return table.remove(state.links, i) end
    end
end

--- Asks what to do with a link or text.
local function ask_about(item)
    local function done()
        state.prompt, state.window, state.asked = nil, nil, nil
        remember()
    end
    local from = string.format(item.kind == "link" and _("Link from %s") or _("Text from %s"), item.sender)
    if #state.links > 0 then from = string.format(_("%s, %d more after it"), from, #state.links) end
    state.asked, item.asked_again = item, item.old
    remember() -- writing takes a moment: not while the question already waits for a tap
    state.prompt = ConfirmBox:new{
        text = from .. "\n\n" .. label(item),
        no_ok_button = true,
        cancel_text = _("Decline"),
        -- Also for a tap outside the question.
        cancel_callback = function()
            done()
            if not forget(item) then
                say(_("This could not be deleted. You can still find it in Settings → Quick Share → Received items."))
            end
        end,
        other_buttons_first = true,
        other_buttons = {{
            { text = _("Read later"), callback = function()
                done()
                UIManager:nextTick(function() if state.plugin then state.plugin:readLater(item) end end)
            end },
            { text = _("Open"), callback = function()
                done()
                item.approved, item.waits = true, nil
                for __, other in ipairs(state.links) do other.waits = true end
                table.insert(state.links, 1, item)
                UIManager:nextTick(function()
                    if state.plugin and not state.suspended then state.plugin:wake() end
                end)
            end },
        }},
        flush_events_on_show = true,
    }
    state.window = show_question(state.prompt)
end

--- Opens at most one thing, since that can replace the copy of the plugin.
local function open_next()
    if state.prompt or not state.plugin or state.receiving then return end
    if #state.files > 0 then
        -- Not earlier: opening a file ends the session, and with it the transfer.
        local files = state.files
        state.files = {}
        if state.plugin.ui.document then
            -- Opening it would close the current book.
            for __, item in ipairs(files) do
                UIManager:show(Notification:new{ text = _("Received: ") .. label(item) })
            end
        elseif #files == 1 then
            state.plugin:open(files[1])
        else
            state.plugin:showList()
        end
        return
    end
    local item = next_link()
    if not item then return end
    if item.approved then state.behind = UIManager:getTopmostVisibleWidget() end
    if item.approved or not ask() then return state.plugin:open(item) end
    ask_about(item)
end

--- Whether the question can be answered: not closed by something else, and not
--- behind a page, as SimpleUI's Home that opens just after KOReader has started.
local function question_visible()
    if not UIManager:isWidgetShown(state.window) then return false end
    for i = #UIManager._window_stack, 1, -1 do
        local widget = UIManager._window_stack[i].widget
        if widget == state.window then break end
        if widget.covers_fullscreen then return false end
    end
    return true
end

--- Takes the question about a link back, to ask it again later: only a tap is
--- an answer. SimpleUI closes questions when the Kindle goes to sleep, and any
--- program can close all windows, without telling us.
local function postpone_prompt()
    if not state.prompt then return end
    UIManager:close(state.prompt)
    table.insert(state.links, 1, state.asked)
    state.prompt, state.window, state.asked = nil, nil, nil
end

--- Shows questions about files, and takes them back when the phone gives up.
local function check_questions()
    local open = {}
    state.receiving = false
    if wanted() and not state.stopping and lfs.attributes(OUT, "mode") == "directory" then
        for name in lfs.dir(OUT) do
            local id = name:match("^ask%-(%x+)$")
            if id then open[id] = true end
            if name:find("^receiving%-") then state.receiving = true end
        end
    end
    for id, box in pairs(state.questions) do
        if not open[id] then
            state.questions[id] = nil
            if box ~= true then UIManager:close(box) end
        end
    end
    for id in pairs(open) do
        if not state.questions[id] then
            local sender, pin, files = read(OUT .. "/ask-" .. id):match("^([^\n]*)\n([^\n]*)\n(.*)$")
            local function answer(word)
                state.questions[id] = true -- answered, waiting for the receiver to notice
                local f = io.open(OUT .. "/answer-" .. id, "w")
                if f then f:write(word) f:close() end
            end
            if not sender then
                state.questions[id] = nil -- gone already
            elseif not ask() then
                answer("yes")
            else
                local box = ConfirmBox:new{
                    text = string.format(_("Receive from %s?"), sender) .. "\n\n" .. files
                        .. "\n" .. string.format(_("Your phone should show PIN %s."), pin),
                    ok_text = _("Receive"),
                    cancel_text = _("Decline"),
                    dismissable = false,
                    flush_events_on_show = true,
                    ok_callback = function() answer("yes") end,
                    cancel_callback = function() answer("no") end,
                }
                state.questions[id] = box
                show_question(box)
            end
        end
    end
end

function QuickShare:arrived(item)
    -- Files were asked about before they came. Texts and links were not.
    if item.kind == "file" or item.kind == "text" and not ask() then
        table.insert(state.files, item)
    elseif #state.links < WAITING then
        table.insert(state.links, item)
    end
end

function QuickShare:open(item)
    if item.kind == "link" then
        if self.ui.webbrowser then
            self:hideOverlay()
            self.ui.webbrowser:openDirectUrl(item.what)
        else
            say(_("The Web Browser plugin is not installed.\n\n") .. label(item))
        end
        return
    end
    local path = INBOX .. "/" .. item.what
    if lfs.attributes(path, "mode") == "file" then
        end_session()
        require("apps/reader/readerui"):showReader(path)
    else
        say(_("This file is no longer there: ") .. item.what, 3)
    end
end

--- Keeps a link or text in To Be Read, on Home. A link is downloaded there.
function QuickShare:readLater(item)
    local reading = self.ui.readingmode
    if not reading or not reading.readLater or not reading:readLater(item.kind == "link" and item.what or INBOX .. "/" .. item.what) then
        say(_("This could not be added to To Be Read. You can find it in Settings → Quick Share → Received items.") .. "\n\n" .. label(item))
    elseif not self.ui.document and (state.overlay or self:inFront()) then
        UIManager:show(Notification:new{ text = item.kind == "link" and _("Link saved in To Be Read") or _("Saved in To Be Read") })
    end
end

-- Overlay -------------------------------------------------------------------

function QuickShare:hideOverlay()
    if state.overlay then
        UIManager:close(state.overlay)
        state.overlay, state.overlay_text = nil, nil
    end
end

--- Whether the file browser, the book or SimpleUI's home screen is in front.
function QuickShare:inFront()
    local top = UIManager:getTopmostVisibleWidget()
    return top == self.ui or top ~= nil and top.name == "homescreen"
end

--- Shows or updates the overlay. It hides while a received page is open and
--- comes back once nothing covers the file browser or the book. With a button
--- in SimpleUI's bar it is only shown when asked for, and can be closed.
function QuickShare:updateOverlay()
    if not self.ui then return end
    local button = has_button()
    if button and not state.panel then return self:hideOverlay() end
    if not state.session and not state.panel then return end
    if not state.overlay and not self:inFront() then return end
    local text = _("Quick Share is on") .. "\n\n"
        .. (state.ready and string.format(_("Ready. On your phone, tap Share → Quick Share → %s."), name()) or _("Starting…"))
    if state.session then
        text = text .. "\n\n" .. (state.ends and string.format(_("Turns off at %s."), os.date("%H:%M", state.ends)) or _("Stays on until you stop it."))
    end
    if button then
        if always() then text = text .. "\n\n" .. _("Always available is on in the settings.") end
    elseif always() then
        text = text .. "\n" .. _("Always available is on in the settings, so stopping only closes this message.")
    end
    if text == state.overlay_text then return end
    self:hideOverlay()
    state.overlay_text = text
    local function close_panel()
        state.panel = false
        self:hideOverlay()
    end
    local buttons = {
        {
            { text = _("Received items"), callback = function()
                if button then close_panel() end
                self:showList()
            end },
            { text = _("Stop"), callback = function()
                if button then
                    close_panel()
                    self:stop()
                else
                    end_session()
                    self:wake()
                end
            end },
        },
    }
    if state.session then
        table.insert(buttons, 1, {{
            text = state.ends and _("Keep on until stopped") or _("Turn off after 10 minutes"),
            callback = function()
                G_reader_settings:saveSetting("quickshare_minutes", state.ends and 0 or 10)
                self:startSession()
            end,
        }})
    end
    if button then
        table.insert(buttons, {{ text = _("Close"), callback = close_panel }})
    end
    state.overlay = ButtonDialog:new{
        title = text,
        title_align = "center",
        dismissable = button,
        tap_close_callback = function() state.panel, state.overlay, state.overlay_text = false, nil, nil end,
        buttons = buttons,
    }
    UIManager:show(state.overlay)
end

function QuickShare:startSession()
    state.session, state.retry, state.problem = true, 0, nil
    state.greet = has_button() and not state.panel
    state.ends = minutes() > 0 and os.time() + minutes() * 60 or nil
    update_awake()
    self:hideOverlay()
    -- The menu closes after this call; the overlay must not count it as "covered".
    UIManager:nextTick(function()
        if state.plugin and state.session then
            state.overlay_text = nil
            state.plugin:wake()
        end
    end)
end

--- Turns sharing off, also when it is always on. Asks when that needs a word.
function QuickShare:stop()
    local function off()
        if always() then G_reader_settings:saveSetting("quickshare_always", false) end
        end_session()
        self:wake()
    end
    local text = state.receiving and _("Something is arriving. Stop anyway?")
        or always() and _("Phones nearby can always share to this Kindle. Turn that off?")
    if not text then return off() end
    UIManager:show(ConfirmBox:new{ text = text, ok_text = _("Turn off"), ok_callback = off })
end

--- A tap on SimpleUI's button.
function QuickShare:press()
    local now = status()
    if now == "off" then
        self:startSession()
    elseif now == "problem" then
        UIManager:show(ConfirmBox:new{
            text = _("Quick Share does not work right now: ") .. state.problem,
            ok_text = _("Try again"),
            ok_callback = function() self:startSession() end,
        })
    else
        self:stop()
    end
end

--- From the Tools menu or a gesture: starts it, or shows the overlay if the
--- button already says that it is on.
function QuickShare:show()
    if has_button() and (state.session or always()) then
        state.panel, state.overlay_text = true, nil
        UIManager:nextTick(function() if state.plugin then state.plugin:wake() end end)
    else
        self:startSession()
    end
end

-- Timer and events ----------------------------------------------------------

local function tick()
    state.timer = false
    -- Tinta broadcasts Resume just before it takes down its sleep page.
    local other = not state.suspended and tinta()
    if other and other.sleeping then
        update_awake()
        state.timer = true
        return UIManager:scheduleIn(POLL, tick)
    end
    if not state.suspended and state.ends and os.time() >= state.ends then end_session() end
    local busy = supervise()
    if state.plugin and not state.suspended then
        local items
        items, state.offset = items_since(state.offset or 0)
        for __, item in ipairs(items) do state.plugin:arrived(item) end
        remember() -- before any question is shown
        check_questions()
        if state.prompt and not question_visible() then postpone_prompt() end
        update_awake()
        open_next()
        if state.plugin then state.plugin:updateOverlay() end
        if state.greet and state.ready then
            state.greet = false
            UIManager:show(Notification:new{
                text = string.format(_("Ready. On your phone, tap Share → Quick Share → %s."), name()),
                timeout = 5,
            })
        end
    end
    update_button()
    if busy or wanted() or not state.suspended and (state.prompt or #state.links + #state.files > 0) then
        state.timer = true
        UIManager:scheduleIn(lfs.attributes(OUT .. "/phone") and POLL_PHONE or POLL, tick)
    end
end

--- Runs the timer now. Safe to call at any time.
function QuickShare:wake()
    UIManager:unschedule(tick)
    tick()
end

function QuickShare:init()
    state.plugin = self
    if not state.offset then
        -- Items from earlier sessions are in the list; don't announce them again,
        -- unless they were waiting for an answer when KOReader stopped.
        local items, open = nil, {}
        items, state.offset = items_since(0)
        local noted, places, fine = G_reader_settings:readSetting("quickshare_unanswered"), {}, true
        if noted ~= nil and type(noted) ~= "table" then noted, fine = {}, false end
        for i, item in ipairs(noted or {}) do
            if type(item) == "table" and type(item.at) == "number" and type(item.sum) == "string" then
                open[item.at], places[i] = item.sum, item.at
            else
                fine = false -- from before there were checksums, with the address
                break
            end
        end
        for __, item in ipairs(items) do
            if ask() and open[item.at] and open[item.at] == md5(item.line) then
                item.old = true
                table.insert(state.links, item)
            end
        end
        state.noted = fine and table.concat(places, " ") or nil
        if not fine then remember() end -- takes them out of the settings
    end
    self.ui.menu:registerToMainMenu(self)
    if link == nil then
        local fine, found = pcall(function()
            return dofile(HERE .. "/simpleui_link.lua"){
                dir = HERE,
                status = status,
                label = button_label,
                -- Later, so that a question opens after SimpleUI has handled the tap.
                tap = function() UIManager:nextTick(function() if state.plugin then state.plugin:press() end end) end,
            }
        end)
        link = fine and found or false
    end
    Dispatcher:registerAction("quickshare_show", {
        category = "none", event = "ShowQuickShare", title = _("Quick Share"), general = true,
    })
    UIManager:nextTick(function()
        if state.plugin ~= self then return end
        if link then link.place() end
        -- Left by the Quick Share icon on the Kindle's home screen.
        if lfs.attributes(OUT .. "/open") then
            os.remove(OUT .. "/open")
            self:startSession()
        elseif (wanted() or #state.links > 0 or lfs.attributes(OUT .. "/restore")) and not state.timer then
            self:wake()
        end
    end)
end

function QuickShare:onShowQuickShare()
    self:show()
    return true
end

function QuickShare:onReaderReady()
    -- A text that was kept for later is being read now.
    local file = self.ui.document and self.ui.document.file or ""
    if file:sub(1, #INBOX + 1) == INBOX .. "/" and self.ui.readingmode and self.ui.readingmode.notLater then
        for __, item in ipairs((items_since(0))) do
            if item.kind == "text" and INBOX .. "/" .. item.what == file then
                self.ui.readingmode:notLater(file)
                break
            end
        end
    end
    -- The button is not visible in a book.
    if state.session and not state.suspended and has_button() then
        UIManager:show(Notification:new{ text = _("Quick Share is on. To stop it: Tools → Quick Share."), timeout = 4 })
    end
end

function QuickShare:onSuspend()
    if state.plugin ~= self then return end
    state.suspended, state.receiving = true, false
    update_awake()
    check_questions() -- the receiver is stopping: close its file questions without answering
    self:hideOverlay()
    postpone_prompt()
    self:wake()
end

function QuickShare:onResume()
    if state.plugin ~= self then return end
    state.suspended, state.drawn = false, nil
    self:wake() -- check the end time before restarting the receiver or the idle timer
end

function QuickShare:onExit()
    if state.plugin ~= self then return end
    state.suspended = true
    end_session()
    supervise()
end
QuickShare.onRestart = QuickShare.onExit

function QuickShare:onCloseWidget()
    if state.plugin == self then
        state.panel = false
        self:hideOverlay()
        state.plugin = nil
    end
end

-- Menus ---------------------------------------------------------------------

function QuickShare:showList()
    local items = items_since(0)
    if #items == 0 then
        say(_("Nothing received yet."), 2)
        return
    end
    local dialog
    local buttons = {}
    for i = #items, math.max(1, #items - SHOWN + 1), -1 do
        table.insert(buttons, {{
            text = label(items[i]),
            align = "left",
            callback = function()
                UIManager:close(dialog)
                self:open(items[i])
            end,
        }})
    end
    dialog = ButtonDialog:new{ title = _("Received, newest first"), buttons = buttons }
    UIManager:show(dialog)
end

function QuickShare:askName()
    local dialog
    dialog = InputDialog:new{
        title = _("Name shown on phones"),
        description = _("Letters without accents, digits, spaces, - and _. Give each Kindle its own name."),
        input = name(),
        buttons = {{
            { text = _("Cancel"), id = "close", callback = function() UIManager:close(dialog) end },
            { text = _("Save"), is_enter_default = true, callback = function()
                G_reader_settings:saveSetting("quickshare_name", plain_name(dialog:getInputText()))
                UIManager:close(dialog)
                local running = pid()
                if running and not state.receiving then
                    state.stopping = true -- the timer starts it again with the new name
                    os.execute("kill " .. running)
                end
            end },
        }},
    }
    UIManager:show(dialog)
    dialog:onShowKeyboard()
end

function QuickShare:addToMainMenu(menu_items)
    menu_items.quickshare = {
        text = _("Quick Share"),
        sorting_hint = "tools",
        callback = function() self:show() end,
    }
    local function duration(text, value)
        return {
            text = text,
            radio = true,
            checked_func = function() return minutes() == value end,
            callback = function() G_reader_settings:saveSetting("quickshare_minutes", value) end,
        }
    end
    menu_items.quickshare_settings = {
        text = _("Quick Share"),
        sorting_hint = "setting",
        sub_item_table = {
            {
                text = _("Always available"),
                help_text = _("Phones nearby can share to this Kindle whenever KOReader is open and the Kindle is awake. It turns off during sleep."),
                checked_func = always,
                callback = function()
                    G_reader_settings:saveSetting("quickshare_always", not always())
                    state.retry, state.problem = 0, nil
                    self:wake()
                end,
            },
            {
                text = _("Ask before opening links and receiving files"),
                help_text = _("For each link you can choose Open, Read later or Decline. When this is off, links open by themselves and anyone nearby can send files while Quick Share is on."),
                checked_func = ask,
                callback = function() G_reader_settings:saveSetting("quickshare_ask", not ask()) end,
            },
            {
                text_func = function() return _("Name: ") .. name() end,
                keep_menu_open = true,
                callback = function() self:askName() end,
            },
            {
                text = _("When started from the Tools menu"),
                sub_item_table = {
                    duration(_("Turn off after 10 minutes"), 10),
                    duration(_("Stay on until stopped"), 0),
                },
                separator = true,
            },
            {
                text = _("Received items"),
                callback = function() self:showList() end,
            },
        },
    }
    if link then
        table.insert(menu_items.quickshare_settings.sub_item_table, 5, {
            text = _("Button in SimpleUI's bottom bar"),
            help_text = _("Shows whether Quick Share is on, and turns it on and off. Without it, a message stays on screen while Quick Share is on."),
            checked_func = has_button,
            callback = function()
                if not link.setShown(not has_button()) then
                    say(_("The bottom bar is full. Take a button out in SimpleUI's settings first."))
                end
            end,
        })
    end
end

return QuickShare
