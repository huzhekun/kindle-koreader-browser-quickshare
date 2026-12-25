--[[
Saved articles: every web page that was read is kept as one ".webarticle" file
(see articledocument.lua) and put in KOReader's reading history. Whatever lists
books then lists it too: History, SimpleUI's Home, other home screens.

main.lua loads this file and does without it when that fails. It gives us
host = {
    show = folder the page viewer loads pictures from,
    ui() = the open book or the file browser,
    save_place(view) = saves the reading place now,
}
and calls the functions of M. A "view" is the browser's page viewer; ours are its fields
    readingmode_url      the address the page is filed under
    readingmode_from     the address that was asked for, when that is another one
    readingmode_article  the file, once it is saved
]]
local DataStorage = require("datastorage")
local DocSettings = require("docsettings")
local LuaSettings = require("luasettings")
local ReadHistory = require("readhistory")
local UIManager = require("ui/uimanager")
local datetime = require("datetime")
local ffi = require("ffi")
local ffiutil = require("ffi/util")
local lfs = require("libs/libkoreader-lfs")
local logger = require("logger")
local util = require("util")
local _ = require("gettext")
local N_, T = _.ngettext, ffiutil.template

local HERE = debug.getinfo(1, "S").source:match("^@(.*)/") or "plugins/readingmode.koplugin"
local Article = dofile(HERE .. "/articledocument.lua")

local ENDING = "webarticle"
local CHOICES, DEFAULT = { 10, 30, 50, 100 }, 30 -- how many articles are kept
local RESERVE = 100 * 1024 * 1024 -- stays free on the disk; else only text is saved
local TYPICAL = 3 * 1024 * 1024 -- guessed size of an article with pictures
local LARGE = 4 * 1024 * 1024 -- with more pictures than this, the text is shown first

local DIR = (ffiutil.realpath(DataStorage:getFullDataDir()) or DataStorage:getFullDataDir()) .. "/articles"
-- address -> { name = file, time = last opened, from = { other addresses that led there } }
local index = LuaSettings:open(DataStorage:getSettingsDir() .. "/readingmode_articles.lua")

local host
local M = {}

local function keep() return G_reader_settings:readSetting("readingmode_articles") or DEFAULT end
local function path(entry) return DIR .. "/" .. entry.name end
local function exists(file) return lfs.attributes(file, "mode") == "file" end
local function browser() local ui = host.ui() return ui and ui.webbrowser end

