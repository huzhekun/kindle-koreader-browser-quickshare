--[[
Reading mode for webbrowser.koplugin's Markdown view.

That plugin downloads "https://r.jina.ai/<page>", an outside service that turns
pages into text. This plugin catches those downloads and uses the default mode,
then the fallback if that fails:

* reader: download the page itself and extract the article on this Kindle
* jina:   leave it to r.jina.ai
* whole:  the entire page as text, menus included, converted on this Kindle

It also sets the font, margins, text size and line spacing of that view, and turns
Markdown into HTML with the helper, which is much faster than doing it in Lua
and downloads the page's images.

Pages that were read are saved and listed among the books: see articles.lua.

Nothing in webbrowser.koplugin is changed, so it can be updated freely.
]]
local DataStorage = require("datastorage")
local Device = require("device")
local LuaSettings = require("luasettings")
local UIManager = require("ui/uimanager")
local WidgetContainer = require("ui/widget/container/widgetcontainer")
local ffi = require("ffi")
local process = require("ffi/util")
local lfs = require("libs/libkoreader-lfs")
local logger = require("logger")
local socket = require("socket")
local socketutil = require("socketutil")
local util = require("util")
local _ = require("gettext")

local HERE = debug.getinfo(1, "S").source:match("^@(.*)/") or "plugins/readingmode.koplugin"
local GATEWAY = "https://r.jina.ai/"
local MAX_PAGE = 6 * 1024 * 1024
-- Laying out a very long article takes over a second. Above LONG bytes of HTML, only
-- about the first START of them are laid out before the page appears.
local LONG, START = 40000, 8000
local TMP = "/var/tmp/readingmode"
local SHOW = TMP .. ".show" -- what a page may load: its images and the fonts

-- Saved articles are an extra: without them, or when they fail, reading mode works as before.
local loaded, articles = pcall(dofile, HERE .. "/articles.lua")
if not loaded then
    logger.warn("readingmode: no saved articles:", articles)
    articles = nil
end

--- Calls a function of articles.lua. Returns nil when that is not possible.
local function article(name, ...)
    if not articles then return end
    local ok, value = pcall(articles[name], ...)
    if ok then return value end
    logger.warn("readingmode: saved articles,", name .. ":", value)
end

pcall(ffi.cdef, "int nice(int);")

local ReadingMode = WidgetContainer:extend{
    name = "readingmode",
    is_doc_only = false,
}

local MODES = { "reader", "jina", "whole" }
local NAMES = {
    reader = _("Reader (on this Kindle)"),
    jina = _("Jina (online service)"),
    whole = _("Whole page"),
    none = _("None"),
}

-- Layout choices: { label, value }; the default is marked.
local FONTS = {
    { _("Noto Serif"), "NotoSerif", true },
    { _("Noto Sans"), "NotoSans" },
    { _("MuPDF default"), "serif" },
}
local MARGINS = { { _("None"), 0 }, { _("Small"), 12 }, { _("Medium"), 28, true }, { _("Large"), 50 } }
local SIZES = { { "80%", 0.8 }, { "90%", 0.9 }, { "100%", 1, true }, { "115%", 1.15 }, { "130%", 1.3 }, { "150%", 1.5 }, { "175%", 1.75 } }
local SPACING = { { _("Tight"), 1.25 }, { _("Normal"), 1.5, true }, { _("Loose"), 1.75 } }

local function layout(name, choices)
    local value = G_reader_settings:readSetting("readingmode_" .. name)
    local fallback
    for __, choice in ipairs(choices) do
        if choice[2] == value then return value, choice[1] end
        if choice[3] then fallback = choice end
    end
    return fallback[2], fallback[1]
end

-- MuPDF knows all four styles of its built-in serif. For Noto, name the files.
local FACE = "@font-face { font-family: Page; src: url('%s-%s.ttf'); font-weight: %s; font-style: %s; }\n"
local STYLES = {
    { "Regular", "normal", "normal" }, { "Bold", "bold", "normal" },
    { "Italic", "normal", "italic" }, { "BoldItalic", "bold", "italic" },
}

