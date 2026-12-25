--[[
What the reader sees while a page loads, and when it could not be loaded.

The browser waits for the network without drawing anything, so its own "Loading page…"
never got on the screen, and after a tap on a link or a search result it has none. When
a page fails, it shows the technical reason for three seconds.

M.start gets
    later(address, why)     keeps a link in To Be Read; false when that failed. Nil without saved articles.
                            With `why` it is not downloaded by itself.
    pending(address, why)   whether the link is there already, without its text
    remove(file)            of such a link
]]
local Device = require("device")
local UIManager = require("ui/uimanager")
local logger = require("logger")
local _ = require("gettext")
local T = require("ffi/util").template

local M = {}
local host = {}
local failure -- { address, why } of the page that has just failed
-- The browser's function that was called to open a page, with its arguments: until it asks
-- for the network, and while the page is loading.
local called, loading

local GONE = { [404] = true, [410] = true }
local REFUSED = { [401] = true, [402] = true, [403] = true, [407] = true, [451] = true }

--- One reason of main.lua or curl in plain words, whether trying again can help, and
--- whether it never will.
local function explain(why)
    local code = tonumber(why:match("HTTP[/%d.]* (%d%d%d)"))
    if why:find("Jina answered", 1, true) then -- about the service, not about the page
        return _("the online reader did not help"), code == 429 or code ~= nil and code >= 500, false, true
    end
    if GONE[code] then return T(_("it is no longer there (%1)"), code), false, true end
    if REFUSED[code] then return T(_("the website does not allow it (%1)"), code), false, false, false, true end
    if code then return T(_("the website has a problem (%1)"), code), code == 429 or code >= 500, false end
    if why:find("not a web page", 1, true) then return _("it is not a web page"), false, true end
    if why:find("too large", 1, true) then return _("it is too large"), false, true end
    if why:find("no article", 1, true) or why:find("no text", 1, true) or why:find("empty answer", 1, true) then
        return _("no text was found on it"), false, false
    end
    if why:find("not saved", 1, true) then return _("it could not be saved"), true, false end
    -- curl's and LuaSocket's: no connection, timeout, host not found, ...
    return _("the website did not answer"), true, false
end

--- `why`: one line for each way that was tried. Returns the reason in plain words, whether
--- trying again later can help, whether the page is of no use at all, and whether the
--- website refuses to give it.
function M.explain(why)
    local text, again, refused, vague
    for line in why:gmatch("[^\n]+") do
        local this, may_help, never, service, refuses = explain(line)
        if never then return this, false, true, false end
        refused = refused or refuses
        if not text or vague then text, vague = this, service end
        again = again or may_help
    end
    again = again or not text
    return text or _("the website did not answer"), again, false, refused and not again or false
end

--- Whether this is one of KOReader's plain messages. Outside of books SimpleUI shows a card of
--- its own in their place.
local function is_message(widget)
    local class = widget and getmetatable(widget)
    return class ~= nil and (class == package.loaded["ui/widget/infomessage"] or class == package.loaded["engines/sui_toast"])
end

--- Draws what is waiting to be drawn, before something that takes long.
local function draw() pcall(function() UIManager:forceRePaint() end) end

--- Shows "Loading page…" during `work`, unless the browser shows its own.
function M.during(work, ...)
    local message
    if not is_message(UIManager:getTopmostVisibleWidget()) then
        message = require("ui/widget/infomessage"):new{ text = _("Loading page…") }
        UIManager:show(message)
    end
    draw()
    local results = { pcall(work, ...) }
    if message then UIManager:close(message) end
    if not results[1] then error(results[2], 0) end
    return unpack(results, 2, 5)
end

--- Before other requests, such as a search: the browser shows a message for those.
function M.before()
    if is_message(UIManager:getTopmostVisibleWidget()) then draw() end
end

--- main.lua could not load `address`. `why` is what the browser gets as error.
function M.failed(address, why) failure = { address = address, why = why } end