function M.is_article(file) return type(file) == "string" and file:lower():sub(-#ENDING - 1) == "." .. ENDING end

local TRACKING = { fbclid = true, gclid = true, dclid = true, msclkid = true, igshid = true, mc_cid = true, mc_eid = true }

--- One address for the many copies of a link. Drops only what never changes the page:
--- better to save an article twice than to show one for another.
function M.address(url)
    if not url:match("#[!/]") then url = url:gsub("#.*", "") end -- "#/a" and "#!a" can be pages of their own
    url = url:gsub("^%a+://[^/?#]+", string.lower):gsub("^(%a+://[^/?#]+)$", "%1/")
    local base, query, rest = url:match("^([^?#]*)%?([^#]*)(.*)$")
    if not base then return url end
    local kept = {}
    for part in query:gmatch("[^&]+") do
        local name = part:match("^[^=]*"):lower()
        if not name:match("^utm_") and not TRACKING[name] then table.insert(kept, part) end
    end
    return base .. (#kept > 0 and "?" .. table.concat(kept, "&") or "") .. rest
end

--- The index entry and address of a saved article. With `any`, also by an address that was redirected there.
local function find(url, any)
    url = M.address(url)
    local entry = index:readSetting(url)
    if not entry and any then
        for address, e in pairs(index.data) do
            if e.from and e.from[url] then url, entry = address, e break end
        end
    end
    if entry and exists(path(entry)) then return entry, url end
end

--- Files, but not folders or anything else, in the articles folder.
local function list()
    local names = {}
    if lfs.attributes(DIR, "mode") == "directory" then
        for name in lfs.dir(DIR) do names[name] = true end
    end
    return names
end

-- Saving: one file at a time, in a process of its own, because megabytes take seconds.

local saving -- { pid, request } of the process that runs
local waiting = {} -- requests by file; a newer one replaces an older one
local save_next

pcall(ffi.cdef, "int nice(int);")
pcall(ffi.cdef, "int setpriority(int, unsigned int, int);")

--- (Re)makes the card for lists. KOReader would do so itself, but only once a list shows it.
local function make_cover(file, again)
    local ok, BookInfoManager = pcall(require, "bookinfomanager")
    if not ok then return end
    if again then BookInfoManager:deleteBookInfo(file) end
    local info = BookInfoManager:getBookInfo(file, false)
    if info and info.has_cover then return end
    BookInfoManager:extractInBackground{ { filepath = file, cover_specs = { max_cover_w = 600, max_cover_h = 900 } } }
    -- It competes with page turns. 0: a process, by its number.
    local pids = BookInfoManager.subprocesses_pids
    if pids and pids[#pids] then pcall(function() ffi.C.setpriority(0, pids[#pids], 19) end) end
end

local function save_done()
    if not saving then return end
    if not ffiutil.isSubProcessDone(saving.pid) then
        UIManager:scheduleIn(0.5, save_done)
        return
    end
    local request = saving.request
    saving = nil
    if exists(request.file) then
        local meta = Article.read(request.file, true)
        logger.info("readingmode: saved", request.file, "with", #meta.pictures, "of", #request.pictures, "pictures")
        make_cover(request.file, true)
    end
    save_next()
end

save_next = function()
    local file, request = next(waiting)
    if saving or not file then return end
    waiting[file] = nil
    local pid = ffiutil.runInSubProcess(function()
        pcall(function() ffi.C.nice(19) end)
        local size = #request.text
        for __, p in ipairs(request.pictures) do size = size + p.size end
        local free = util.diskUsage(DIR).available
        if free and free > size + RESERVE and Article.write(file, request.meta, request.text, host.show, request.pictures, true) then return end
        if request.changed then Article.write(file, request.meta, request.text, nil, nil, true) end
    end)
    if pid then
        saving = { pid = pid, request = request }
        UIManager:scheduleIn(0.5, save_done)
    else
        logger.warn("readingmode: no process to save", file)
    end
end

--- Drops a save of `file` that waits or runs.
local function stop_saving(file)
    waiting[file] = nil
    if not saving or saving.request.file ~= file then return end
    ffiutil.terminateSubProcess(saving.pid)
    ffiutil.isSubProcessDone(saving.pid, true)
    saving = nil
    UIManager:unschedule(save_done)
    os.remove(file .. ".part")
    save_next()
end

--- The pictures the page has now.
local function pictures_of(view)
    local pictures, seen = {}, {}
    local html = view.readingmode_rest or view.scroll_widget and view.scroll_widget.html_body or ""
    for name in html:gmatch('<img [^>]*src="(%x+%.img)"') do
        local size = lfs.attributes(host.show .. "/" .. name, "size")
        if size and not seen[name] then
            seen[name] = true
            table.insert(pictures, { name = name, size = size })
        end
    end
    return pictures
end

--- Saves the page again when it has more pictures than its file, or another text.
local function save_again(view, changed)
    local pictures = pictures_of(view)
    if not changed and #pictures <= view.readingmode_pictures then return end
    view.readingmode_pictures = #pictures
    local file = view.readingmode_article
    waiting[file] = { file = file, meta = view.readingmode_meta, text = view.markdown, pictures = pictures, changed = changed }
    save_next()
    return true
end

-- Removing

--- Removes articles completely: file, place, cover, collections and history.
local function remove(files)
    if #files == 0 then return end
    local gone
    local ok, BookInfoManager = pcall(require, "bookinfomanager")
    for __, file in ipairs(files) do
        stop_saving(file)
        DocSettings:open(file):purge()
        os.remove(file)
        require("ui/widget/booklist").resetBookInfoCache(file)
        require("readcollection"):removeItem(file)
        if ok then BookInfoManager:deleteBookInfo(file) end
        for url, entry in pairs(index.data) do
            if path(entry) == file then index:delSetting(url) end
        end
        local i = ReadHistory:getIndexByFile(file)
        if i then
            ReadHistory:removeItem(ReadHistory.hist[i], i, true)
            gone = true
        end
    end
    if gone then ReadHistory:_flush() end
    index:flush()
end

local function on_screen(file)
    for __, window in ipairs(UIManager._window_stack) do
        if window.widget.readingmode_article == file then return true end
    end
end

--- The articles beyond the newest `number`, oldest last. The one on screen and those in a
--- collection (favorites) stay; the latter do not count.
local function too_many(number)
    local ReadCollection = require("readcollection")
    local all, count = {}, 0
    for __, entry in pairs(index.data) do
        if not ReadCollection:isFileInCollections(path(entry), true) then
            if on_screen(path(entry)) then count = count + 1 else table.insert(all, entry) end
        end
    end
    table.sort(all, function(a, b) return a.time > b.time end)
    local files = {}
    for i = math.max(number - count, 0) + 1, #all do table.insert(files, path(all[i])) end
    return files
end

--- Brings the index in line with the folder, after a crash or when files were copied or deleted.
--- Returns the files that are missing.
local function check_index()
    local names, missing = list(), {}
    for __, entry in pairs(index.data) do
        if not names[entry.name] then table.insert(missing, path(entry)) end
        names[entry.name] = nil
    end
    for name in pairs(names) do
        if name:match("%.part$") then
            if not saving or saving.request.file .. ".part" ~= DIR .. "/" .. name then os.remove(DIR .. "/" .. name) end
        elseif M.is_article(name) then
            local meta = Article.read(DIR .. "/" .. name, true)
            if meta and meta.url and not index:readSetting(meta.url) then
                index:saveSetting(meta.url, { name = name, time = meta.saved or lfs.attributes(DIR .. "/" .. name, "modification") })
            end
        end
    end
    return missing
end

--- Cleans up and drops the oldest articles.
local function tidy()
    remove(check_index())
    remove(too_many(keep()))
    index:flush()
end

-- Showing

local function new_name(title, site)
    title = util.fixUtf8(title:sub(1, 90), ""):gsub('[\\/:*?"<>|%c]', "_"):gsub("[%s.]+$", "")
    local base, number = title .. " (" .. site .. ")", 1
    local name = base .. "." .. ENDING
    -- Also not one whose reading place is still there.
    while lfs.attributes(DIR .. "/" .. name) or DocSettings:hasSidecarFile(DIR .. "/" .. name) do
        number = number + 1
        name = base .. " " .. number .. "." .. ENDING
    end
    return name
end

--- Saves a page that has just appeared. Its text at once, the pictures when they are there.
local function save(view)
    local url, text = view.readingmode_url, view.markdown
    local title = text:match("^Title: ([^\n]+)") or text:match("^%s*#%s+([^\n]+)") or url:gsub("^https?://", "")
    local site = url:match("^https?://([^/?#]+)"):gsub("^.*@", ""):gsub(":%d+$", ""):gsub("^www%.", "")
    local meta = { url = url, title = title:gsub("[*_`]", ""):gsub("%c", " "), site = site, saved = os.time() }
    local entry = find(url)
    if entry then
        local old = Article.read(path(entry))
        local same = old and old.whole and old.text == text
        if same then meta.title, meta.saved = old.title or meta.title, old.saved or meta.saved end
        view.readingmode_article, view.readingmode_meta = path(entry), meta
        view.readingmode_pictures = same and #old.pictures or 0
        return entry, save_again(view, not same)
    end
    lfs.mkdir(DIR)
    local lost = index:readSetting(url) -- its file was deleted elsewhere, but its place may still be there
    entry = { name = lost and lost.name or new_name(meta.title, site) }
    if not Article.write(path(entry), meta, text) then
        logger.warn("readingmode: could not save", path(entry))
        return
    end
    view.readingmode_article, view.readingmode_meta, view.readingmode_pictures = path(entry), meta, 0
    return entry, save_again(view)
end

--- The page is on the screen: now it has been read.
local function shown(view)
    local url = view.readingmode_url
    local entry, busy
    if view.readingmode_article then
        entry = find(url) or { name = view.readingmode_article:match("[^/]+$") }
        busy = save_again(view)
    else
        entry, busy = save(view)
        if not entry then return end
        -- Going back to this page in the browser shows the saved copy.
        local web = browser()
        local page = web and web.current_page
        if page and page.markdown == view.markdown then
            page.readingmode_article, page.readingmode_meta = view.readingmode_article, view.readingmode_meta
        end
    end
    entry.time = os.time()
    if view.readingmode_from then
        entry.from = entry.from or {}
        entry.from[view.readingmode_from] = true
    end
    index:saveSetting(url, entry)
    host.save_place(view)
    ReadHistory:addItem(view.readingmode_article)
    tidy() -- writes the index
    if not busy and not view.readingmode_loading then make_cover(view.readingmode_article) end
end

--- A page viewer was made for `page` (the browser's table); it is painted next.
function M.opened(view, page)
    local meta = page and page.readingmode_article and Article.read(page.readingmode_article, true)
    if meta then
        view.readingmode_article, view.readingmode_meta = page.readingmode_article, page.readingmode_meta
        view.readingmode_pictures, view.readingmode_unpack = #meta.pictures, page.readingmode_unpack
    end
    view.readingmode_shown = function()
        view.readingmode_shown = nil
        shown(view)
    end
    UIManager:tickAfterNext(function()
        if view.readingmode_shown then UIManager:scheduleIn(0.2, view.readingmode_shown) end
    end)
end

--- The pictures have just been put in the page, or there are none to put there.
function M.swapped(view)
    if not view.readingmode_article then return end -- `shown` does it
    UIManager:tickAfterNext(function() -- after they are painted
        if not save_again(view) and not view.readingmode_loading and not saving then make_cover(view.readingmode_article) end
    end)
end

--- Whether pictures are being read to save them.
function M.busy() return saving ~= nil end

--- Runs in the process that gets the pictures: first those that are in the file.
function M.unpack(view)
    local file = view.readingmode_unpack and view.readingmode_article
    local meta = file and Article.read(file, true)
    if meta then Article.unpack(file, meta, host.show) end
end

--- Where the reader left a saved article: { page, pages }, or nil.
function M.place(url)
    local entry = index:readSetting(M.address(url))
    return entry and DocSettings:open(path(entry)):readSetting("readingmode_place")
end

--- Keeps the place with the article, like a book's. False when the page is not saved.
function M.save_place(view, page, pages)
    local file = view.readingmode_article
    if not file or not exists(file) then return false end
    local settings = DocSettings:open(file)
    local old = settings:readSetting("readingmode_place")
    if old and old.page == page and old.pages == pages then return true end
    settings:saveSetting("readingmode_place", { page = page, pages = pages })
    -- What lists of books show. At 100% SimpleUI would leave it out of Recent.
    settings:saveSetting("doc_pages", pages)
    settings:saveSetting("percent_finished", math.min(page / pages, 0.99))
    settings:saveSetting("doc_props", { title = view.readingmode_meta.title, authors = view.readingmode_meta.site })
    local summary = settings:readSetting("summary") or { status = "reading", modified = os.date("%Y-%m-%d") }
    summary.exclude_from_goals = true -- SimpleUI: does not count as a book
    settings:saveSetting("summary", summary)
    local written = settings:flush()
    require("ui/widget/booklist").resetBookInfoCache(file)
    return written and true or false
end

--- Without SimpleUI's Home there is nothing to do: other lists are built when they open.
local function refresh_home(reopen)
    local Screens = package.loaded["engines/sui_screen_engine"]
    if not Screens then return end
    if reopen and #Screens.visibleScreenIds() == 0 then
        local ui = host.ui()
        if ui._simpleui_plugin then require("infra/sui_router").activate(ui._simpleui_plugin, "homescreen", ui) end
        return
    end
    Screens.markAllStale()
    for __, id in ipairs(Screens.visibleScreenIds()) do
        local screen = Screens.visible(id)
        -- Before the closing page is painted over, so Home is drawn once.
        if screen and screen._refreshImmediate then screen:_refreshImmediate(false) else Screens.refreshScreen(id, false) end
    end
end

--- The viewer has gone: brings what is below up to date, unless another page took its place.
function M.left(view)
    if not view.readingmode_closed then return end
    view.readingmode_closed = nil
    for __, window in ipairs(UIManager._window_stack) do
        if window.widget.readingmode_url then return end
    end
    local ui = host.ui()
    if not ui then return end
    if ui.document then ReadHistory:addItem(ui.document.file) end -- back in the book
    local ok, err = pcall(refresh_home, view.readingmode_reopen_home and not ui.document)
    if not ok then logger.warn("readingmode: Home not refreshed:", err) end
end

--- The viewer closes. main.lua calls `left` at once if the reader closed it, so that Home is drawn once.
function M.closed(view)
    if view.readingmode_shown then UIManager:unschedule(view.readingmode_shown) end
    view.readingmode_shown = nil
    if not view.readingmode_article then return end
    view.readingmode_closed = true
    UIManager:nextTick(M.left, view)
end

local fresh -- true while asking for a download although there is a saved copy

local function download_again(url)
    local web = browser()
    if not web then return end
    fresh = true
    local ok, err = pcall(web.openDirectUrl, web, url)
    fresh = nil
    if not ok then error(err, 0) end
end

--- What a book does when it is closed: SimpleUI goes to Home, also when that was not open.
local function closes_to_home()
    local Screens, Config = package.loaded["engines/sui_screen_engine"], package.loaded["infra/sui_config"]
    if not Screens or #Screens.visibleScreenIds() > 0 or host.ui().document then return false end
    return Config and Config.getBookCloseTarget() == Config.BOOK_CLOSE_TARGET.HOMESCREEN
        and G_reader_settings:readSetting("start_with") == "homescreen_simpleui"
end

local function open_file(file, context)
    local meta = Article.read(file)
    if not meta then return false end
    local ui = host.ui()
    local web = ui and ui.webbrowser
    if not web then
        UIManager:show(require("ui/widget/infomessage"):new{ text = _("The Web Browser plugin is needed to open this article.") })
        return true
    end
    local url = meta.url
    for address, entry in pairs(index.data) do
        if path(entry) == file then url = url or address end
    end
    if not meta.whole or not url or not url:match("^https?://[^/]") then
        UIManager:show(require("ui/widget/confirmbox"):new{
            text = _("This saved article is damaged.") .. "\n\n" .. file:match("[^/]+$"),
            ok_text = url and _("Download again") or _("Remove"),
            ok_callback = function() if url then download_again(url) else remove{ file } end end,
        })
        return true
    end
    local size = 0
    for __, p in ipairs(meta.pictures) do size = size + p.size end
    if size > 0 and G_reader_settings:nilOrTrue("readingmode_images") then
        lfs.mkdir(host.show)
        if not saving then -- in memory, so only this article's
            local ours = {}
            for __, p in ipairs(meta.pictures) do ours[p.name] = true end
            for name in lfs.dir(host.show) do
                if name:match("^%x+%.img$") and not ours[name] then os.remove(host.show .. "/" .. name) end
            end
        end
        if size <= LARGE then Article.unpack(file, meta, host.show) end
    end
    if not web.markdown_viewer then web.history, web.current_page = {}, nil end
    local reopen = closes_to_home()
    web:showMarkdownPage({
        title = meta.title or url, source_url = url, markdown = meta.text, source_context = context or "article",
        readingmode_article = file, readingmode_unpack = size > LARGE, readingmode_meta = { url = url, title = meta.title or url, site = meta.site or "", saved = meta.saved or os.time() },
    }, web.markdown_viewer ~= nil, true)
    web.markdown_viewer.readingmode_reopen_home = reopen
    return true
end

--- Opens a saved article where it was left, without network. False when there is no such file.
function M.open(file) return open_file(file) end

--- Shows the saved copy of a link, if there is one. True when it did.
local function open_saved(web, url)
    if type(url) ~= "string" or not url:match("^https?://[^/]") or not web:isMarkdownRender() then return end
    local ok, online = pcall(function() return require("ui/network/manager"):isConnected() end)
    online = ok and online
    -- Addresses like "/latest" lead to another article each time, so ask again if possible.
    -- The front page of a site is new every time.
    local entry, address = find(url, not online)
    if not entry or online and address:match("^https?://[^/]+/$") then return end
    local viewer = web.markdown_viewer
    if not (viewer and on_screen(path(entry)) and viewer.readingmode_article == path(entry)) then
        local context
        if web.results_menu then -- as the browser does; Back opens it again
            UIManager:close(web.results_menu)
            web.results_menu, context = nil, "search"
        end
        open_file(path(entry), context)
    end
    local visits = web:getWebsiteHistoryEntries()
    if not (visits[1] and visits[1].url == url) then
        web:recordWebsiteVisit(url, web.current_page and web.current_page.title or url, { source = "saved", action = "open" })
    end
    local saved = Article.read(path(entry), true).saved
    UIManager:show(require("ui/widget/notification"):new{
        text = saved and T(_("Saved copy from %1"), datetime.secondsToDate(saved)) or _("Saved copy"),
    })
    return true
end

--- Links that have a saved copy open it, whatever part of the browser they come from.
local function hook_browser()
    local web = browser()
    local Browser = web and getmetatable(web)
    Browser = Browser and Browser.__index
    if type(Browser) ~= "table" or Browser.readingmode_articles then return end
    Browser.readingmode_articles = true
    local opening
    for __, name in ipairs{ "openDirectUrl", "openResult", "openBookmarkEntry", "onLinkTapped" } do
        local original = Browser[name]
        Browser[name] = function(self, ...)
            local before = opening
            opening = not fresh
            local ok, result = pcall(original, self, ...)
            opening = before
            if not ok then error(result, 0) end
            return result
        end
    end
    local reachable = Browser.runWhenReachable
    Browser.runWhenReachable = function(self, url, action)
        if opening then
            opening = false -- not for what `action` does
            local ok, done = pcall(open_saved, self, url)
            if not ok then logger.warn("readingmode: saved copy not shown:", done) end
            if ok and done then return end
        end
        return reachable(self, url, action)
    end
end

--- The page's menu.
function M.page_menu(view)
    local ButtonDialog = require("ui/widget/buttondialog")
    local meta = view.readingmode_article and view.readingmode_meta
    local dialog
    local function button(text, action)
        return { { text = text, callback = function() UIManager:close(dialog) action() end } }
    end
    local buttons = { button(_("Get a fresh copy"), function() download_again(view.readingmode_url) end) }
    if meta then
        table.insert(buttons, button(_("Remove saved copy"), function()
            UIManager:show(require("ui/widget/confirmbox"):new{
                text = _("Close this article and remove its saved copy?"),
                ok_text = _("Remove"),
                ok_callback = function()
                    local file = view.readingmode_article
                    view:onClose()
                    remove{ file }
                end,
            })
        end))
    end
    dialog = ButtonDialog:new{
        title = meta and T(_("%1\nSaved copy from %2"), meta.title, datetime.secondsToDateTime(meta.saved)) or _("This page is not saved."),
        title_align = "center",
        buttons = buttons,
    }
    UIManager:show(dialog)
end

-- Settings

--- How many articles are saved, their size, and the free space.
local function usage()
    local count, size = 0, 0
    for name in pairs(list()) do
        if M.is_article(name) then count, size = count + 1, size + (lfs.attributes(DIR .. "/" .. name, "size") or 0) end
    end
    return count, size, util.diskUsage(DataStorage:getFullDataDir()).available
end

--- Sets how many are kept. Asks before anything is removed or the disk could fill up.
local function choose(number, done)
    local count, size, free = usage()
    if count > 0 then tidy() end
    local files = too_many(number)
    local expected = number * math.max(count > 0 and size / count or 0, TYPICAL)
    local question
    if #files > 0 then
        question = T(N_("Remove the article read longest ago?", "Remove the %1 articles read longest ago?", #files), #files)
            .. "\n\n" .. _("Articles in favorites or another collection stay.")
    elseif number > keep() and free and expected - size > free - RESERVE then
        question = T(_("%1 articles could take about %2, and %3 is free.\n\nWhen space runs low, articles are saved without pictures."),
            number, util.getFriendlySize(expected), util.getFriendlySize(free))
    end
    local function set()
        G_reader_settings:saveSetting("readingmode_articles", number)
        remove(files)
        if done then done() end
    end
    if not question then return set() end
    UIManager:show(require("ui/widget/confirmbox"):new{
        text = question,
        ok_text = #files > 0 and _("Remove") or T(_("Keep %1"), number),
        ok_callback = set,
    })
end

local function remove_all(done)
    local files = {}
    for name in pairs(list()) do if M.is_article(name) then table.insert(files, DIR .. "/" .. name) end end
    if #files == 0 then return end
    UIManager:show(require("ui/widget/confirmbox"):new{
        text = T(N_("Remove the saved article?", "Remove all %1 saved articles?", #files), #files)
            .. "\n\n" .. _("They also disappear from History and Home, with their reading places. Favorites are removed too."),
        ok_text = _("Remove all"),
        ok_callback = function()
            remove(files)
            tidy()
            if done then done() end
        end,
    })
end

function M.menu()
    return {
        text_func = function() return T(_("Saved articles: %1"), keep()) end,
        help_text = _("Articles you read are kept with their pictures and open without Wi-Fi. When there are more than this, the one read longest ago is removed. Articles in favorites or another collection stay and do not count."),
        sub_item_table_func = function()
            local items = {}
            local text, count
            local function count_again()
                local size, free
                count, size, free = usage()
                text = T(N_("Now: 1 article, %2", "Now: %1 articles, %2", count), count, util.getFriendlySize(size))
                    .. (free and "\n" .. T(_("Free space: %1"), util.getFriendlySize(free)) or "")
            end
            count_again()
            local function updated(menu)
                return function()
                    count_again()
                    if menu then menu:updateItems() end
                end
            end
            for i, number in ipairs(CHOICES) do
                items[i] = {
                    text = number == DEFAULT and T(_("%1 (default)"), number) or tostring(number),
                    radio = true,
                    checked_func = function() return keep() == number end,
                    callback = function(menu) choose(number, updated(menu)) end,
                }
            end
            items[#items].separator = true
            table.insert(items, { text_func = function() return (text:gsub("\n", " · ")) end, enabled_func = function() return false end })
            table.insert(items, {
                text = _("Remove all saved articles"),
                enabled_func = function() return count > 0 end,
                keep_menu_open = true,
                callback = function(menu) remove_all(updated(menu)) end,
            })
            return items
        end,
    }
end

-- "Last book" (start-up, sleep screen, menu) stays a book: at start-up KOReader opens it before our plugin is there.
local function keep_last_book()
    if not M.is_article(G_reader_settings:readSetting("lastfile")) then return end
    local book
    for __, item in ipairs(ReadHistory.hist) do
        if item.select_enabled and not M.is_article(item.file) then book = item.file break end
    end
    G_reader_settings:saveSetting("lastfile", book)
end

function M.start(functions)
    host = functions
    if next(index.data) == nil then check_index() end -- lost: else a link would be saved twice
    UIManager:nextTick(hook_browser) -- the browser is loaded by then
    if M.started then return end
    M.started = true
    -- `order` makes KOReader call us instead of its reader, over an open book.
    Article.order = 100
    Article.enabled_func = M.is_article
    Article.callback = M.open
    require("document/documentregistry"):addProvider(ENDING, "application/x-webarticle", Article, 100)
    local ensure = ReadHistory.ensureLastFile
    ReadHistory.ensureLastFile = function(self, ...)
        ensure(self, ...)
        keep_last_book()
    end
    keep_last_book()
end

return M
