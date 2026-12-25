--[[
A saved web article: one ".webarticle" file.

    url: https://...           one "key: value" line each
    title: ...
    site: ...
    saved: 1766600000          when it was downloaded
    length: 39012              bytes of text
    pending: waiting           only when there is no text yet: a link to read later. "blocked" or
                               "failed" when it is not tried again by itself
    missing: pictures          when only the text could be saved
    picture: 3f...a1.img 8123  one line per picture, in order
                               (empty line)
    the text (Markdown), then the pictures one after another

KOReader sees it as a kind of document that has a title and a cover. It opens
in the web browser's page viewer, see articles.lua.
]]
local Blitbuffer = require("ffi/blitbuffer")
local Document = require("document/document")
local ffi = require("ffi")
local ffiutil = require("ffi/util")
local lfs = require("libs/libkoreader-lfs")
local _ = require("gettext")

local HEAD = 3000 -- bytes of text that a cover needs
local MAX_COVER_PICTURE = 4 * 1024 * 1024

-- Of a link without its text.
local STATUS = { waiting = _("Waiting"), blocked = _("Blocked"), failed = _("Failed") }

local Article = Document:extend{
    provider = "webarticle",
    provider_name = _("Web article"),
}

--- Reads an article; with head_only just what a cover needs. Never fails for a
--- damaged file: `whole` says whether all of the text is there.
function Article.read(file, head_only)
    local f = io.open(file, "rb")
    if not f then return end
    local meta = { pictures = {} }
    for line in f:lines() do
        local key, value = line:match("^(%l+): (.*)$")
        if not key then break end
        if key == "picture" then
            local name, size = value:match("^(%x+%.img) (%d+)$") -- never a path
            if name then table.insert(meta.pictures, { name = name, size = tonumber(size) }) end
        else
            meta[key] = value
        end
    end
    meta.length, meta.saved = tonumber(meta.length) or 0, tonumber(meta.saved)
    meta.start = f:seek()
    local there = f:seek("end") - meta.start
    f:seek("set", meta.start)
    meta.whole = meta.url ~= nil and meta.length > 0 and meta.length <= there
    -- Only pictures that are all there: the others are downloaded and saved again.
    local left = there - meta.length
    for i, p in ipairs(meta.pictures) do
        left = left - p.size
        if left < 0 then
            for j = #meta.pictures, i, -1 do meta.pictures[j] = nil end
            break
        end
    end
    local wanted = math.min(meta.length, there, head_only and HEAD or math.huge)
    meta.text = wanted > 0 and f:read(wanted) or ""
    f:close()
    return meta
end

local function copy(from, to, left)
    while left > 0 do
        local part = from:read(math.min(left, 65536))
        if not part or not to:write(part) then return false end
        left = left - #part
    end
    return true
end

