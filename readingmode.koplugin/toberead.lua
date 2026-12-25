--[[
"To Be Read": the KOReader collection of that name. SimpleUI shows it as a row on Home;
without SimpleUI it is an ordinary collection.

An article to read later is in it until it is opened for the first time. articles.lua also
notes in its index that it is unread: KOReader drops a file from the list when it does not
find it, and does not notice when it could not write the list.
]]
local DataStorage = require("datastorage")
local ffiutil = require("ffi/util")
local lfs = require("libs/libkoreader-lfs")
local logger = require("logger")

local NAME = "To Be Read" -- also SimpleUI's name for it, in every language
-- Percent, so that Currently Reading, this row and a third one fit on Home. SimpleUI's welcome
-- window puts its tabbed row there ("tab_grid"), which is taller than Recent.
local SIZE, SIZE_TABBED = 85, 75

local M = {}

local function collections() return require("readcollection") end
local function key(file) return ffiutil.realpath(file) or file end

local function save()
    collections():write{ [NAME] = true }
    -- SimpleUI keeps a second list.
    local row = package.loaded["modules/sui_module_tbr"]
    if row and row.syncSettings then pcall(function() row.syncSettings(row.getTBRList()) end) end
end

function M.has(file)
    local items = collections().coll[NAME]
    return items ~= nil and items[key(file)] ~= nil
end

--- The files in the list on the disk. KOReader does not notice a full disk, so look.
local function on_disk()
    local ok, all = pcall(dofile, DataStorage:getSettingsDir() .. "/collection.lua")
    local list, files = ok and type(all) == "table" and all[NAME], {}
    if type(list) ~= "table" then return end
    for __, item in ipairs(list) do files[item.file] = true end
    return files
end

--- Whether the list on the disk has this file (`there`), or does not have it.
local function written(file, there)
    local files = on_disk()
    return files ~= nil and (files[file] or false) == there
end

--- Observe collection edits that KOReader or SimpleUI actually wrote. Reloading the list
--- can replace its table with an older or incomplete copy and is not a removal.
function M.watch_removals()
    local all = collections()
    local watch = all.readingmode_tbr_watch
    if not watch then
        watch = {}
        all.readingmode_tbr_watch = watch
        local write = all.write
        function all:write(updated)
            local items = self.coll[NAME]
            local before = items and items == watch.items and (not updated or updated[1] or updated[NAME]) and on_disk()
            local result = write(self, updated)
            if before then
                local after = on_disk()
                if after then
                    for file in pairs(before) do
                        if not items[file] and not after[file] then watch.removed[file] = true end
                    end
                end
            end
            watch.items = self.coll[NAME]
            return result
        end
        local read = all._read
        if read then
            function all:_read(...)
                local result = read(self, ...)
                watch.items = self.coll[NAME]
                return result
            end
        end
    end
    watch.items, watch.removed = all.coll[NAME], {}
end

function M.take_removals()
    local watch = collections().readingmode_tbr_watch
    local removed = watch.removed
    watch.removed = {}
    return removed
end

--- Puts a file first in the list, also when it is in it already. False when that could not
--- be written; until KOReader stops it is in the list all the same.
function M.add(file)
    local all = collections()
    if not all.coll[NAME] then all:addCollection(NAME) end
    local items, order = all.coll[NAME], 1
    file = key(file)
    items[file] = nil
    for __, item in pairs(items) do order = math.min(order, (item.order or 0) - 1) end
    items[file] = { file = file, text = file:match("[^/]+$"), order = order, attr = lfs.attributes(file) }
    save()
    if written(file, true) then return true end
    logger.warn("readingmode: could not write To Be Read:", file)
    return false
end

--- False when it is still in the list, because that could not be written.
function M.remove(file)
    if not M.has(file) then return true end
    local items, name = collections().coll[NAME], key(file)
    local item = items[name]
    items[name] = nil
    save()
    if written(name, false) then return true end
    items[name] = item
    logger.warn("readingmode: could not take off To Be Read:", file)
    return false
end

--- A file got another name: in every collection it is in. False when To Be Read on the disk
--- does not have it.
function M.renamed(old, new)
    collections():updateItem(old, new)
    save()
    if written(key(new), true) then return true end
    logger.warn("readingmode: could not write To Be Read:", new)
    return false
