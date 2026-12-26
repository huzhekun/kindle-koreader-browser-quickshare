--[[
The full-screen view of a web page, for main.lua.

The browser's page viewer shows a title bar, a row of buttons and a scroll bar around
the text. This takes the text out of it and shows that like a book: only the title and
the page number below it, the same places to tap as in a book, a menu, and what to do
next after the last lines of a saved article.

The viewer stays what it was: main.lua, articles.lua and the browser find its text in
`scroll_widget` and call the same functions. Only what it draws and how it takes taps
changes. When something is missing or fails, main.lua goes back to the browser's look.
]]
local BD = require("ui/bidi")
local Blitbuffer = require("ffi/blitbuffer")
local CenterContainer = require("ui/widget/container/centercontainer")
local Device = require("device")
local Font = require("ui/font")
local FrameContainer = require("ui/widget/container/framecontainer")
local Geom = require("ui/geometry")
local GestureRange = require("ui/gesturerange")
local HorizontalGroup = require("ui/widget/horizontalgroup")
local HorizontalSpan = require("ui/widget/horizontalspan")
local IconWidget = require("ui/widget/iconwidget")
local InputContainer = require("ui/widget/container/inputcontainer")
local LeftContainer = require("ui/widget/container/leftcontainer")
local LineWidget = require("ui/widget/linewidget")
local ProgressWidget = require("ui/widget/progresswidget")
local TextBoxWidget = require("ui/widget/textboxwidget")
local TextWidget = require("ui/widget/textwidget")
local UIManager = require("ui/uimanager")
local VerticalGroup = require("ui/widget/verticalgroup")
local VerticalSpan = require("ui/widget/verticalspan")
local Widget = require("ui/widget/widget")
local datetime = require("datetime")
local logger = require("logger")
local _ = require("gettext")
local T = require("ffi/util").template

local Screen = Device.screen
local GREY = Blitbuffer.gray(0.09) -- buttons
local HINT = "readingmode_menu_hint_shown" -- show the new shortcuts once, also after an upgrade

local M = {}

local function px(size) return Screen:scaleBySize(size) end
local function footer_height() return px(36) end
local function side() return px(21) end -- beside the menu and what comes after the text
local function line(width) return LineWidget:new{ dimen = Geom:new{ w = width, h = px(1.5) }, background = Blitbuffer.COLOR_BLACK } end
local function label(text, size, more)
    more = more or {}
    more.text, more.face = text, Font:getFace("cfont", size)
    return TextWidget:new(more)
end