--- Writes under another name first: a crash or a full disk leaves the old file whole.
--- With `existing`, gives up when the file has been deleted meanwhile.
function Article.write(file, meta, text, dir, pictures, existing)
    local part = file .. ".part"
    local f = io.open(part, "wb")
    if not f then return false end
    local head = { "url: " .. meta.url, "title: " .. meta.title, "site: " .. meta.site,
        "saved: " .. meta.saved, "length: " .. #text }
    if meta.pending then table.insert(head, "pending: " .. meta.pending) end
    if meta.missing == "pictures" and not pictures then table.insert(head, "missing: pictures") end
    for __, p in ipairs(pictures or {}) do table.insert(head, "picture: " .. p.name .. " " .. p.size) end
    local ok = f:write(table.concat(head, "\n"), "\n\n", text) and true or false
    for __, p in ipairs(pictures or {}) do
        local from = ok and io.open(dir .. "/" .. p.name, "rb")
        ok = from and copy(from, f, p.size) or false
        if from then from:close() end
    end
    ok = ok and f:flush() and true or false -- says so when the disk is full
    if ok then pcall(ffiutil.fsyncOpenedFile, f) end
    ok = f:close() and ok
    ok = ok and (not existing or lfs.attributes(file, "mode") == "file") and os.rename(part, file) and true or false
    if ok then pcall(ffiutil.fsyncDirectory, file) else os.remove(part) end
    return ok
end

--- Puts the pictures into `dir`, where the page viewer looks for them. Returns how many are there.
function Article.unpack(file, meta, dir)
    local f = io.open(file, "rb")
    if not f then return 0 end
    f:seek("set", meta.start + meta.length)
    local count = 0
    for __, p in ipairs(meta.pictures) do
        local target = dir .. "/" .. p.name
        local ok = true
        if lfs.attributes(target, "size") == p.size then
            f:seek("cur", p.size)
        else
            -- Under its own name only when complete; main.lua and the helper know this kind of leftover.
            local part = dir .. "/" .. ffi.C.getpid() .. "-" .. p.name:gsub("img$", "part")
            local to = io.open(part, "wb")
            ok = to and copy(f, to, p.size) or false
            if to then ok = to:close() and ok end
            ok = ok and os.rename(part, target)
            if not ok then os.remove(part) break end
        end
        count = count + 1
    end
    f:close()
    return count
end

function Article:init()
    self.meta = self.read(self.file, true) or { pictures = {}, text = "" }
    self.meta.title = self.meta.title or self.file:match("([^/]+)%.%w+$") or self.file
    self.status = self.meta.pending and (STATUS[self.meta.pending] or STATUS.waiting)
    self._document = { close = function() end, getPages = function() return 1 end }
    self.is_open, self.info.has_pages = true, true
    self:_readMetadata()
end

--- The article's opening lines, without title, headings, pictures and Markdown marks.
local function opening(text)
    for paragraph in (text .. "\n\n"):gmatch("(.-)\n%s*\n") do
        if #paragraph > 60 and not paragraph:match("^%s*[#*>!|%[]") and not paragraph:match("^URL Source:") then
            return (paragraph:gsub("!?%[([^%]]*)%]%b()", "%1"):gsub("[*_`]", ""):gsub("%s+", " "))
        end
    end
end

function Article:getDocumentProps()
    return { title = self.meta.title, authors = self.status or self.meta.site, description = opening(self.meta.text) }
end

--- The first picture, scaled to cover `w` by `h`.
local function first_picture(file, meta, w, h)
    local p = meta.pictures[1]
    local f = p and p.size < MAX_COVER_PICTURE and io.open(file, "rb")
    if not f then return end
    f:seek("set", meta.start + meta.length)
    local data = f:read(p.size)
    f:close()
    if not data or #data < p.size then return end
    local RenderImage = require("ui/renderimage")
    local ok, bb = pcall(RenderImage.renderImageData, RenderImage, data, #data)
    if not ok or not bb then return end
    local scale = math.max(w / bb:getWidth(), h / bb:getHeight())
    return RenderImage:scaleBlitBuffer(bb, math.ceil(bb:getWidth() * scale), math.ceil(bb:getHeight() * scale))
end

--- A title card: black strip with a globe and the site, the first picture, the title.
--- Without the text: how things are, large enough for the small covers on Home, and the address.
function Article:getCoverPageImage()
    local Font = require("ui/font")
    local TextBoxWidget = require("ui/widget/textboxwidget")
    local TextWidget = require("ui/widget/textwidget")
    local w, h, strip, pad = 600, 900, 130, 34
    local black, white = Blitbuffer.COLOR_BLACK, Blitbuffer.COLOR_WHITE
    -- The card has the same size on every screen.
    local scale = require("device").screen:scaleBySize(1000) / 1000
    local card = Blitbuffer.new(w, h, Blitbuffer.TYPE_BB8)
    card:fill(white)
    card:paintRect(0, 0, w, strip, black)
    local function on_strip(text, font, size, x)
        local widget = TextWidget:new{ text = text, face = Font:getFace(font, size / scale),
            fgcolor = white, bgcolor = black, max_width = w - pad - x, padding = 0 }
        local dimen = widget:getSize()
        widget:paintTo(card, x, math.floor((strip - dimen.h) / 2))
        widget:free()
        return x + dimen.w
    end
    local x = on_strip("\u{F0AC}", "nerdfonts/symbols.ttf", 56, pad)
    on_strip(self.meta.site or "", "NotoSans-Bold.ttf", 50, x + 20)
    local top, band = strip, math.floor(h * 0.3)
    local picture = first_picture(self.file, self.meta, w, band)
    if picture then
        card:blitFrom(picture, 0, top, math.floor((picture:getWidth() - w) / 2),
            math.floor((picture:getHeight() - band) / 2), w, band)
        picture:free()
        top = top + band
    end
    if self.status then
        local size, word = 150, nil
        repeat -- as large as fits, in any language
            if word then word:free() end
            size = size - 10
            word = TextWidget:new{ text = self.status, face = Font:getFace("NotoSans-Bold.ttf", size / scale), padding = 0 }
        until word:getSize().w <= w - 2 * pad or size <= 40
        local dimen = word:getSize()
        word:paintTo(card, math.floor((w - dimen.w) / 2), top + pad)
        word:free()
        top = top + pad + dimen.h + pad
        card:paintRect(pad, top, w - 2 * pad, 6, black)
    end
    local size = #self.meta.title < 60 and not picture and 80 or 66
    local title = TextBoxWidget:new{ text = self.meta.title, face = Font:getFace("NotoSans-Bold.ttf", size / scale),
        line_height = 0.12, width = w - 2 * pad, height = h - top - 2 * pad, height_adjust = true,
        height_overflow_show_ellipsis = true, alignment = "left" }
    title:paintTo(card, pad, top + pad)
    title:free()
    card:paintBorder(0, 0, w, h, 4, black)
    return card
end

return Article