end

--- Takes a file off again that could not be written.
function M.forget(file)
    local items = collections().coll[NAME]
    if items then items[key(file)] = nil end
end

--- The files, first one first.
function M.list()
    local items, files = {}, {}
    for __, item in pairs(collections().coll[NAME] or {}) do
        if lfs.attributes(item.file, "mode") == "file" then table.insert(items, item) end
    end
    table.sort(items, function(a, b) return (a.order or 0) < (b.order or 0) end)
    for i, item in ipairs(items) do files[i] = item.file end
    return files
end

local prefix = "simpleui_hs_" -- of SimpleUI's settings for Home

--- Makes the covers smaller, unless the reader has chosen a size. `ours`: the size they
--- already have from us.
local function shrink_rows(settings, ours)
    if settings:get(prefix .. "module_scale") or settings:get(prefix .. "scale_linked") then return end
    local rows, size, tabbed = { "currently", "recent", "tbr" }, SIZE, {}
    local Layout = require("infra/sui_layout")
    local page = Layout.findPage(Layout.load(prefix), "tbr")
    for __, entry in ipairs(page and page.modules or {}) do
        local row = Layout.entryId(entry)
        if row:find("^tab_grid") then
            table.insert(rows, row)
            tabbed[row], size = true, SIZE_TABBED
        end
    end
    if size == ours then return end
    for __, row in ipairs(rows) do
        local now = settings:get(prefix .. row .. "_scale")
        if now ~= (not tabbed[row] and ours or nil) or settings:get(prefix .. row .. "_thumb_scale") then return end
    end
    local Config = require("infra/sui_config")
    for __, row in ipairs(rows) do Config.setModuleScale(size, row, prefix) end
end

--- Puts the row on SimpleUI's Home, below Currently Reading.
local function add_row(settings)
    if settings:readSetting(prefix .. "tbr_enabled") then return end
    local function insert(rows)
        for i = #rows, 1, -1 do if rows[i] == "tbr" then table.remove(rows, i) end end
        local place = 1
        for i, id in ipairs(rows) do
            if id == "currently" then place = i + 1 break end
            if id == "recent" then place = i break end
        end
        table.insert(rows, place, "tbr")
    end
    local layout = settings:readSetting("simpleui_layout")
    if type(layout) == "table" and layout.pages then -- the reader has arranged Home
        local Layout = require("infra/sui_layout")
        layout = Layout.load(prefix)
        if Layout.findPage(layout, "tbr") then return end
        local page = Layout.findPage(layout, "currently") or Layout.findPage(layout, "recent") or layout.pages[1]
        insert(page.modules)
        Layout.save(layout, prefix, nil, nil, { silent = true })
    else
        local rows = require("modules/sui_moduleregistry").loadOrder(prefix)
        insert(rows)
        settings:saveSetting(prefix .. "module_order", rows)
        settings:saveSetting(prefix .. "tbr_enabled", true)
    end
    shrink_rows(settings)
end

--- Changes SimpleUI's settings for Home, once.
local function once(flag, change, ...)
    local settings = package.loaded["infra/sui_store"]
    if not settings or G_reader_settings:isTrue(flag) then return end
    G_reader_settings:saveSetting(flag, true)
    local ok, err = pcall(change, settings, ...)
    if not ok then logger.warn("readingmode: To Be Read not on Home:", err) end
    local Screens = package.loaded["engines/sui_screen_engine"] -- not yet when KOReader starts
    if Screens then pcall(Screens.setCfgCache, "hs", nil) end
    return true
end

--- When something is put in the list for the first time. What the reader changes on Home
--- after that stays.
function M.show_row()
    if once("readingmode_tbr_placed", add_row) then G_reader_settings:saveSetting("readingmode_tbr_fits", true) end
end

--- The first version did not look for the tabbed row, and Home was too long with it. True
--- when Home has to be drawn again.
function M.fit_row()
    return G_reader_settings:isTrue("readingmode_tbr_placed") and once("readingmode_tbr_fits", shrink_rows, SIZE)
end

return M