--- At most `most` characters of a text, never half of one, for a question: a longer one would push
--- the answers off the screen.
local function shorten(text, most)
    local chars = {}
    for char in text:gsub("%c", " "):gmatch("[%z\1-\127\194-\244][\128-\191]?[\128-\191]?[\128-\191]?") do
        chars[#chars + 1] = char
    end
    if #chars <= most then return table.concat(chars) end
    return table.concat(chars, "", 1, most - 1) .. "…"
end

--- Something to tap, around one widget. `width`: when less of it counts than the widget is wide.
local Tap = InputContainer:extend{ callback = nil, width = nil }

function Tap:init()
    self.dimen = Geom:new(self[1]:getSize())
    if self.width then self.dimen.w = self.width end
    self.ges_events.TapThis = { GestureRange:new{ ges = "tap", range = function() return self.dimen end } }
end

function Tap:onTapThis()
    if self.callback then self.callback() end
    return true
end

--- A button: light grey, or black when `dark`. Without a callback it cannot be used.
-- KOReader's own flashes when tapped, which is another screen update.
local function button(text, width, callback, dark, size)
    local height = px(48)
    return Tap:new{
        callback = callback,
        FrameContainer:new{
            bordersize = 0, padding = 0, margin = 0, radius = px(8),
            background = dark and Blitbuffer.COLOR_BLACK or GREY,
            CenterContainer:new{
                dimen = Geom:new{ w = width, h = height },
                label(text, size or 17, {
                    max_width = width - px(8), bold = dark,
                    fgcolor = dark and Blitbuffer.COLOR_WHITE or callback and Blitbuffer.COLOR_BLACK or Blitbuffer.COLOR_DARK_GRAY,
                }),
            },
        },
    }
end

--- Buttons of the same width: { { text, callback, dark }, ... }
local function button_row(width, buttons, size)
    local gap = px(8)
    local each = math.floor((width - gap * (#buttons - 1)) / #buttons)
    local row = HorizontalGroup:new{}
    for i, b in ipairs(buttons) do
        if i > 1 then table.insert(row, HorizontalSpan:new{ width = gap }) end
        table.insert(row, button(b[1], each, b[2], b[3], size))
    end
    return row
end

--- The picture of a file from KOReader's store, or nil when none is ready: getting one from the file
--- itself means decoding a photo while the reader waits. The store can be locked by another process.
local function card_of(file, width, height)
    local found, store = pcall(require, "bookinfomanager")
    if not found then return end
    local first
    local ok, card = pcall(function()
        if store.db_created and not store.db_conn then -- opening it waits 5 seconds, so see if it can be read
            first = require("lua-ljsqlite3/init").open(store.db_location)
            first:set_busy_timeout(200)
            first:exec("SELECT 1 FROM config LIMIT 1;")
        end
        store:openDbConnection()
        store.db_conn:set_busy_timeout(200) -- instead of 5 seconds, in which a page would not turn
        local info = store:getBookInfo(file, true)
        store.db_conn:set_busy_timeout(5000)
        return info and info.cover_bb and require("ui/renderimage"):scaleBlitBuffer(info.cover_bb, width, height, true)
    end)
    if first then pcall(first.close, first) end
    if ok then return card or nil end
    logger.warn("readingmode: no picture of the next article:", card)
    -- As in articles.lua: KOReader would go on using a connection that is not in order.
    pcall(store.closeDbConnection, store)
    store.db_conn = nil
end

--- The picture of the next article.
local Cover = Widget:extend{ image = nil, width = nil, height = nil }

function Cover:getSize() return Geom:new{ w = self.width, h = self.height } end

function Cover:paintTo(bb, x, y)
    local shadow = px(2)
    bb:paintRect(x + shadow, y + shadow, self.width, self.height, Blitbuffer.COLOR_GRAY)
    bb:blitFrom(self.image, x, y, 0, 0, self.width, self.height)
    bb:paintBorder(x, y, self.width, self.height, px(1), Blitbuffer.COLOR_BLACK)
end

function Cover:free()
    if self.image then self.image:free() end
    self.image = nil
end

--- "Page 3 of 34", a bar to jump with, and the percentage.
local PageRow = InputContainer:extend{ page = nil, width = nil }

function PageRow:init()
    self.dimen = Geom:new{ w = self.width, h = px(40) }
    self.text, self.percent = label("", 15), label("100%", 15)
    self.reserved = self.percent:getSize().w
    self.bar = ProgressWidget:new{
        width = self.width, height = px(8), percentage = 0, radius = px(4), margin_h = 0, margin_v = 0,
        bordersize = px(1), fillcolor = Blitbuffer.gray(0.75),
    }
    self.ges_events.TapBar = { GestureRange:new{ ges = "tap", range = function() return self.dimen end } }
end

function PageRow:paintTo(bb, x, y)
    self.dimen.x, self.dimen.y = x, y
    local number, total = self.page:number(), self.page:total()
    self.text:setText(total and T(_("Page %1 of %2"), number, total) or T(_("Page %1"), number))
    self.percent:setText(total and math.floor(number / total * 100 + 0.5) .. "%" or "")
    local function middle(h) return y + math.floor((self.dimen.h - h) / 2) end
    local text, percent = self.text:getSize(), self.percent:getSize()
    self.text:paintTo(bb, x, middle(text.h))
    self.percent:paintTo(bb, x + self.width - percent.w, middle(percent.h))
    local gap = px(14)
    self.bar.width = self.width - text.w - self.reserved - 2 * gap
    self.bar.percentage = total and number / total or 0
    self.bar:paintTo(bb, x + text.w + gap, middle(self.bar.height))
    if not total then return end
    -- Where the reader is. The grey of the bar alone is hard to see.
    local share, w, h = number / total, px(8), px(24)
    if BD.mirroredUILayout() then share = 1 - share end
    local left = self.bar.dimen.x + math.floor(share * (self.bar.width - w))
    bb:paintRect(left - px(2), middle(h), w + 2 * px(2), h, Blitbuffer.COLOR_WHITE)
    bb:paintRoundedRect(left, middle(h), w, h, Blitbuffer.COLOR_BLACK, px(3))
end

function PageRow:onTapBar(_, ges)
    local bar, total = self.bar.dimen, self.page:total()
    -- As high as the row, but not beyond its ends: on the texts beside it a tap would go to the first or last page.
    if total and bar and ges.pos.x >= bar.x and ges.pos.x < bar.x + bar.w then
        local share = (ges.pos.x - bar.x) / bar.w
        if BD.mirroredUILayout() then share = 1 - share end
        self.page:go(math.ceil(share * total))
    end
    return true
end

function PageRow:free()
    self.text:free()
    self.percent:free()
end

--- The title in the text, as in the name of a saved article. The browser only knows the address.
local function title_of(view)
    local text = view.markdown or ""
    local title = text:match("^Title: ([^\n]+)") or text:match("^%s*#%s+([^\n]+)") or view.title or ""
    return (title:gsub("[*_`]", ""):gsub("%c", " "))
end

--- Everything on the screen. Its children get events in order: what is on top, then the text.
local Page = InputContainer:extend{ view = nil, scroll = nil, box = nil, host = nil }

function Page:init()
    self.dimen = Geom:new{ x = 0, y = 0, w = Screen:getWidth(), h = Screen:getHeight() }
    self.foot_page = label("", 14)
    self.title = title_of(self.view)
    self.foot_title = label(self.title, 14)
    if not G_reader_settings:isTrue(HINT) then
        local mode = G_reader_settings:readSetting("activate_menu")
        self.hint = mode == "swipe" and _("Menu · Swipe down from top or up from bottom")
            or mode == "tap" and _("Tap top or bottom for menu")
            or _("Menu · Tap top or bottom, or swipe inward")
    end
    self[1] = self.scroll
    local function range() return self.dimen end
    self.ges_events = {
        TapPage = { GestureRange:new{ ges = "tap", range = range } },
        HoldPage = { GestureRange:new{ ges = "hold", range = range } },
        SwipePage = { GestureRange:new{ ges = "swipe", range = range } },
    }
    if Device:hasKeys() then
        self.key_events = {
            NextPage = { { Device.input.group.PgFwd } },
            PreviousPage = { { Device.input.group.PgBack } },
        }
    end
end

--- What follows the text can be on a page of its own, after those of the text.
function Page:number() return self.box.page_number + (self.after and 1 or 0) end

--- Nil while only the beginning is laid out.
function Page:total()
    if self.view.readingmode_rest then return end
    return self.box.page_count + (self.own_page and 1 or 0)
end

function Page:refresh() UIManager:setDirty(self.view, self.menu and "ui" or "partial") end

function Page:go(number)
    local count = self.box.page_count
    number = math.max(1, math.min(self:total() or count, number))
    if number == self:number() then return end
    self.after = number > count
    if self.box.page_number ~= math.min(number, count) then
        self.box:setPageNumber(math.min(number, count))
        self.box:freeBb()
    end
    self:refresh()
end

--- After the text

--- The article to suggest: { file, title, site }, or nil. And what is shown of it, to notice another one.
function Page:ask_next()
    local host = self.host
    local one = host.articles.next_unread and host.article("next_unread", self.view.readingmode_article)
    if not one or not one.file then return nil, "" end
    -- One that was read before can be put back in the list.
    local new = not require("readhistory"):getIndexByFile(one.file)
    return { file = one.file, title = one.title or "", site = one.site or "", new = new },
        table.concat({ one.file, one.title or "", one.site or "", tostring(new) }, "\n")
end

--- What comes below the last lines, or false when there is nothing to offer. This article
--- comes first: the title of the next one above the buttons looked like what they remove.
function Page:make_ending(next_one)
    local host, width = self.host, self.dimen.w - 2 * side()
    local buttons = {}
    if host.articles.remove then
        table.insert(buttons, { _("Remove"), function() self:remove() end })
    end
    if host.articles.finish then
        table.insert(buttons, { _("Finished"), function() self:leave("finish") end, true })
    end
    if #buttons == 0 then return false end
    local group = VerticalGroup:new{ align = "left", line(width), VerticalSpan:new{ width = px(14) } }
    table.insert(group, button_row(width, buttons))
    table.insert(group, VerticalSpan:new{ width = px(8) })
    table.insert(group, TextBoxWidget:new{
        text = _("Finished moves this article off Home. You can find it in History while it is saved. Remove deletes the saved copy."),
        face = Font:getFace("cfont", 14), width = width, fgcolor = Blitbuffer.gray(0.7),
    })
    if not next_one then return group end
    local function open() self:open(next_one.file) end
    -- As high without a picture, so that finding one moves nothing.
    local cover_width, height, gap = px(70), px(105), px(17)
    local cover = next_one.card and Cover:new{ image = next_one.card, width = cover_width, height = height }
    local room = cover and width - cover_width - gap or width
    local title = TextBoxWidget:new{
        text = next_one.title, face = Font:getFace("cfont", 20), bold = true, width = room,
        height = px(58), height_adjust = true, height_overflow_show_ellipsis = true,
    }
    -- Only as wide as its longest line: beside it the reader taps to turn pages.
    local widest = 0
    for __, text_line in ipairs(title.vertical_string_list or {}) do widest = math.max(widest, text_line.width or room) end
    local about = {}
    if next_one.site ~= "" then table.insert(about, next_one.site) end
    if next_one.new then table.insert(about, _("not opened yet")) end
    table.insert(group, VerticalSpan:new{ width = px(20) })
    table.insert(group, line(width))
    table.insert(group, VerticalSpan:new{ width = px(14) })
    table.insert(group, label(_("Open next in To Be Read"), 17, { bold = true, max_width = width }))
    table.insert(group, VerticalSpan:new{ width = px(10) })
    local row = HorizontalGroup:new{ align = "top" }
    if cover then
        table.insert(row, Tap:new{ callback = open, cover })
        table.insert(row, HorizontalSpan:new{ width = gap })
    end
    table.insert(row, LeftContainer:new{
        dimen = Geom:new{ w = room, h = height },
        VerticalGroup:new{ align = "left",
            Tap:new{ callback = open, width = widest > 0 and math.min(widest, room) or nil, title },
            VerticalSpan:new{ width = px(4) },
            label(table.concat(about, " · "), 14, { max_width = room }) },
    })
    table.insert(group, row)
    return group
end

--- Adds the picture of the next article, just before it is first drawn: most pages are not the last one.
--- Without a picture it looks again when the last page appears again: it may have been made meanwhile.
function Page:add_card(arriving)
    local next_one = self.next_one
    if not next_one or next_one.card or next_one.asked and not arriving then return end
    next_one.asked = true
    next_one.card = card_of(next_one.file, px(70), px(105))
    if not next_one.card then return end
    self.ending:free()
    self.ending = self:make_ending(next_one)
end

--- Finds out where the text ends and whether there is room below it. Only once all of
--- it is laid out and saved, and again when pictures or another font moved the end.
--- `arriving`: the last page is about to appear. Only then the suggestion can change: one
--- may have been downloaded meanwhile, but nothing may move under the reader's finger.
function Page:find_end(arriving)
    local view, box = self.view, self.box
    if view.readingmode_rest or not view.readingmode_article or not self.host.articles then return end
    if self.ending == nil or self.ending and arriving then
        local next_one, known = self:ask_next()
        if self.ending == nil or known ~= self.next_known then
            if self.ending then self.ending:free() end
            self.ending, self.next_known, self.next_one = self:make_ending(next_one), known, next_one
        end
    end
    if not self.ending then return end
    local moved = self.measured ~= box.document
    if moved then
        self.measured = box.document
        local last = box.document:openPage(box.page_count)
        local __, __, __, bottom = last:getUsedBBox()
        last:close()
        self.ending_y = math.ceil(bottom) + px(24)
    end
    local own_page = self.ending_y + self.ending:getSize().h > box.dimen.h
    if self.after and moved then -- stay at the end
        box:setPageNumber(box.page_count)
        box:freeBb()
        self.after = own_page
    end
    -- Not back onto the page of the text when a suggestion has gone.
    self.own_page = own_page or self.after
end

--- Whether the footer has to say that there is no saved copy.
function Page:not_saved() return self.view.readingmode_save_failed and true or false end

--- The page has been saved while it was on the screen, or that failed: now it has an ending, or a notice.
function Page:saved()
    if not self.box.document then return end
    local before, ended = self:total(), self:at_end()
    self:find_end()
    if self.menu then return end -- drawn when that closes
    if self:at_end() and not ended then
        UIManager:setDirty(self.view, "ui")
    elseif self:total() ~= before or self:not_saved() ~= self.noticed then
        local h = footer_height()
        UIManager:setDirty(self.view, "ui", Geom:new{ x = 0, y = self.dimen.h - h, w = self.dimen.w, h = h })
    end
end

-- What the buttons do

local function sorry(text) UIManager:show(require("ui/widget/infomessage"):new{ text = text }) end

function Page:open(file)
    if not self.host.article("open", file) then sorry(_("This saved article can't be opened.")) end
end

--- Finishes or removes the article, then closes it.
function Page:leave(action)
    local view, host = self.view, self.host
    local ok, done
    if action == "finish" then
        host.save_place(view)
        ok, done = pcall(host.articles.finish, view.readingmode_article, view.readingmode_url)
    else
        ok, done = pcall(host.articles.remove, view.readingmode_article, false, view.readingmode_url)
    end
    if not ok then
        logger.warn("readingmode:", action, "failed:", done)
        return sorry(_("That did not work."))
    end
    if done == false then
        return sorry(action == "finish" and _("Couldn't mark as finished. Try again.") or _("Couldn't remove the saved copy. Try again."))
    end
    -- Closing would file the reading place again. Home is brought up to date when it closes.
    view.readingmode_url = nil
    view:onClose()
end

function Page:remove()
    -- Until articles.lua can do it by itself, its own menu can.
    if not self.host.articles.remove then return self.host.article("page_menu", self.view) end
    UIManager:show(require("ui/widget/confirmbox"):new{
        text = T(_("Close “%1” and remove its saved copy?"), shorten(self.title, 120)),
        ok_text = _("Remove"),
        ok_callback = function() self:leave("remove") end,
    })
end

function Page:can_reload() return self.host.articles and self.view.readingmode_url and true or false end

function Page:reload()
    if self.host.articles.download_again then
        self.host.article("download_again", self.view.readingmode_url)
    else
        self.host.article("page_menu", self.view)
    end
end

--- After a full disk, for example.
function Page:save_again()
    self.host.article("save_retry", self.view)
    self:saved()
    if self:not_saved() then return sorry(_("This page could not be saved.")) end
    if self.menu then self:show_menu(nil) end -- the footer shows that it worked
end

--- The title, the address, what the menu's words mean, and the browser's Save button.
function Page:about()
    local view, articles = self.view, self.host.articles or {}
    local ButtonDialog = require("ui/widget/buttondialog")
    local meta, dialog = view.readingmode_article and view.readingmode_meta, nil
    local lines = { _("About this page"), shorten(self.title, 120) } -- SimpleUI cuts off a long first line
    if view.readingmode_url and view.readingmode_url ~= self.title then table.insert(lines, shorten(view.readingmode_url, 120)) end
    if self:not_saved() then
        table.insert(lines, _("This page could not be saved."))
    else
        table.insert(lines, meta and meta.saved and T(_("Saved copy from %1"), datetime.secondsToDateTime(meta.saved)) or _("This page is not saved."))
        if meta and meta.missing == "pictures" then table.insert(lines, _("The text was saved, but some pictures could not be saved.")) end
    end
    if view.readingmode_article then
        table.insert(lines, T(_("The last %1 opened articles are kept, and always those in Favorites. Bookmark keeps only the link."),
            G_reader_settings:readSetting("readingmode_articles") or 30)) -- as in articles.lua
    end
    if self:can_reload() then table.insert(lines, _("Reload downloads the page again and replaces the saved copy.")) end
    local buttons = { { {
        text = _("Save as a text file"), enabled = view.on_save ~= nil,
        callback = function() UIManager:close(dialog) view:handleSave() end,
    } } }
    if self:not_saved() and articles.save_retry then
        table.insert(buttons, 1, { {
            text = _("Try saving again"),
            callback = function() UIManager:close(dialog) self:save_again() end,
        } })
    end
    dialog = ButtonDialog:new{ title = table.concat(lines, "\n\n"), title_align = "center", buttons = buttons }
    UIManager:show(dialog)
end

--- Lays out the text again with the font, size and margins chosen now, at the same place.
function Page:restyle()
    local view, box, host = self.view, self.box, self.host
    if view.readingmode_rest then
        host.replace(view, view.readingmode_rest, "ui")
        if view.readingmode_rest or not box.document then return end
    end
    local place = view.readingmode_place
    -- From where the reader was before the first change, so that trying sizes does not drift.
    if not place or box.page_number ~= view.readingmode_page then
        place = { page = box.page_number, pages = box.page_count }
    end
    view.css = host.css()
    self.scroll.css = view.css
    view.readingmode_place = nil
    host.replace(view, self.scroll.html_body, "ui")
    if place.page > 1 then
        view.readingmode_place, view.readingmode_page = place, host.page_for(place, box.page_count)
        box:setPageNumber(view.readingmode_page)
    end
    self:show_menu("text") -- marks the new choice
end

-- The menu

--- The bar at the top and the panel at the bottom; the text stays visible between them.
local Menu = InputContainer:extend{}

function Menu:paintTo(bb, x, y)
    self[1]:paintTo(bb, x, y)
    self[2]:paintTo(bb, x, y + self.height - self[2]:getSize().h)
end

function Page:make_menu(kind)
    local view, host, width = self.view, self.host, self.dimen.w
    local inner = width - 2 * side()
    local function bar(...)
        return FrameContainer:new{ bordersize = 0, padding = 0, margin = 0, background = Blitbuffer.COLOR_WHITE,
            VerticalGroup:new{ align = "center", ... } }
    end
    local height, icon = px(52), px(24)
    local function icon_button(name, callback)
        return Tap:new{ callback = callback,
            CenterContainer:new{ dimen = Geom:new{ w = px(52), h = height }, IconWidget:new{ icon = name, width = icon, height = icon } } }
    end
    local room = width - 2 * px(52)
    local sign, gap = px(20), px(8) -- says that there is more behind the title
    local top = bar(
        HorizontalGroup:new{
            icon_button("chevron.left", function() view:handleBack() end),
            Tap:new{ callback = function() self:about() end,
                CenterContainer:new{ dimen = Geom:new{ w = room, h = height }, HorizontalGroup:new{
                    label(self.title, 18, { bold = true, max_width = room - sign - gap }),
                    HorizontalSpan:new{ width = gap },
                    IconWidget:new{ icon = "info", width = sign, height = sign },
                } } },
            icon_button("close", function() view:onClose() end),
        },
        line(width))
    local choices
    if kind == "text" then
        choices = VerticalGroup:new{ align = "left" }
        for i, setting in ipairs(host.choices) do
            local text, name, list = unpack(setting)
            local current, buttons = host.layout(name, list), {}
            for j, choice in ipairs(list) do
                buttons[j] = { choice[1], function()
                    if choice[2] == current then return end
                    G_reader_settings:saveSetting("readingmode_" .. name, choice[2])
                    self:restyle()
                end, choice[2] == current }
            end
            local first = px(86)
            if i > 1 then table.insert(choices, VerticalSpan:new{ width = px(8) }) end
            table.insert(choices, HorizontalGroup:new{
                LeftContainer:new{ dimen = Geom:new{ w = first, h = px(48) }, label(text, 15, { max_width = first - px(6) }) },
                button_row(inner - first, buttons, 15),
            })
        end
    else
        local function action(f) return function() self:show_menu(nil) f() end end
        choices = button_row(inner, {
            { _("Text"), function() self:show_menu("text") end },
            { _("Bookmark"), view.on_bookmark and action(function() view:handleBookmark() end) },
            { _("Reload"), self:can_reload() and action(function() self:reload() end) },
            { _("Remove"), host.articles and view.readingmode_article and action(function() self:remove() end) },
        })
    end
    local bottom = bar(line(width), VerticalSpan:new{ width = px(8) }, PageRow:new{ page = self, width = inner },
        VerticalSpan:new{ width = px(8) }, choices, VerticalSpan:new{ width = px(kind == "text" and 21 or 36) })
    return Menu:new{ height = self.dimen.h, top, bottom }
end

--- Shows the menu ("main" or "text"), or closes it when `kind` is nil.
function Page:show_menu(kind)
    local old = self.menu
    self.menu = kind and self:make_menu(kind)
    self:arrange()
    if old then old:free() end
    UIManager:setDirty(self.view, "ui")
end

-- Drawing and taps

function Page:at_end() return self.ending and self:number() == self:total() end

--- Who gets a tap first.
function Page:arrange()
    self[1], self[2] = self.scroll, nil
    local over = self.menu or self:at_end() and self.ending
    if over then self[1], self[2] = over, self.scroll end
end

function Page:paintTo(bb, x, y)
    self.dimen.x, self.dimen.y = x, y
    local function last() return self.after and "after" or self.box.page_number == self.box.page_count and "last" or nil end
    local arriving = last() and last() ~= self.last
    self:find_end(arriving)
    self.last = last()
    if self:at_end() then self:add_card(arriving) end
    self:arrange()
    local w, h, margin = self.dimen.w, self.dimen.h, px(27)
    bb:paintRect(x, y, w, h, Blitbuffer.COLOR_WHITE)
    if not self.after then self.scroll:paintTo(bb, x, y) end
    if self:at_end() then
        self.ending:paintTo(bb, x + side(), y + (self.after and px(27) or self.ending_y))
    end
    local total = self:total()
    self.foot_page:setText(total and T(_("%1 of %2"), self:number(), total) or tostring(self:number()))
    local size = self.foot_page:getSize()
    local foot = y + h - footer_height() + math.floor((px(30) - size.h) / 2)
    self.foot_page:paintTo(bb, x + w - margin - size.w, foot)
    self.noticed = self:not_saved()
    if self.hint and not self.hint_page and not self.noticed and not self.view.readingmode_partial then
        self.hint_page = self:number()
        G_reader_settings:saveSetting(HINT, true)
    elseif self.hint_page ~= self:number() then
        self.hint = nil -- the reader has turned a page
    end
    self.foot_title:setText(self.noticed and T(_("Not saved · %1"), self.title)
        or self.view.readingmode_partial and _("Only the beginning could be shown") or self.hint or self.title)
    self.foot_title:setMaxWidth(w - 2 * margin - size.w - px(20))
    self.foot_title:paintTo(bb, x + margin, foot)
    if self.menu then self.menu:paintTo(bb, x, y) end
end

-- The places to tap are those of KOReader's books, with their settings: both of a book's menus,
-- at the top and at the bottom, are one here.
local function inside(pos, x, y, w, h)
    -- Like GestureRange and Geom:contains, include a point on the far boundary.
    local width, height = Screen:getWidth(), Screen:getHeight()
    x, y = x * width, y * height
    return w > 0 and h > 0 and pos.x >= x and pos.x <= x + w * width and pos.y >= y and pos.y <= y + h * height
end

-- Test the direction as well as the position: custom top and bottom zones can overlap.
local menu_zones = {
    { "DTAP_ZONE_MENU", "south" }, { "DTAP_ZONE_MENU_EXT", "south" },
    { "DTAP_ZONE_CONFIG", "north" }, { "DTAP_ZONE_CONFIG_EXT", "north" },
}
local function menu_area(pos, direction)
    local mode = G_reader_settings:readSetting("activate_menu")
    if (direction and mode == "tap") or (not direction and mode == "swipe") then return false end
    local enabled = false
    for _, entry in ipairs(menu_zones) do
        local zone = G_defaults:readSetting(entry[1])
        if zone and zone.w > 0 and zone.h > 0 and zone.x < 1 and zone.y < 1
                and zone.x + zone.w > 0 and zone.y + zone.h > 0 then
            enabled = true
            if (not direction or direction == entry[2]) and inside(pos, zone.x, zone.y, zone.w, zone.h) then return true end
        end
    end
    -- On a touch-only device the menu is also the way out. Keep the footer if all zones are disabled.
    return not enabled and direction ~= "south" and pos.y >= Screen:getHeight() - footer_height()
end

-- Use only single light actions from the reader's gesture profile. Dispatching arbitrary
-- actions here could operate on a different book behind the article.
local light_actions = {
    toggle_frontlight = "onToggleFrontlight",
    increase_frontlight = "onIncreaseFlIntensity", decrease_frontlight = "onDecreaseFlIntensity",
    increase_frontlight_warmth = "onIncreaseFlWarmth", decrease_frontlight_warmth = "onDecreaseFlWarmth",
}
local light_zones = {
    tap = {
        { "DTAP_ZONE_BOTTOM_LEFT", "tap_left_bottom_corner" }, { "DTAP_ZONE_BOTTOM_RIGHT", "tap_right_bottom_corner" },
        { "DTAP_ZONE_TOP_LEFT", "tap_top_left_corner" }, { "DTAP_ZONE_TOP_RIGHT", "tap_top_right_corner" },
    },
    swipe = {
        { "DSWIPE_ZONE_LEFT_EDGE", "one_finger_swipe_left_edge_" },
        { "DSWIPE_ZONE_RIGHT_EDGE", "one_finger_swipe_right_edge_" },
    },
}
local function light_gesture(ges)
    local reader, files = package.loaded["apps/reader/readerui"], package.loaded["apps/filemanager/filemanager"]
    local ui = reader and reader.instance or files and files.instance
    local data = ui and ui.gestures and ui.gestures.data
    local profile = data and data.gesture_reader
    if not profile or not ui.devicelistener then return end
    local direction = ges.direction
    local suffix = direction and (direction == "north" and "up" or "down") or ""
    for _, entry in ipairs(direction and light_zones.swipe or light_zones.tap) do
        local action = profile[entry[2] .. suffix]
        if type(action) == "table" then
            local key, value = next(action)
            local handle = light_actions[key] and ui.devicelistener[light_actions[key]]
            local z = handle and not next(action, key) and G_defaults:readSetting(entry[1])
            if z and inside(ges.pos, z.x, z.y, z.w, z.h) then
                -- A device error must not replace the article with the fallback viewer.
                local ok, err = pcall(handle, ui.devicelistener, value == 0 and ges or value)
                if not ok then logger.warn("readingmode: light control failed:", err) end
                return true
            end
        end
    end
end

function Page:onHoldPage(_, ges)
    if not self.menu and menu_area(ges.pos) then
        self:show_menu("main")
        return true
    end
end

function Page:onTapPage(_, ges)
    if self.menu then
        for __, bar in ipairs(self.menu) do
            if bar.dimen and ges.pos:intersectWith(bar.dimen) then return true end -- between its buttons
        end
        self:show_menu(nil)
        return true
    end
    if light_gesture(ges) then return true end
    if menu_area(ges.pos) then
        self:show_menu("main")
        return true
    end
    if G_reader_settings:isTrue("page_turns_disable_tap") then return true end
    -- Use the default for new books. getTapZones already accounts for the UI direction.
    local forward, backward = require("apps/reader/modules/readerview").getTapZones{
        inverse_reading_order = G_reader_settings:isTrue("inverse_reading_order"),
    }
    local function on(zone) return inside(ges.pos, zone.ratio_x, zone.ratio_y, zone.ratio_w, zone.ratio_h) end
    if on(forward) then
        self:turn(true)
    elseif on(backward) then
        self:turn(false)
    end
    return true
end

function Page:onSwipePage(_, ges)
    local direction = ges.direction
    if self.menu then
        self:show_menu(nil)
    elseif direction == "west" or direction == "east" then
        if not G_reader_settings:isTrue("page_turns_disable_swipe") then self:turn(direction == "west", true) end
    elseif direction == "north" or direction == "south" then
        if light_gesture(ges) then return true end
        if menu_area(ges.pos, direction) then self:show_menu("main") end
    end
    return true
end

--- `sideways`: also in languages that turn pages the other way.
function Page:turn(forward, sideways)
    if sideways and G_reader_settings:isTrue("inverse_reading_order") ~= BD.mirroredUILayout() then forward = not forward end
    self:go(self:number() + (forward and 1 or -1))
end

function Page:onNextPage() self:turn(true) return true end
function Page:onPreviousPage() self:turn(false) return true end

--- The text frees itself. The rest may not be among the children now.
function Page:onCloseWidget()
    for __, widget in ipairs{ self.menu or self.foot_page, self.ending or self.foot_page, self.foot_page, self.foot_title } do
        widget:free()
    end
end

-- A failure in here must not close KOReader or leave the reader stuck.
for __, name in ipairs{ "paintTo", "go", "show_menu", "restyle", "about", "saved", "save_again", "onTapPage", "onHoldPage", "onSwipePage" } do
    local original = Page[name]
    Page[name] = function(self, ...)
        if self.failed then return true end
        local ok, result = pcall(original, self, ...)
        if ok then return result end
        self.failed = true
        logger.warn("readingmode: full-screen view failed:", result)
        UIManager:nextTick(self.host.plain, self.view)
        return true
    end
end

-- For main.lua

--- Gives the text the whole screen. `options` are those of the browser's text widget.
function M.prepare(options)
    options.width, options.height = Screen:getWidth(), Screen:getHeight() - footer_height()
    options.scroll_bar_width, options.text_scroll_span = 0, 0
end

--- Changes a viewer that was just made. Fails when it is not as expected.
function M.build(view, host)
    local scroll = view.scroll_widget
    local box = scroll.htmlbox_widget
    for __, name in ipairs{ "handleBack", "handleSave", "handleBookmark", "onClose", "onLinkTapped" } do
        assert(type(view[name]) == "function", name .. " is missing")
    end
    for __, name in ipairs{ "setPageNumber", "freeBb", "onTapText" } do
        assert(type(box[name]) == "function", name .. " is missing")
    end
    assert(box.document and box.page_count and box.page_number, "no pages")
    assert(box.dimen.w == Screen:getWidth() and box.dimen.h == Screen:getHeight() - footer_height(), "another size")
    local page = Page:new{ view = view, scroll = scroll, box = box, host = host }
    -- The text without its scroll bar. Links still come first; taps beside them are ours.
    scroll[1], scroll.dimen = box, Geom:new{ x = 0, y = 0, w = box.dimen.w, h = box.dimen.h }
    scroll.ges_events, scroll.key_events = {}, {}
    local follow = box.onTapText
    box.onTapText = function(...)
        if not page.menu and not page.after then return follow(...) end
    end
    view[1], view.button_table = page, nil -- without buttons the viewer has none to update
    view.readingmode_full = page
end

return M