local function open(web, call)
    local before = called
    called = call
    local ok, result = pcall(call.open, web, unpack(call, 1, call.count))
    called = before
    if not ok then error(result, 0) end
    return result
end

--- Says why a page could not be loaded, and offers what can be done.
local function ask(web, address, why, retry, reopen_results)
    local ConfirmBox = require("ui/widget/confirmbox")
    local reason, again, useless = M.explain(why)
    local file = host.pending and host.pending(address, not again and why or nil)
    local function results()
        local found = web.last_results
        if not reopen_results or not found or not found.items or #found.items == 0 then return end
        UIManager:nextTick(function() web:showResultsMenu(found.query, found.items, found.engine_display, found.engine_name) end)
    end
    local buttons = {}
    local function button(text, action) table.insert(buttons, { text = text, callback = action }) end
    if file and useless then
        button(_("Remove"), function() host.remove(file) results() end)
    elseif not file and not useless and host.later then
        -- "Read later" is a promise that it will be there.
        button(again and _("Read later") or _("Keep link"), function()
            local kept = host.later(address, not again and why or nil)
            UIManager:show(require(kept and "ui/widget/notification" or "ui/widget/infomessage"):new{
                text = kept and _("Link saved in To Be Read") or _("The link could not be saved."),
            })
            results()
        end)
    end
    if retry then
        -- After this box is gone, so that "Loading page…" is on top.
        button(_("Try again"), function() UIManager:nextTick(function() open(web, retry) end) end)
    end
    local text = T(_("This page could not be loaded: %1."), reason) .. "\n\n" .. address:gsub("^https?://", ""):sub(1, 200)
    if useless then -- nothing to add
    elseif file then
        text = text .. "\n\n" .. _("It stays in To Be Read.")
        if not again then text = text .. " " .. _("You will have to try again yourself.") end
    elseif host.later and not again then
        text = text .. "\n\n" .. _("You can keep the link in To Be Read, but you will have to try again yourself.")
    end
    UIManager:show(ConfirmBox:new{
        text = text,
        icon = "notice-warning",
        no_ok_button = true,
        cancel_text = _("Close"),
        cancel_callback = results,
        other_buttons_first = true,
        other_buttons = #buttons > 0 and { buttons } or nil,
    })
    -- Taps made while the page was loading are not an answer.
    Device.input:inhibitInputUntil(true)
end

--- Follows the browser's own functions. Has to come before articles.lua does the same:
--- "Try again" then asks the network and does not show a saved copy.
local function hook(web)
    local Browser = web and getmetatable(web)
    Browser = Browser and Browser.__index
    if type(Browser) ~= "table" or Browser.readingmode_loading or not Browser.handleFetchError or not Browser.runWhenReachable then return end
    Browser.readingmode_loading = true
    for __, name in ipairs{ "openDirectUrl", "openResult", "openBookmarkEntry", "onLinkTapped" } do
        local original = Browser[name]
        if original then
            Browser[name] = function(self, ...) return open(self, { open = original, count = select("#", ...), ... }) end
        end
    end
    local reachable = Browser.runWhenReachable
    Browser.runWhenReachable = function(self, url, action)
        local call = called
        return reachable(self, url, call and function(...)
            loading = call
            local ok, result = pcall(action, ...)
            loading = nil
            if not ok then error(result, 0) end
            return result
        end or action)
    end
    local original = Browser.handleFetchError
    Browser.handleFetchError = function(self, err, reopen_results, ...)
        local this = failure
        failure = nil
        if this and this.why == err then
            local ok, problem = pcall(ask, self, this.address, this.why, loading, reopen_results)
            if ok then return end
            logger.warn("readingmode: no question about the failed page:", problem)
        end
        return original(self, err, reopen_results, ...)
    end
end

function M.start(functions, get_web)
    host = functions
    UIManager:nextTick(function() hook(get_web()) end) -- the browser is loaded by then
end

return M
