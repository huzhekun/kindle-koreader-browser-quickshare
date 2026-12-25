--[[
Saved articles: every web page that was read is kept as one ".webarticle" file
(see articledocument.lua) and put in KOReader's reading history. Whatever lists
books then lists it too: History, SimpleUI's Home, other home screens.

Articles to read later are kept in the same way, but are in the To Be Read collection
(toberead.lua) and not yet in History. later.lua gets them; until then their file has an
address and no text, and its card says whether that is still going to happen.

main.lua loads this file and does without it when that fails. It gives us
host = {
    show = folder the page viewer loads pictures from,
    ui() = the open book or the file browser,
    save_place(view) = saves the reading place now,
    explain(why) = that reason in plain words, whether trying again can help, whether it is
        useless, and whether the website refused,
    later, connected(), loading(), fetch(address, folder) = for later.lua, see there
}
and calls the functions of M. A "view" is the browser's page viewer; ours are its fields
    readingmode_url      the address the page is filed under
    readingmode_from     the address that was asked for, when that is another one
    readingmode_article  the file, once it is saved
    readingmode_save_failed  it could not be saved; M.save_retry tries again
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
local toberead = dofile(HERE .. "/toberead.lua")
local later = dofile(HERE .. "/later.lua")

local ENDING = "webarticle"
local CHOICES, DEFAULT = { 10, 30, 50, 100 }, 30 -- how many articles are kept
local RESERVE = 100 * 1024 * 1024 -- stays free on the disk; else only text is saved
local TYPICAL = 3 * 1024 * 1024 -- guessed size of an article with pictures
local LARGE = 4 * 1024 * 1024 -- with more pictures than this, the text is shown first

local DIR = (ffiutil.realpath(DataStorage:getFullDataDir()) or DataStorage:getFullDataDir()) .. "/articles"
-- address -> { name = file, time = last opened, from = { other addresses that led there } }
-- and, for articles to read later, what later.lua needs and
--     unread = has not been opened yet, see `sync_unread`
--     unlisted = explicitly removed from To Be Read while still unread
--     was = its file's name before, while it is being given another one
local INDEX = DataStorage:getSettingsDir() .. "/readingmode_articles.lua"
local index = LuaSettings:open(INDEX)

local host
local M = {}

local function keep() return G_reader_settings:readSetting("readingmode_articles") or DEFAULT end
local function path(entry) return DIR .. "/" .. entry.name end
local function exists(file) return lfs.attributes(file, "mode") == "file" end
local function site_of(url) return (url:match("^https?://([^/?#]+)"):gsub("^.*@", ""):gsub(":%d+$", ""):gsub("^www%.", "")) end
local function browser() local ui = host.ui() return ui and ui.webbrowser end

--- For what runs later by itself: an error there would end KOReader.
local function safely(f, ...)
    local ok, err = pcall(f, ...)
    if not ok then logger.warn("readingmode: saved articles:", err) end
    return ok
end

--- A long title or address would push the buttons of a dialog off the screen.
local function shorten(text)
    if #text <= 160 then return text end
    return util.fixUtf8(text:sub(1, 160), "") .. "…"
end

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

--- The address in the head of an article's file. Nil without a file, or when it is damaged.
local function address_in(file)
    local meta = Article.read(file, true)
    return meta and meta.url and M.address(meta.url)
end

local function belongs_to(file, url)
    return file ~= nil and url ~= nil and address_in(file) == url
end

--- The index entry and address of a saved article. With `any`, also by an address that was redirected there.
--- Not when its file is of another page: a name can be used again.
local function find(url, any)
    url = M.address(url)
    local entry = index:readSetting(url)
    if not entry and any then
        for address, e in pairs(index.data) do
            if e.from and e.from[url] then url, entry = address, e break end
        end
    end
    if entry and exists(path(entry)) and (entry.pending or address_in(path(entry)) == url) then return entry, url end
end

--- LuaSettings can truncate the live index on a full disk or a power cut. Its backup
--- can be older than several downloads. Replace only with a readable, complete file.
function index:flush()
    local part = INDEX .. ".part"
    os.remove(part)
    local next_index = LuaSettings:open(part)
    next_index.data = self.data
    next_index:flush()
    local ok, all = pcall(dofile, part)
    if ok and type(all) == "table" and os.rename(part, INDEX) then
        pcall(ffiutil.fsyncDirectory, INDEX)
        return all
    end
    os.remove(part)
    logger.warn("readingmode: could not write the index")
end

--- Also checks the entry for this address before acknowledging a share or moving its file.
local function write_index(url)
    local all = index:flush()
    local there, entry = all and all[url], index:readSetting(url)
    if type(there) == "table" and there.name == entry.name and there.unread == entry.unread
        and there.unlisted == entry.unlisted and there.pending == entry.pending and there.was == entry.was then return true end
    return false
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
local serial = 0
local waiting = {} -- requests by file; a newer one replaces an older one
local save_next

pcall(ffi.cdef, "int nice(int);")
pcall(ffi.cdef, "int setpriority(int, unsigned int, int);")

--- Asks KOReader's store of cards something. False and nothing else when that failed: the store can
--- be locked by the process that makes cards, and an error in a scheduled task would end KOReader.
local function cards(what, ...)
    local ok, BookInfoManager = pcall(require, "bookinfomanager")
    if not ok then return false end
    local done, result = pcall(BookInfoManager[what], BookInfoManager, ...)
    if done then return true, result end
    logger.warn("readingmode: store of cards:", what, result)
    -- KOReader would go on using a connection that was only half opened.
    pcall(BookInfoManager.closeDbConnection, BookInfoManager)
    BookInfoManager.db_conn = nil
    return false
end

--- (Re)makes the card for lists. KOReader would do so itself, but only once a list shows it.
local function make_cover(file, again, failed)
    local ok, BookInfoManager = pcall(require, "bookinfomanager")
    if not ok then return end
    local done, info = true, nil
    if again then done = cards("deleteBookInfo", file) end
    if done then done, info = cards("getBookInfo", file, false) end
    if done and info and info.has_cover then return end
    if done then
        done = cards("extractInBackground", { { filepath = file, cover_specs = { max_cover_w = 600, max_cover_h = 900 } } })
    end
    if not done then
        failed = (failed or 0) + 1
        if failed < 5 then
            UIManager:scheduleIn(2, function() if exists(file) then safely(make_cover, file, again, failed) end end)
        end
        return
    end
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
    request.meta.missing = "pictures"
    safely(function()
        -- A child can outlive KOReader. Only its parent may replace the text copy.
        local meta = Article.read(request.stage, true)
        if meta and meta.whole and #meta.pictures == #request.pictures and belongs_to(request.file, request.meta.url)
            and os.rename(request.stage, request.file) then
            request.meta.missing = nil
            pcall(ffiutil.fsyncDirectory, DIR)
        end
    end)
    os.remove(request.stage)
    os.remove(request.stage .. ".part")
    if request.meta.missing then logger.warn("readingmode: could not save pictures", request.file) end
    if exists(request.file) then safely(make_cover, request.file, true) end
    safely(save_next)
end

save_next = function()
    local file, request = next(waiting)
    if saving or not file then return end
    waiting[file] = nil
    serial = serial + 1
    request.stage = DIR .. "/pictures-" .. ffi.C.getpid() .. "-" .. os.time() .. "-" .. serial .. ".part"
    local ok, pid = pcall(ffiutil.runInSubProcess, function()
        pcall(function() ffi.C.nice(19) end)
        local size = #request.text
        for __, p in ipairs(request.pictures) do size = size + p.size end
        local free = util.diskUsage(DIR).available
        if free and free > size + RESERVE then Article.write(request.stage, request.meta, request.text, host.show, request.pictures) end
    end)
    if ok and pid then
        saving = { pid = pid, request = request }
        UIManager:scheduleIn(0.5, save_done)
    else
        request.meta.missing = "pictures"
        logger.warn("readingmode: no process to save", file)
        save_next()
    end
end

--- Drops a save of `file` that waits or runs.
local function stop_saving(file)
    waiting[file] = nil
    if not saving or saving.request.file ~= file then return end
    ffiutil.terminateSubProcess(saving.pid)
    ffiutil.isSubProcessDone(saving.pid, true)
    os.remove(saving.request.stage)
    os.remove(saving.request.stage .. ".part")
    saving = nil
    UIManager:unschedule(save_done)
    save_next()
end

--- The pictures in `html` that are in the folder `dir`.
local function pictures_in(html, dir)
    local pictures, seen = {}, {}
    for name in html:gmatch('<img [^>]*src="(%x+%.img)"') do
        local size = lfs.attributes(dir .. "/" .. name, "size")
        if size and not seen[name] then
            seen[name] = true
            table.insert(pictures, { name = name, size = size })
        end
    end
    return pictures
end

--- The pictures the page has now.
local function pictures_of(view)
    return pictures_in(view.readingmode_rest or view.scroll_widget and view.scroll_widget.html_body or "", host.show)
end

--- Saves the page again when it has more pictures than its file.
local function save_again(view)
    if not belongs_to(view.readingmode_article, view.readingmode_url) then return end
    local pictures = pictures_of(view)
    if #pictures <= view.readingmode_pictures then return end
    view.readingmode_pictures = #pictures
    local file = view.readingmode_article
    waiting[file] = { file = file, meta = view.readingmode_meta, text = view.markdown, pictures = pictures }
    save_next()
    return true
end

-- Removing

--- The settings of a file have changed: what lists of books remember of them is old.
local function forget_info(file)
    require("ui/widget/booklist").resetBookInfoCache(file)
    -- SimpleUI goes by the time of the file, which on this disk is the same for two seconds.
    local Books = package.loaded["modules/sui_module_books_shared"]
    if Books and Books.invalidateSidecarCache then pcall(Books.invalidateSidecarCache, file) end
end

--- Removes articles completely: file, place, cover, collections and history. False when a file
--- could not be deleted; then all of that stays too.
local function remove(files)
    if #files == 0 then return true end
    local all, read = true, false
    for __, file in ipairs(files) do
        stop_saving(file)
        later.stop(file)
        local settings = DocSettings:open(file) -- looks for its folders, so before the file is gone
        os.remove(file)
        if exists(file) then
            logger.warn("readingmode: could not delete", file)
            all = false
        else
            settings:purge()
            forget_info(file)
            require("readcollection"):removeItem(file)
            cards("deleteBookInfo", file)
            for url, entry in pairs(index.data) do
                if path(entry) == file then index:delSetting(url) end
            end
            local i = ReadHistory:getIndexByFile(file)
            if i then
                ReadHistory:removeItem(ReadHistory.hist[i], i, true)
                read = true
            end
        end
    end
    if read then ReadHistory:_flush() end
    index:flush()
    return all
end

local function on_screen(file)
    for __, window in ipairs(UIManager._window_stack) do
        if window.widget.readingmode_article == file then return true end
    end
end

--- Reconciles explicit collection edits while preserving unread articles when their cards
--- are missing. A pending link removed via the collection stays on disk for manual opening.
local function sync_unread()
    local changed, removed = false, toberead.take_removals()
    for __, entry in pairs(index.data) do
        local file = path(entry)
        if toberead.has(file) then
            if not entry.unread or entry.unlisted then entry.unread, entry.unlisted, changed = true, nil, true end
        elseif entry.unread and removed[file] then
            later.stop(file)
            entry.unlisted, entry.wanted, changed = true, nil, true
        end
        if entry.wanted and not exists(file) then
            entry.wanted, changed = nil, true
        end
    end
    if changed then index:flush() end
end

--- The articles beyond the newest `number`, oldest last. The one on screen, unread ones and
--- those in a collection (favorites) stay; only the first counts.
local function too_many(number)
    local ReadCollection = require("readcollection")
    local all, count = {}, 0
    for __, entry in pairs(index.data) do
        if not entry.unread and not entry.pending and not ReadCollection:isFileInCollections(path(entry), true) then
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
    local names, addresses, missing = list(), {}, {}
    for url, entry in pairs(index.data) do
        if names[entry.name] then
            addresses[entry.name] = addresses[entry.name] or {}
            table.insert(addresses[entry.name], url)
        else
            table.insert(missing, path(entry))
        end
    end
    for name, urls in pairs(addresses) do
        -- Two addresses for one file: it belongs to the one in its head. The other's file was removed.
        local left, owner = #urls, #urls > 1 and address_in(DIR .. "/" .. name)
        for __, url in ipairs(urls) do
            if owner and url ~= owner and not index:readSetting(url).pending then
                index:delSetting(url)
                left = left - 1
            end
        end
        if left > 0 then names[name] = nil end
    end
    for name in pairs(names) do
        local file = DIR .. "/" .. name
        if name:match("%.part$") then
            local stage = saving and saving.request.stage
            if not (stage and (stage == file or stage .. ".part" == file)) and not later.writes(file) then os.remove(file) end
        elseif M.is_article(name) then
            local meta = Article.read(file, true)
            local url = meta and meta.url and M.address(meta.url)
            if url and not index:readSetting(url) then
                local pending = meta.pending and true or nil
                index:saveSetting(url, { name = name, pending = pending, wanted = pending, unread = pending or toberead.has(file) or nil,
                    time = meta.saved or lfs.attributes(file, "modification") })
            end
        end
    end
    return missing
end

--- Cleans up and drops the oldest articles.
local function tidy()
    remove(check_index())
    sync_unread()
    remove(too_many(keep()))
    index:flush()
end

-- Showing

local function new_name(title, site)
    -- At most 255 bytes, with a number, the ending and ".part"; a site can be "[::1]".
    title = util.fixUtf8(title:sub(1, 90), ""):gsub("[%s.]+$", "")
    local base, number = util.fixUtf8(title .. " (" .. site:sub(1, 120) .. ")", ""):gsub('[\\/:*?"<>|%c]', "_"), 1
    local name = base .. "." .. ENDING
    -- Also not one whose reading place is still there.
    while lfs.attributes(DIR .. "/" .. name) or DocSettings:hasSidecarFile(DIR .. "/" .. name) do
        number = number + 1
        name = base .. " " .. number .. "." .. ENDING
    end
    return name
end

--- The name for the file of this address: the one it had, if that file was deleted elsewhere
--- (its place may still be there) or is damaged, but not if it is another page's now.
local function name_for(url, title, site)
    local lost = index:readSetting(url)
    local there = lost and address_in(path(lost))
    if lost and (not there or there == url) then return lost.name end
    return new_name(title, site)
end

--- What the head of its file says about a page.
local function describe(url, text)
    local title = text:match("^Title: ([^\n]+)") or text:match("^%s*#%s+([^\n]+)") or url:gsub("^https?://", "")
    return { url = url, title = title:gsub("[*_`]", ""):gsub("%c", " "), site = site_of(url), saved = os.time() }
end

--- Makes a finished article start at the beginning again, because it is to be read later.
--- False when that could not be written.
local function read_again(file)
    local settings = DocSettings:open(file)
    local summary = settings:readSetting("summary")
    if not summary or summary.status ~= "complete" then return true end
    settings:delSetting("readingmode_place")
    settings:saveSetting("percent_finished", 0)
    summary.status = "reading"
    settings:saveSetting("summary", summary)
    settings:flush()
    forget_info(file)
    settings = DocSettings:open(file) -- KOReader does not notice a full disk, so look
    summary = settings:readSetting("summary")
    if summary and summary.status == "reading" and settings:readSetting("percent_finished") == 0 then return true end
    logger.warn("readingmode: could not mark as unread", file)
    return false
end

--- The text of a link to read later is there: files it under the address where it led and
--- gives the file its proper name. Returns the entry to use from now on, which is another
--- one when that article was saved already, or nil when `asked` was not such a link.
local function settle(asked, meta)
    local entry, url = index:readSetting(asked), meta.url
    if not entry or not entry.pending then return end
    if asked ~= url then
        local other = find(url)
        if other and not other.pending then
            local unread, unlisted = other.unread, other.unlisted
            other.unread, other.unlisted = true, nil
            if not write_index(url) then
                other.unread, other.unlisted = unread, unlisted
                return
            end
            other.from = other.from or {}
            other.from[asked] = true
            toberead.add(path(other)) -- before the link goes: one of the two is always there
            if not remove{ path(entry) } then return end -- otherwise the queue would retry this every second
            return other
        end
        local from = other and other.from or entry.from or {}
        if other then remove{ path(other) } end -- the same link in two spellings, both waiting
        entry.from = from
        from[asked] = true
        index:delSetting(asked)
    end
    entry.pending, entry.wanted, entry.why, entry.tries = nil, nil, nil, nil
    local old, before = path(entry), entry.name
    -- If KOReader is stopped before the list knows the new name, `recover` does the rest.
    entry.name, entry.was = new_name(meta.title, meta.site), before
    index:saveSetting(url, entry)
    if write_index(url) and os.rename(old, path(entry)) then
        pcall(ffiutil.fsyncDirectory, DIR)
        toberead.renamed(old, path(entry))
        cards("deleteBookInfo", old)
    else
        entry.name = before
    end
    entry.was = nil
    return entry
end

--- Saves a page that has just appeared. Its text at once, the pictures when they are there.
--- Nil when that failed; then nothing has changed.
local function save(view)
    local url, text = view.readingmode_url, view.markdown
    local meta = describe(url, text)
    -- It may be waiting to be read later, under the address of the link or this one.
    local links, file = {}, nil
    for __, asked in ipairs{ view.readingmode_from or url, url } do
        local entry = index:readSetting(asked)
        if entry and entry.pending then
            later.stop(path(entry))
            table.insert(links, asked)
            file = file or path(entry)
        end
    end
    local entry = find(url)
    local saved = entry and not entry.pending
    local old = saved and Article.read(path(entry))
    local same = old and old.whole and old.text == text
    if same then
        meta.title, meta.saved = old.title or meta.title, old.saved or meta.saved
    else
        lfs.mkdir(DIR)
        entry = saved and entry or { name = name_for(url, meta.title, meta.site) }
        file = not saved and file or path(entry)
        stop_saving(file) -- with the text it had
        -- Over the copy with another text or the empty file of a link, which stays as it is if this fails.
        if not Article.write(file, meta, text) then
            logger.warn("readingmode: could not save", file)
            return
        end
    end
    for __, asked in ipairs(links) do entry = settle(asked, meta) or entry end
    view.readingmode_article, view.readingmode_meta = path(entry), meta
    view.readingmode_pictures = same and #old.pictures or 0
    return entry, save_again(view)
end

--- The page is on the screen: now it has been read.
local function shown(view)
    local url = view.readingmode_url
    local entry, busy
    if view.readingmode_article and not belongs_to(view.readingmode_article, url) then
        view.readingmode_article, view.readingmode_meta, view.readingmode_unpack = nil, nil, nil
    end
    if view.readingmode_article then
        entry = find(url) or { name = view.readingmode_article:match("[^/]+$") }
        busy = save_again(view)
    else
        view.readingmode_save_failed = true
        entry, busy = save(view)
        if not entry then return end
        view.readingmode_save_failed = nil
        -- Going back to this page in the browser shows the saved copy.
        local web = browser()
        local page = web and web.current_page
        if page and page.markdown == view.markdown then
            page.readingmode_article, page.readingmode_meta = view.readingmode_article, view.readingmode_meta
        end
    end
    later.stop(view.readingmode_article)
    entry.time, entry.wanted = os.time(), nil
    if view.readingmode_from then
        entry.from = entry.from or {}
        entry.from[view.readingmode_from] = true
    end
    index:saveSetting(url, entry)
    host.save_place(view)
    ReadHistory:addItem(view.readingmode_article)
    if toberead.remove(view.readingmode_article) then entry.unread, entry.unlisted = nil, nil end -- it is being read now
    tidy() -- also notes that, and writes the index
    if not busy and not view.readingmode_loading then make_cover(view.readingmode_article) end
end

--- Tries again to save a page after that failed. Whether it is saved now.
function M.save_retry(view)
    if not view.readingmode_article then shown(view) end
    return view.readingmode_article ~= nil
end

--- A page viewer was made for `page` (the browser's table); it is painted next.
function M.opened(view, page)
    local meta = page and page.readingmode_article and Article.read(page.readingmode_article, true)
    -- The browser keeps pages for Back. The file can have been removed meanwhile, and its name used for another page.
    if meta and meta.url and M.address(meta.url) == view.readingmode_url then
        view.readingmode_article, view.readingmode_meta = page.readingmode_article, page.readingmode_meta
        view.readingmode_pictures, view.readingmode_unpack = #meta.pictures, page.readingmode_unpack
    end
    view.readingmode_shown = function()
        view.readingmode_shown = nil
        safely(shown, view)
    end
    UIManager:tickAfterNext(function()
        if view.readingmode_shown then UIManager:scheduleIn(0.2, view.readingmode_shown) end
    end)
end

--- The pictures have just been put in the page, or there are none to put there.
function M.swapped(view)
    if not view.readingmode_article then return end -- `shown` does it
    UIManager:tickAfterNext(function() -- after they are painted
        safely(function()
            if not belongs_to(view.readingmode_article, view.readingmode_url) then return end
            if not save_again(view) and not view.readingmode_loading and not saving then make_cover(view.readingmode_article) end
        end)
    end)
end

--- Whether pictures are being read to save them.
function M.busy() return saving ~= nil end

--- Runs in the process that gets the pictures: first those that are in the file.
function M.unpack(view)
    local file = view.readingmode_unpack and view.readingmode_article
    local meta = file and Article.read(file, true)
    if meta and meta.url and M.address(meta.url) == view.readingmode_url then Article.unpack(file, meta, host.show) end
end

--- Where the reader left a saved article: { page, pages }, or nil. `asked`: the link that led there.
--- One that waits to be read later is read from the beginning.
function M.place(url, asked)
    local link = asked and index:readSetting(asked)
    if link and link.pending then return end
    url = M.address(url)
    local entry = index:readSetting(url)
    if not entry or (address_in(path(entry)) or url) ~= url then return end
    return DocSettings:open(path(entry)):readSetting("readingmode_place")
end

--- Keeps the place with the article, like a book's. False when the page is not saved.
function M.save_place(view, page, pages)
    local file = view.readingmode_article
    if not belongs_to(file, view.readingmode_url) then return false end
    local settings = DocSettings:open(file)
    local old = settings:readSetting("readingmode_place")
    if old and old.page == page and old.pages == pages then return true end
    settings:saveSetting("readingmode_place", { page = page, pages = pages })
    -- What lists of books show. At 100% SimpleUI would leave it out of Recent.
    settings:saveSetting("doc_pages", pages)
    local summary = settings:readSetting("summary") or { status = "reading", modified = os.date("%Y-%m-%d") }
    -- A finished article stays finished until the reader goes back in it.
    local finished = summary.status == "complete" and page == pages
    if summary.status == "complete" and not finished then summary.status = "reading" end
    settings:saveSetting("percent_finished", finished and 1 or math.min(page / pages, 0.99))
    settings:saveSetting("doc_props", { title = view.readingmode_meta.title, authors = view.readingmode_meta.site })
    summary.exclude_from_goals = true -- SimpleUI: does not count as a book
    settings:saveSetting("summary", summary)
    local written = settings:flush()
    forget_info(file)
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

--- Something on Home changed. An open page hides it, and `left` does this when that closes.
local function home_changed()
    for __, window in ipairs(UIManager._window_stack) do
        if window.widget.readingmode_url then return end
    end
    local ok, err = pcall(refresh_home)
    if not ok then logger.warn("readingmode: Home not refreshed:", err) end
end

local making, tries = {}, 0 -- cards Home waits for, and how often to look yet

--- Whether the card shows the file as it is now. KOReader's own flag is up to 10 seconds late.
local function has_card(file)
    local now = lfs.attributes(file)
    if not package.loaded["bookinfomanager"] or not now then return true end
    local __, info = cards("getBookInfo", file, false)
    if not info or (tonumber(info.in_progress) or 0) > 0 then return false end
    if info.filesize and (tonumber(info.filesize) ~= now.size or tonumber(info.filemtime) ~= now.modification) then
        make_cover(file, true) -- the file changed while the card was being made
        return false
    end
    return true
end

local function draw_cards()
    tries = tries - 1
    for file in pairs(making) do
        local ok, there = pcall(has_card, file)
        if tries > 0 and ok and not there then return UIManager:scheduleIn(0.5, draw_cards) end
        making[file] = nil
    end
    home_changed()
end

--- (Re)makes the card of a file, then draws Home once, with it and with other cards that
--- change meanwhile. Not later than after 5 seconds.
local function card_changed(file, again)
    make_cover(file, again)
    if not next(making) then tries = 10 end
    making[file] = true
    UIManager:unschedule(draw_cards)
    draw_cards()
end

--- Whether a link is tried again by itself ("waiting"), or why not: the website refuses, or it failed.
local function status(entry)
    if not entry.why then return "waiting" end
    local refused = select(4, host.explain(entry.why))
    return refused and "blocked" or "failed"
end

--- Writes the empty file of a link to read later. Its card says how things are.
local function write_empty(file, url, now, saved)
    return Article.write(file, { url = url, title = url:gsub("^https?://", ""):gsub("%c", " "), site = site_of(url),
        saved = saved or os.time(), pending = now }, "")
end

--- Brings that card up to date. Not for a link that got its text meanwhile.
local function show_status(url, entry)
    local file = path(entry)
    local meta = entry.pending and Article.read(file, true)
    if not meta or meta.whole or meta.pending == status(entry) then return end
    if write_empty(file, url, status(entry), meta.saved) then card_changed(file, true) end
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
    UIManager:nextTick(safely, M.left, view)
end

local fresh -- true while asking for a download although there is a saved copy

function M.download_again(url)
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

--- A link to read later that is not there yet: gets it now, or says first why that did not work.
local function open_pending(url, entry)
    local function get()
        entry.wanted, entry.why = true, nil -- should it fail now
        later.stop(path(entry))
        M.download_again(url)
    end
    if not entry.why then return get() end
    local ConfirmBox = require("ui/widget/confirmbox")
    UIManager:show(ConfirmBox:new{
        text = T(_("This article could not be downloaded: %1."), (host.explain(entry.why))) .. "\n\n" .. shorten(url:gsub("^https?://", "")),
        ok_text = _("Try again"),
        ok_callback = get,
        cancel_text = _("Close"),
        other_buttons = { { { text = _("Remove"), callback = function() M.remove(path(entry), true) end } } },
    })
end

local downloaded

local function open_file(file, context)
    local meta = Article.read(file)
    if not meta then return false end
    local ui = host.ui()
    local web = ui and ui.webbrowser
    if not web then
        UIManager:show(require("ui/widget/infomessage"):new{ text = _("The Web Browser plugin is needed to open this article.") })
        return true
    end
    local url, pending = meta.url, nil
    for address, entry in pairs(index.data) do
        if path(entry) == file then
            url = url or address
            if entry.pending then pending = address end
        end
    end
    if pending then
        local entry = index:readSetting(pending)
        if not meta.whole then
            open_pending(pending, entry)
            return true
        end
        later.stop(file) -- it has just arrived
        entry = downloaded(pending, entry)
        if not entry then
            UIManager:show(require("ui/widget/infomessage"):new{ text = _("Couldn't file the downloaded article. Try again.") })
            return true
        end
        if path(entry) ~= file then
            file = path(entry)
            meta = Article.read(file)
            if not meta then return false end
            url = meta.url or url
        end
    end
    if not meta.whole or not url or not url:match("^https?://[^/]") then
        UIManager:show(require("ui/widget/confirmbox"):new{
            text = _("This saved article is damaged.") .. "\n\n" .. file:match("[^/]+$"),
            ok_text = url and _("Download again") or _("Remove"),
            ok_callback = function() if url then M.download_again(url) else M.remove(file, true) end end,
        })
        return true
    end
    local size = 0
    for __, p in ipairs(meta.pictures) do size = size + p.size end
    if size > 0 and G_reader_settings:nilOrTrue("readingmode_images") then
        later.pause()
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
        readingmode_article = file, readingmode_unpack = size > LARGE, readingmode_meta = { url = url, title = meta.title or url,
            site = meta.site or "", saved = meta.saved or os.time(), missing = meta.missing },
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
    if not entry or entry.pending or online and address:match("^https?://[^/]+/$") then return end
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
    local meta = Article.read(path(entry), true)
    local saved = meta and meta.saved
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

--- Keeps finished articles off SimpleUI's Home, and shows those to be read again only in To Be Read.
--- It takes the newest entries of the reading history for Currently Reading and Recent, finished
--- or not. So while it collects them, those articles are not there.
local function hook_home()
    if not package.loaded["infra/sui_store"] then return end
    local Books = require("modules/sui_module_books_shared")
    local collect, finished = Books.prefetchBooks, Books.isFinished
    if Books.readingmode_articles or type(collect) ~= "function" or type(finished) ~= "function" then return end
    Books.readingmode_articles = true
    Books.prefetchBooks = function(currently, recent, ...)
        local all, shown = ReadHistory.hist, {}
        for __, item in ipairs(all) do
            if not M.is_article(item.file) or not (toberead.has(item.file) or finished(item.file)) then table.insert(shown, item) end
            if #shown == 50 then break end -- more than Home shows
        end
        -- It would read the history again if that were empty.
        if #shown == 0 then return collect(false, false, ...) end
        ReadHistory.hist = shown
        local ok, books = pcall(collect, currently, recent, ...)
        ReadHistory.hist = all
        if not ok then error(books, 0) end
        return books
    end
end

-- Articles to read later, and what happens to them after reading

--- Keeps a link, or a file, in To Be Read. Never waits for the network. False when it could not be kept.
--- With `why`, which it has just failed for, the link is not downloaded by itself.
--- A link is kept once the index says so on the disk: from that, `recover` can repair the list.
function M.later(url, why)
    if url:sub(1, 1) == "/" then
        local there = toberead.has(url)
        if not exists(url) then return false end
        if not toberead.add(url) then
            if not there then toberead.forget(url) end
            return false
        end
        toberead.show_row()
        home_changed()
        return true
    end
    url = M.address(url)
    if not url:match("^https?://[^/]") then return false end
    local entry, before = find(url), nil
    if not entry then
        lfs.mkdir(DIR)
        local title = url:gsub("^https?://", ""):gsub("%c", " ")
        entry = { name = name_for(url, title, site_of(url)), pending = true, why = why }
        if not write_empty(path(entry), url, status(entry)) then
            logger.warn("readingmode: could not keep", url)
            return false
        end
    else
        if not entry.pending and not read_again(path(entry)) then return false end
        before = { unread = entry.unread, unlisted = entry.unlisted, wanted = entry.wanted, why = entry.why, tries = entry.tries, time = entry.time }
    end
    -- The front page of a site is new every time.
    if entry.pending or url:match("^https?://[^/]+/$") then entry.wanted, entry.why, entry.tries = not why or nil, why, nil end
    entry.time, entry.unread, entry.unlisted = os.time(), true, nil
    index:saveSetting(url, entry)
    if not write_index(url) then
        if before then
            entry.unread, entry.wanted, entry.why, entry.tries, entry.time = before.unread, before.wanted, before.why, before.tries, before.time
            entry.unlisted = before.unlisted
        else
            index:delSetting(url)
            os.remove(path(entry))
        end
        index:flush()
        return false
    end
    toberead.add(path(entry))
    toberead.show_row()
    show_status(url, entry) -- it may have been there, and blocked
    card_changed(path(entry))
    later.wake()
    return true
end

--- A file that was to be read later is being read.
function M.not_later(file) toberead.remove(file) end

--- Whether a link waits in To Be Read without its text. If so, and it failed for good, says so there.
function M.is_pending(url, why)
    local entry, address = find(url)
    if not entry or not entry.pending then return false end
    if why then later.stop(path(entry)) end
    entry.wanted, entry.why = not why or nil, why
    index:flush()
    show_status(address, entry)
    later.wake(30)
    return path(entry)
end

--- The next article in To Be Read other than `file`: { file, title, site }, or nil. Not one without its text.
function M.next_unread(file)
    for __, other in ipairs(toberead.list()) do
        if other ~= file and M.is_article(other) then
            local meta = Article.read(other, true)
            if meta and meta.whole then return { file = other, title = meta.title, site = meta.site } end
        end
    end
end

--- Read to the end: leaves Home, stays in History. False when that could not be written;
--- then it is still in To Be Read if it was.
function M.finish(file, expected_url)
    if expected_url and not belongs_to(file, expected_url) then return false end
    local settings = DocSettings:open(file)
    local summary = settings:readSetting("summary") or {}
    summary.status, summary.modified, summary.exclude_from_goals = "complete", os.date("%Y-%m-%d"), true
    settings:saveSetting("summary", summary)
    settings:saveSetting("percent_finished", 1)
    local written = settings:flush()
    forget_info(file)
    if written then -- KOReader does not notice a full disk, so look
        settings = DocSettings:open(file)
        summary = settings:readSetting("summary")
        written = summary and summary.status == "complete" and settings:readSetting("percent_finished") == 1
    end
    local entry, url
    for address, e in pairs(index.data) do if path(e) == file and e.unread then entry, url = e, address end end
    local unlisted = entry and entry.unlisted
    if written and entry then
        entry.unread = nil -- first here: `recover` puts what is unread back in the list
        entry.unlisted = nil
        written = write_index(url)
    end
    if written and toberead.remove(file) then
        home_changed()
        return true
    end
    logger.warn("readingmode: could not mark as finished", file)
    if entry then
        entry.unread, entry.unlisted = true, unlisted
        index:flush()
    end
    return false
end

--- Deletes the saved copy, also from History, Home and collections. False when the file could
--- not be deleted; then nothing has changed. With `say`, also tells the reader.
function M.remove(file, say, url)
    local done = (not url or belongs_to(file, url)) and remove{ file }
    home_changed()
    if say and not done then
        UIManager:show(require("ui/widget/infomessage"):new{ text = _("Couldn't remove the saved copy. Try again.") })
    end
    return done
end

--- Whether the text of a link to read later is there already.
local function ready(entry)
    local meta = entry.pending and Article.read(path(entry), true)
    return meta and meta.whole or false
end

--- The queue has an article: gives it its name and its card, then shows it on Home. False when
--- that could not be written.
downloaded = function(url, entry)
    if entry.pending then
        local meta = Article.read(path(entry), true)
        if not meta or not meta.whole then return false end
        local other = find(meta.url) -- saved before, and perhaps finished
        if other and not other.pending and not read_again(path(other)) then return false end
        entry = settle(url, meta)
        if not entry then return false end
    end
    entry.wanted = nil
    index:flush()
    card_changed(path(entry), true)
    return entry
end

--- Runs in the queue's process: writes the article as `stage`, with the pictures from `folder`.
local function write_later(stage, url, text, html, folder)
    local meta = describe(M.address(url), text)
    local pictures = html and pictures_in(html, folder) or {}
    local size = #text
    for __, p in ipairs(pictures) do size = size + p.size end
    local free = util.diskUsage(DIR).available
    if #pictures > 0 then
        if free and free > size + RESERVE and Article.write(stage, meta, text, folder, pictures) then return true end
        meta.missing = "pictures"
    end
    return Article.write(stage, meta, text)
end

--- Puts what that process wrote in the place of `file`: only a whole article, and only while the
--- index still wants it there.
local function publish(stage, url, entry, file)
    if index:readSetting(url) ~= entry or path(entry) ~= file or not exists(file) then return false end
    local meta = Article.read(stage, true)
    if not meta or not meta.whole or not entry.pending and M.address(meta.url) ~= url then return false end
    stop_saving(file)
    if not os.rename(stage, file) then return false end
    pcall(ffiutil.fsyncDirectory, file)
    return true
end

--- At the start: finishes what was interrupted when KOReader stopped. Deletes no article.
local function recover()
    for name in pairs(list()) do -- nothing is being written yet
        if name:match("%.part$") then os.remove(DIR .. "/" .. name) end
    end
    local missing, changed = {}, false
    for __, entry in pairs(index.data) do
        if entry.was then -- `settle` was giving it another name
            local old = DIR .. "/" .. entry.was
            if not exists(path(entry)) and exists(old) then
                if os.rename(old, path(entry)) then
                    pcall(ffiutil.fsyncDirectory, DIR)
                    toberead.renamed(old, path(entry))
                else
                    entry.name = entry.was
                end
            end
            entry.was, changed = nil, true
        end
        local file = path(entry)
        if toberead.has(file) then
            if not entry.unread or entry.unlisted then entry.unread, entry.unlisted, changed = true, nil, true end
        elseif entry.unread and not entry.unlisted and exists(file) then
            table.insert(missing, entry)
        end
    end
    table.sort(missing, function(a, b) return a.time < b.time end) -- the newest comes first in the list
    for __, entry in ipairs(missing) do
        logger.warn("readingmode: put back in To Be Read:", entry.name)
        toberead.add(path(entry))
    end
    if changed then index:flush() end
end

local function start_later()
    recover()
    toberead.watch_removals()
    later.start({ index = index, path = path, host = host, write = write_later, publish = publish, ready = ready,
        done = downloaded, failed = show_status, reconcile = sync_unread })
    -- KOReader stopped after the text was written and before it got its name.
    local found = {}
    for url, entry in pairs(index.data) do
        if ready(entry) then found[url] = entry end
    end
    for url, entry in pairs(found) do downloaded(url, entry) end
end

--- For main.lua: "wake" after sleep, "connected" with Wi-Fi, "sleep" before sleep and at the end, "pause"
--- when a page is loaded or gets its pictures.
function M.queue(what)
    if what == "pause" then return later.pause() end
    if what == "wake" then return later.resume() end
    if what == "connected" then return later.connected() end
    later.sleep()
    sync_unread()
end

--- The page's menu.
function M.page_menu(view)
    local ButtonDialog = require("ui/widget/buttondialog")
    local meta = view.readingmode_article and view.readingmode_meta
    local dialog
    local function button(text, action)
        return { { text = text, callback = function() UIManager:close(dialog) action() end } }
    end
    local buttons = { button(_("Get a fresh copy"), function() M.download_again(view.readingmode_url) end) }
    if view.readingmode_save_failed then
        table.insert(buttons, 1, button(_("Try saving again"), function()
            UIManager:show(require("ui/widget/infomessage"):new{
                text = M.save_retry(view) and _("Saved.") or _("This page could not be saved."), timeout = 3 })
        end))
    end
    if meta then
        table.insert(buttons, button(_("Remove saved copy"), function()
            UIManager:show(require("ui/widget/confirmbox"):new{
                text = _("Close this article and remove its saved copy?"),
                ok_text = _("Remove"),
                ok_callback = function()
                    if not M.remove(view.readingmode_article, true, view.readingmode_url) then return end
                    view.readingmode_url = nil -- closing would file the reading place again
                    view:onClose()
                end,
            })
        end))
    end
    dialog = ButtonDialog:new{
        title = meta and T(_("%1\nSaved copy from %2"), shorten(meta.title), datetime.secondsToDateTime(meta.saved)) or _("This page is not saved."),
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
            .. "\n\n" .. _("Articles in To Be Read, favorites or another collection stay.")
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
            .. "\n\n" .. _("They also disappear from History and Home, with their reading places. Those in To Be Read and favorites are removed too."),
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
        help_text = _("Articles you read are kept with their pictures and open without Wi-Fi. When there are more than this, the one read longest ago is removed. Articles in To Be Read, favorites or another collection stay and do not count."),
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
    UIManager:nextTick(function() -- the other plugins are loaded by then
        safely(hook_browser)
        safely(hook_home)
        safely(function() if toberead.fit_row() then home_changed() end end)
    end)
    later.wake(10)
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
    start_later()
end

return M