local CSS = [[
@page { margin: %dpx %dpx; }
html, body { margin: 0; padding: 0; background-color: #fff; color: #000; }
body { font-family: Page, serif; font-size: %.2fem; line-height: %.2f; word-wrap: break-word; }
a { color: #000; text-decoration: underline; }
h1, h2, h3, h4, h5, h6 { margin: 1.2em 0 0.6em 0; font-weight: bold; line-height: 1.25; }
h1 { margin-top: 0.4em; }
p { margin: 0 0 0.8em 0; }
ul, ol { margin: 0.4em 0 0.8em 0; padding-left: 1.6em; }
blockquote { margin: 1em 0; padding-left: 1em; border-left: 3px solid #999; color: #333; }
pre, code { font-family: monospace; font-size: 0.85em; background-color: #f2f2f2; }
img { max-width: 100%%; }
pre { margin: 1em 0; padding: 0.6em; white-space: pre-wrap; }
table { border-collapse: collapse; } td, th { border: 1px solid #999; padding: 0.2em 0.4em; }
]]

local function margin_px() return Device.screen:scaleBySize((layout("margin", MARGINS))) end
local function images() return G_reader_settings:nilOrTrue("readingmode_images") end

local function css()
    local margin = margin_px()
    local font, faces = layout("font", FONTS), {}
    local style = CSS:format(math.min(margin, Device.screen:scaleBySize(16)), margin,
        (layout("size", SIZES)), (layout("spacing", SPACING)))
    if font == "serif" then return (style:gsub("Page, serif", "serif")) end
    for __, style in ipairs(STYLES) do
        table.insert(faces, FACE:format(font, unpack(style)))
    end
    return table.concat(faces) .. style
end

local function default_mode()
    local mode = G_reader_settings:readSetting("readingmode_default")
    return mode ~= "none" and NAMES[mode] and mode or "reader"
end

--- "none" or a mode other than the default one.
local function fallback_mode()
    local mode = G_reader_settings:readSetting("readingmode_fallback")
    if not NAMES[mode] or mode == default_mode() then
        mode = default_mode() == "jina" and "reader" or "jina"
    end
    return mode
end

local function page_sink(chunks)
    local size = 0
    return function(chunk)
        if chunk then
            size = size + #chunk
            if size > MAX_PAGE then return nil, "page too large" end
            table.insert(chunks, chunk)
        end
        return 1
    end
end

--- What the server says about a page: its charset, or nil and why it cannot be used.
local function check_kind(kind)
    kind = (kind ~= "" and kind or "text/html"):lower()
    if not kind:find("html", 1, true) then return nil, "not a web page: " .. kind end
    return kind:match("charset=[\"']?([%w_%-]+)") or ""
end

--- Downloads with curl, straight to a file and compressed: less than half the time
--- of LuaSocket for a big page. Returns the page, nil and why not, or false when
--- curl itself is the problem.
local function download_compressed(url)
    local file, info = TMP .. ".html", TMP .. ".info"
    os.remove(info)
    os.execute(util.shell_escape{
        "curl", "--silent", "--compressed", "--globoff", "--location", "--max-redirs", "5",
        "--proto", "=http,https", "--proto-redir", "=http,https", "--connect-timeout", "10", "--max-time", "20",
        "--user-agent", "Mozilla/5.0 (compatible; KOReader)", "--header", "Accept: text/html,application/xhtml+xml",
        "--write-out", "%{stderr}%{exitcode}\\n%{http_code}\\n%{content_type}\\n%{url_effective}\\n", "--url", url,
    } .. " 2>" .. info .. " | head -c " .. MAX_PAGE + 1 .. " >" .. file)
    local f = io.open(info, "r")
    local text = f and f:read("*a") or ""
    if f then f:close() end
    os.remove(info)
    local exit, code, kind, final = text:match("^(%d+)\n(%d+)\n([^\n]*)\n([^\n]*)\n")
    local size = lfs.attributes(file, "size") or 0
    if exit and size > MAX_PAGE then return nil, "page too large" end
    if exit == "6" or exit == "7" or exit == "28" then return nil, "no connection or timeout" end
    if exit ~= "0" then return false end
    if code ~= "200" then return nil, "HTTP " .. code end
    local charset, why = check_kind(kind)
    if not charset then return nil, why end
    return { file = file, url = final:match("^https?://") and final or url, charset = charset ~= "" and charset or nil }
end

--- Downloads the page itself. Returns { file or body, url, charset } or nil and why not.
local function download(request, url)
    local page, why = download_compressed(url)
    if page ~= false then return page, why end
    local chunks = {}
    socketutil:set_timeout(10, 20)
    local ok, code, headers, status = request{
        url = url,
        method = "GET",
        headers = {
            ["user-agent"] = "Mozilla/5.0 (compatible; KOReader)",
            ["accept"] = "text/html,application/xhtml+xml",
        },
        sink = page_sink(chunks),
    }
    if not ok then return nil, tostring(code) end
    if tonumber(code) ~= 200 then return nil, tostring(status or code) end
    headers = headers or {}
    local charset
    charset, why = check_kind(headers["content-type"] or "")
    if not charset then return nil, why end
    -- After a redirect, LuaSocket leaves the final address here.
    local final = headers.location
    return {
        body = table.concat(chunks),
        url = final and final:match("^https?://") and final or url,
        charset = charset ~= "" and charset or nil,
    }
end

--- Runs the helper; returns Markdown, or nil when there is no article.
local function convert(page, whole)
    local input, output = TMP .. ".html", TMP .. ".md"
    os.remove(output)
    local f
    if not page.file then
        f = io.open(input, "wb")
        if not f then return nil end
        f:write(page.body)
        f:close()
        page.file, page.body = input, nil
    end
    local args = { HERE .. "/reader", "--format", "md", "--url", page.url }
    if whole then table.insert(args, "--whole") end
    if page.charset then
        table.insert(args, "--charset")
        table.insert(args, page.charset)
    end
    table.insert(args, input)
    table.insert(args, output)
    -- 0: converted, 3: nothing to show, anything else: the helper itself failed.
    os.execute(util.shell_escape(args) .. " >/dev/null 2>&1; e=$?; [ $e = 0 ] || [ $e = 3 ] || echo readingmode: helper failed with $e >&2")
    f = io.open(output, "rb")
    local text = f and f:read("*a")
    if f then f:close() end
    os.remove(output)
    return text ~= "" and text or nil
end

-- Where the reader left each page. The browser itself always starts at the top.
local MAX_PLACES = 200
local places = LuaSettings:open(DataStorage:getSettingsDir() .. "/readingmode_places.lua")
local addresses = {} -- of the pages opened since the start, by their text
local finals = {} -- where these addresses led, if elsewhere
local shown -- the viewer on screen

local function text_key(text) return #text .. text:sub(1, 200) .. text:sub(-200) end

local function save_place(view)
    local url = view and view.readingmode_url
    local box = view and view.scroll_widget and view.scroll_widget.htmlbox_widget
    -- Before the whole article is laid out, the page count means nothing.
    if not url or not box or view.readingmode_rest then return end
    local all = places:readSetting("places") or {}
    local old = all[url]
    if article("save_place", view, box.page_number, box.page_count) then
        -- A saved article keeps its own place. Nothing is lost if we stop before this is written.
        if old or all[view.readingmode_old_url] then
            all[url], all[view.readingmode_old_url] = nil, nil
            places:saveSetting("places", all)
            places:flush()
        end
        return
    end
    if old and old.page == box.page_number and old.pages == box.page_count then return end
    all[url] = box.page_number > 1 and { page = box.page_number, pages = box.page_count, time = os.time() } or nil
    if view.readingmode_old_url ~= url then all[view.readingmode_old_url] = nil end
    local count, oldest = 0, nil
    for key, place in pairs(all) do
        count = count + 1
        if not oldest or place.time < all[oldest].time then oldest = key end
    end
    if count > MAX_PLACES then all[oldest] = nil end
    places:saveSetting("places", all)
    places:flush()
end

--- The page to show for a saved place. Pictures, fonts and margins change the page count.
local function page_for(place, count)
    if place.pages == count then return place.page end
    return math.max(1, math.min(count, math.floor((place.page - 0.5) / place.pages * count) + 1))
end

--- Goes to the saved place, unless the reader has turned a page since.
local function go_to_place(view)
    local box = view.scroll_widget.htmlbox_widget
    if view.readingmode_place and box.page_number == (view.readingmode_page or 1) then
        -- The beginning has the same first pages as the whole article.
        view.readingmode_page = view.readingmode_rest and math.min(view.readingmode_place.page, box.page_count)
            or page_for(view.readingmode_place, box.page_count)
        box:setPageNumber(view.readingmode_page)
    end
end

local active, serial = nil, 0

local function result(path)
    local f = io.open(path, "rb")
    if not f then return end
    local html = f:read("*a")
    f:close()
    os.remove(path)
    if html and html ~= "" then return html end
end

local function cancel(view)
    local job = active
    if not job or view and view ~= job.view then return end
    active = nil
    job.view.readingmode_loading = nil
    UIManager:unschedule(job.poll)
    if job.pid then
        -- The helper and curl share a process group. Reap before reusing the cache.
        process.terminateSubProcess(job.pid)
        process.isSubProcessDone(job.pid, true)
        if lfs.attributes(SHOW, "mode") == "directory" then
            for name in lfs.dir(SHOW) do
                if name:match("^" .. job.pid .. "%-%x+%.raw$") or name:match("^" .. job.pid .. "%-%x+%.part$") then
                    os.remove(SHOW .. "/" .. name)
                end
            end
        end
    end
    os.remove(job.args[3])
    os.remove(job.args[4])
    os.remove(job.args[4] .. ".part")
end

--- Swaps the page's content for `html`, on the same page number.
local function replace(view, html, refresh)
    view.readingmode_rest = nil
    local scroll = view.scroll_widget
    local box = scroll.htmlbox_widget
    local page = box.page_number
    local function load(body)
        box:free()
        box:setContent(body, scroll.css, scroll.default_font_size, scroll.is_xhtml, nil, SHOW)
    end
    if pcall(load, html) then
        scroll.html_body = html
    else
        load(scroll.html_body)
    end
    box:setPageNumber(math.min(page, box.page_count))
    go_to_place(view)
    scroll.v_scroll_bar.enable = box.page_count > 1
    scroll:_updateScrollBar()
    view:updatePrevNextButtonState()
    UIManager:setDirty(view, refresh)
end

--- The open book or the file browser.
local function current_ui()
    local reader = package.loaded["apps/reader/readerui"]
    local files = package.loaded["apps/filemanager/filemanager"]
    return reader and reader.instance or files and files.instance
end

--- The browser and its record of the page in `view`, if that comes from the browser.
local function browser_page(view)
    local ui = current_ui()
    local web = ui and ui.webbrowser
    local page = web and web.current_page
    if page and page.markdown == view.markdown and (page.source_url or ""):match("^https?://") then return web, page end
end

--- Finds the address of the page in `view`, and the place where the reader left it.
local function identify(view)
    local web, page = browser_page(view)
    local asked = page and page.source_url or addresses[text_key(view.markdown or "")]
    if not asked then return end
    local old = asked:gsub("#.*", "") -- how places were filed before there were saved articles
    local from = article("address", asked) or old
    local url = finals[old] and article("address", finals[old]) or from
    view.readingmode_url, view.readingmode_old_url = url, old
    view.readingmode_from = from ~= url and from or nil
    local all = places:readSetting("places") or {}
    view.readingmode_place = article("place", url) or all[url] or all[old]
    if web then
        -- Left over from the page before, it would keep the browser from noticing that this one closes.
        web.replacing_viewer = nil
        -- The same page again: Back should not show the old copy of it.
        local before = web.history[#web.history]
        if before and before ~= page and article("address", before.source_url or "") == url then table.remove(web.history) end
    end
    return page
end

--- The first pages of a long article, cut between two paragraphs. The page viewer
--- closes tags left open. Returns nil when it is not worth it.
local function beginning(html, place)
    local cut = #html > LONG and html:find("\n<p>", START, true)
    -- Not when the reader left off further down.
    if not cut or place and place.page > place.pages * cut / #html * 0.8 then return end
    return html:sub(1, cut)
end

--- Lays out the whole article once its beginning is on screen.
local function show_rest(view)
    local scroll = view.scroll_widget
    if view.readingmode_rest and scroll and scroll.htmlbox_widget.document then
        local start = socket.gettime()
        replace(view, view.readingmode_rest, "ui")
        logger.info(("readingmode: all %d pages after %.1f s more"):format(scroll.htmlbox_widget.page_count, socket.gettime() - start))
    end
end

local function fetch_images(view, args)
    local job = { view = view, args = args }
    active = job
    view.readingmode_loading = true
    args[2] = "--background"
    -- The helper writes the page when it is done, and when it takes long also before that.
    local function swap()
        local html = result(args[4])
        local scroll = view.scroll_widget
        if html and scroll and scroll.htmlbox_widget.document and html ~= scroll.html_body
            and html:find("<img ", 1, true) then
            replace(view, html, "full")
        end
    end
    job.poll = function()
        if active ~= job then return end
        if not images() then return cancel() end
        if not job.pid then
            -- The helper drops old pictures, but a page that is being saved needs them.
            if article("busy") then return UIManager:scheduleIn(0.25, job.poll) end
            -- Only the child runs the helper. No shell or blocking wait in the UI.
            job.pid = process.runInSubProcess(function()
                pcall(function() ffi.C.nice(10) end) -- turning pages comes first
                article("unpack", view)
                ffi.C.execl(args[1], unpack(args, 1, #args + 1))
            end)
            if not job.pid then return cancel() end
            -- Also set it here, in case we close before the child gets to setpgid.
            ffi.C.setpgid(job.pid, job.pid)
        elseif process.isSubProcessDone(job.pid) then
            job.pid = nil
            swap()
            cancel()
            article("swapped", view)
            return
        elseif lfs.attributes(args[4], "mode") then
            swap()
            article("swapped", view)
        end
        UIManager:scheduleIn(0.25, job.poll)
    end
    UIManager:scheduleIn(0.1, job.poll) -- let the first paint finish
end

--- The first pass reads only cached pictures. Exit 2 means some are missing.
local function render(text, view)
    serial = serial + 1
    local path = TMP .. "." .. ffi.C.getpid() .. "-" .. serial
    local input, output = path .. ".md", path .. ".html"
    os.remove(output)
    local f = io.open(input, "wb")
    if not f then return nil end
    f:write(text)
    f:close()
    local args = { HERE .. "/reader", "--cached", input, output }
    if images() then
        local screen = Device.screen
        table.insert(args, SHOW)
        -- 14: the scroll bar and its gap. Two thirds of a screen leaves room for a caption.
        table.insert(args, tostring(screen:getWidth() - 2 * margin_px() - screen:scaleBySize(14)))
        table.insert(args, tostring(math.floor(screen:getHeight() * 2 / 3)))
    end
    local status = os.execute(util.shell_escape(args) .. " >/dev/null 2>&1")
    local html = result(output)
    if html and images() and (status == 512 or status == 2) then
        fetch_images(view, args)
    else
        os.remove(input)
        os.remove(output .. ".part")
    end
    return html
end

-- Each mode returns Markdown, or nil and why not.
local fetch = {}

local function on_device(whole)
    return function(request, url, seen)
        if not seen.tried then
            seen.tried = true
            seen.page, seen.why = download(request, url)
        end
        if not seen.page then return nil, seen.why end
        local text = convert(seen.page, whole)
        return text, not text and (whole and _("no text on this page") or _("no article found on this page")) or nil
    end
end
fetch.reader = on_device(false)
fetch.whole = on_device(true)

function fetch.jina(request, url)
    local chunks = {}
    socketutil:set_timeout(15, 60)
    local ok, code, __, status = request{
        url = GATEWAY .. url,
        method = "GET",
        headers = { ["user-agent"] = "Mozilla/5.0 (compatible; KOReader)" },
        sink = page_sink(chunks),
    }
    if not ok or tonumber(code) ~= 200 then return nil, tostring(status or code) end
    local text = table.concat(chunks)
    return text ~= "" and text or nil, text == "" and _("empty answer") or nil
end

--- Stands in for the browser's request function on Jina addresses.
local function readable(request, reqt)
    local url = reqt.url:sub(#GATEWAY + 1)
    local modes = { default_mode(), fallback_mode() }
    local reasons, seen, start = {}, {}, socket.gettime()
    for __, mode in ipairs(modes) do
        if mode == "none" then break end
        local ok, text, why = pcall(fetch[mode], request, url, seen)
        if ok and text then
            os.remove(TMP .. ".html")
            local address = url:gsub("#.*", "")
            addresses[text_key(text)] = address
            finals[address] = seen.page and seen.page.url ~= url and seen.page.url or nil
            logger.info("readingmode:", mode, url, ("text after %.1f s"):format(socket.gettime() - start))
            reqt.sink(text)
            return 1, 200, {}, "HTTP/1.1 200 OK"
        end
        why = tostring(ok and why or text)
        logger.info("readingmode:", mode, "failed:", why, url)
        table.insert(reasons, NAMES[mode] .. ": " .. why)
    end
    os.remove(TMP .. ".html")
    return nil, table.concat(reasons, "\n")
end

--- Applies our layout and faster conversion to the browser's page viewer.
local function improve_viewer()
    local viewer = package.loaded["webbrowser_markdown_viewer"]
    local markdown = package.loaded["apps/filemanager/lib/md"]
    local html_widget = package.loaded["ui/widget/scrollhtmlwidget"]
    local button_table = package.loaded["ui/widget/buttontable"]
    if not viewer or not markdown or not html_widget or viewer.readingmode then return end
    viewer.readingmode = true
    viewer.covers_fullscreen = true -- else what is below is drawn too, for nothing
    for __, name in ipairs{ "handleBack", "onLinkTapped", "onClose", "onCloseWidget", "onSuspend" } do
        local original = viewer[name]
        viewer[name] = function(self, ...)
            cancel(self)
            if name == "onCloseWidget" or name == "onSuspend" then save_place(self) end
            if name == "onCloseWidget" then
                article("closed", self)
                self.readingmode_rest = nil
                if shown == self then shown = nil end
            end
            local result = original and original(self, ...)
            if name == "onClose" then article("left", self) end
            return result
        end
    end
    -- The browser's own version draws page 2, then says it is on page 1.
    viewer.refreshAfterNavigation = function(self)
        local scroll = self.scroll_widget
        if scroll then
            scroll.htmlbox_widget:freeBb()
            scroll:_updateScrollBar()
            self:updatePrevNextButtonState()
        end
        UIManager:setDirty("all", "full")
        -- Drop the taps made while the page was loading. They would turn its pages.
        Device.input:inhibitInputUntil(true)
    end
    local init, convert_in_lua = viewer.init, markdown.renderString
    viewer.init = function(self, ...)
        cancel()
        local start = socket.gettime()
        self.css = css()
        local page = identify(self)
        markdown.renderString = function(text)
            -- The viewer can read local resources. If the helper fails, show
            -- plain text instead of passing unchecked markup to it.
            local ok, html = pcall(render, text, self)
            if ok and html then
                local first = beginning(html, self.readingmode_place)
                if first then self.readingmode_rest = html end
                return first or html
            end
            return "<pre>" .. text:gsub("&", "&amp;"):gsub("<", "&lt;"):gsub(">", "&gt;") .. "</pre>"
        end
        os.execute("mkdir -p " .. SHOW .. " && ln -sf \"$PWD\"/fonts/noto/NotoS*.ttf " .. SHOW)
        if images() then self.dithered = true end -- smoother greys
        -- Lets the page load its images and the fonts named in the CSS.
        local new = html_widget.new
        html_widget.new = function(class, options)
            options.html_resource_directory = SHOW
            return new(class, options)
        end
        -- A button for the page's menu.
        local new_buttons = button_table and button_table.new
        if articles and page and button_table then
            button_table.new = function(class, options)
                table.insert(options.buttons[1], { text = "☰", callback = function() article("page_menu", self) end })
                return new_buttons(class, options)
            end
        end
        local ok, err = pcall(init, self, ...)
        html_widget.new = new
        if button_table then button_table.new = new_buttons end
        markdown.renderString = convert_in_lua
        if not ok then cancel(self); error(err, 0) end
        logger.info(("readingmode: page ready after %.1f s"):format(socket.gettime() - start))
        shown = self
        go_to_place(self)
        if page then article("opened", self, page) end
        -- Not stopped by anything but closing the page: it would stay cut off.
        if self.readingmode_rest then UIManager:scheduleIn(0.5, function() show_rest(self) end) end
    end
end

function ReadingMode:onSuspend()
    cancel()
    save_place(shown)
end
ReadingMode.onExit = ReadingMode.onSuspend
ReadingMode.onRestart = ReadingMode.onSuspend

--- Calls `change` with a module of KOReader, now or when it gets loaded.
local function when_loaded(name, change)
    if package.loaded[name] then return change(package.loaded[name]) end
    local file = package.searchpath and package.searchpath(name, package.path)
    if not file or package.preload[name] then return change(require(name)) end
    package.preload[name] = function(...)
        package.preload[name] = nil
        local module = assert(loadfile(file))(...)
        change(module)
        return module
    end
end

--- KOReader cannot open saved articles itself: it would close the book or the screen
--- they were tapped on. So this is here, and not in articles.lua.
local function open_articles(reader)
    if reader.readingmode then return end
    reader.readingmode = true
    local function ours(file)
        if type(file) ~= "string" or not file:lower():find("%.webarticle$") or lfs.attributes(file, "mode") ~= "file" then return end
        if not article("open", file) then
            UIManager:show(require("ui/widget/infomessage"):new{ text = _("This saved article can't be opened.") })
        end
        return true
    end
    for __, name in ipairs{ "showReader", "switchDocument" } do
        local original = reader[name]
        reader[name] = function(self, file, ...)
            if not ours(file) then return original(self, file, ...) end
        end
    end
end

local browser_registered
local function register_browser()
    if browser_registered then return end
    local ok, actions = pcall(require, "features/sui_quickactions")
    if not ok or not actions.register then return end
    local id = "readingmode_browser"
    actions.register{
        id = id, label = _("Browser"), icon = HERE .. "/browser.svg", kind = "dialog",
        execute = function()
            local ui = current_ui()
            if ui and ui.webbrowser then ui.webbrowser:onShowWebBrowser() end
        end,
    }
    browser_registered = true
    UIManager:nextTick(function()
        if G_reader_settings:isTrue("readingmode_browser_placed") then return end
        local config = require("infra/sui_config")
        local tabs = config.loadTabConfig()
        -- Only migrate the original six-button layout. Respect customized bars.
        if table.concat(tabs, ",") == "home,sui_settings,homescreen,history,quickshare,power" then
            tabs[2] = id
            config.saveTabConfig(tabs)
            local plugin = require("infra/sui_core").getLivePlugin()
            if plugin then plugin:_scheduleRebuild() end
        end
        G_reader_settings:saveSetting("readingmode_browser_placed", true)
    end)
end

function ReadingMode:init()
    local ok, err = pcall(register_browser)
    if not ok then logger.warn("readingmode: browser button", err) end
    self.ui.menu:registerToMainMenu(self)
    improve_viewer()
    article("start", { show = SHOW, ui = current_ui, save_place = save_place })
    when_loaded("apps/reader/readerui", open_articles)
    -- All plugins are loaded by now; this is the browser's own module.
    local http = package.loaded["webbrowser_http"]
    if not http or http.readingmode then return end
    http.readingmode = true
    local original = http.request
    http.request = function(reqt, body)
        if type(reqt) == "table" and type(reqt.url) == "string" and reqt.sink
            and reqt.url:sub(1, #GATEWAY) == GATEWAY and reqt.url:match("^https?://", #GATEWAY + 1) then
            return readable(original, reqt)
        end
        return original(reqt, body)
    end
end

function ReadingMode:addToMainMenu(menu_items)
    local function choice(which, mode, current)
        return {
            text = NAMES[mode],
            radio = true,
            checked_func = function() return current() == mode end,
            enabled_func = function() return which == "default" or mode ~= default_mode() end,
            callback = function() G_reader_settings:saveSetting("readingmode_" .. which, mode) end,
        }
    end
    local defaults, fallbacks = {}, {}
    for __, mode in ipairs(MODES) do
        table.insert(defaults, choice("default", mode, default_mode))
        table.insert(fallbacks, choice("fallback", mode, fallback_mode))
    end
    table.insert(fallbacks, choice("fallback", "none", fallback_mode))
    local function layout_menu(text, name, choices)
        local items = {}
        for __, choice in ipairs(choices) do
            table.insert(items, {
                text = choice[1],
                radio = true,
                checked_func = function() return layout(name, choices) == choice[2] end,
                callback = function() G_reader_settings:saveSetting("readingmode_" .. name, choice[2]) end,
            })
        end
        return {
            text_func = function() return text .. select(2, layout(name, choices)) end,
            sub_item_table = items,
        }
    end
    menu_items.readingmode = {
        text = _("Reading mode"),
        sorting_hint = "setting",
        sub_item_table = {
            {
                text_func = function() return _("Default mode: ") .. NAMES[default_mode()] end,
                sub_item_table = defaults,
            },
            {
                text_func = function() return _("Fallback: ") .. NAMES[fallback_mode()] end,
                help_text = _("Used when the default mode cannot make a page readable."),
                sub_item_table = fallbacks,
                separator = true,
            },
            {
                text = _("Show images"),
                help_text = _("Text appears first. Pictures load in the background and can move text to later pages."),
                checked_func = images,
                callback = function()
                    G_reader_settings:saveSetting("readingmode_images", not images())
                    if not images() then cancel() end
                end,
            },
            layout_menu(_("Font: "), "font", FONTS),
            layout_menu(_("Margins: "), "margin", MARGINS),
            layout_menu(_("Text size: "), "size", SIZES),
            layout_menu(_("Line spacing: "), "spacing", SPACING),
        },
    }
    local saved_articles = article("menu")
    if saved_articles then table.insert(menu_items.readingmode.sub_item_table, 4, saved_articles) end
end

return ReadingMode
