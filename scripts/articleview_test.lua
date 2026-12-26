-- Runs the full-screen article view (readingmode.koplugin/articleview.lua) with stand-ins for KOReader.
-- Usage (LuaJIT): luajit articleview_test.lua PLUGINS_DIR
local dir = arg[1]
local W, H = 1000, 1500
local updates, windows, soon, warned, mirrored = {}, {}, {}, nil, false

-- Widgets that know a size and their children, and draw nothing.
local Class = {}
function Class:extend(o) o = o or {} o.__index = o return setmetatable(o, self) end
function Class:new(o)
    o = setmetatable(o or {}, self)
    if self.takes_taps then o.ges_events, o.key_events = {}, {} end
    if o.init then o:init() end
    return o
end
Class.__index = Class
local Geom = {}
Geom.__index = Geom
function Geom:new(o) o.x, o.y, o.w, o.h = o.x or 0, o.y or 0, o.w or 0, o.h or 0 return setmetatable(o, Geom) end
function Geom:intersectWith(b) return self.x < b.x + b.w and self.x + self.w > b.x and self.y < b.y + b.h and self.y + self.h > b.y or self.x >= b.x and self.x < b.x + b.w and self.y >= b.y and self.y < b.y + b.h end
local Widget = Class:extend{}
function Widget:getSize()
    if self.dimen then return Geom:new{ w = self.dimen.w, h = self.dimen.h } end
    local w, h = self.width or 0, self.height or 0
    for _, c in ipairs(self) do
        local s = c:getSize()
        if self.row then w, h = w + s.w, math.max(h, s.h) else w, h = math.max(w, s.w), h + s.h end
    end
    return Geom:new{ w = w, h = h }
end
function Widget:paintTo(bb, x, y)
    self.drawn = (self.drawn or 0) + 1
    if self.dimen then self.dimen.x, self.dimen.y = x, y end
    for _, c in ipairs(self) do
        c:paintTo(bb, x, y)
        local s = c:getSize()
        if self.row then x = x + s.w else y = y + s.h end
    end
end
function Widget:free() self.freed = true end
local Text = Widget:extend{}
function Text:getSize() return Geom:new{ w = #self.text * 10, h = 20 } end
function Text:setText(text) self.text = text end
function Text:setMaxWidth(w) self.max_width = w end
local function window(kind) return Widget:extend{ kind = kind } end

local mods = {
    device = { hasKeys = function() return false end, input = { group = {} }, screen = {
        scaleBySize = function(_, n) return math.floor(n * 2) end, getWidth = function() return W end, getHeight = function() return H end } },
    ["ui/bidi"] = { mirroredUILayout = function() return mirrored end },
    ["ffi/blitbuffer"] = { gray = function(n) return n end }, ["ffi/util"] = { template = function(s, ...) local t = { ... } return (s:gsub("%%(%d)", function(n) return tostring(t[tonumber(n)]) end)) end },
    ["ui/font"] = { getFace = function() return {} end }, ["ui/geometry"] = Geom, ["ui/gesturerange"] = Class:extend{},
    ["ui/widget/container/inputcontainer"] = Widget:extend{ takes_taps = true },
    ["ui/widget/horizontalgroup"] = Widget:extend{ row = true }, ["ui/widget/widget"] = Widget,
    ["ui/widget/textwidget"] = Text, ["ui/widget/textboxwidget"] = Text,
    ["ui/widget/confirmbox"] = window("confirm"), ["ui/widget/infomessage"] = window("info"), ["ui/widget/buttondialog"] = window("dialog"),
    ["ui/uimanager"] = {
        setDirty = function(_, _, how, region) table.insert(updates, region and how .. " part" or how) end,
        show = function(_, w) table.insert(windows, w) end, close = function() table.remove(windows) end,
        nextTick = function(_, f, ...) local a = { ... } table.insert(soon, function() f(unpack(a)) end) end,
    },
    datetime = { secondsToDateTime = function(n) return "day " .. n end },
    readhistory = { getIndexByFile = function(_, f) return f == "/a/old" and 3 or nil end },
    logger = { warn = function(...) local t = { ... } for i = 1, #t do t[i] = tostring(t[i]) end warned = table.concat(t, " ") end },
    gettext = function(s) return s end,
}
mods["ui/widget/progresswidget"] = Widget:extend{ paintTo = function(self, _, x, y) self.dimen = Geom:new{ x = x, y = y, w = self.width, h = self.height } end }
for _, n in ipairs{ "container/centercontainer", "container/framecontainer", "container/leftcontainer", "horizontalspan", "iconwidget", "linewidget", "verticalgroup", "verticalspan" } do mods["ui/widget/" .. n] = mods["ui/widget/" .. n] or Widget:extend{} end
for name, m in pairs(mods) do package.preload[name] = function() return m end end
-- Where KOReader's books take taps: its default settings, and what its book view makes of them.
local zones = {
    DTAP_ZONE_MENU = { x = 0, y = 0, w = 1, h = 1/8 }, DTAP_ZONE_MENU_EXT = { x = 1/4, y = 0, w = 2/4, h = 1/5 },
    DTAP_ZONE_CONFIG = { x = 0, y = 7/8, w = 1, h = 1/8 }, DTAP_ZONE_CONFIG_EXT = { x = 1/4, y = 4/5, w = 2/4, h = 1/5 },
    DTAP_ZONE_BOTTOM_LEFT = { x = 0, y = 7/8, w = 1/8, h = 1/8 }, DTAP_ZONE_BOTTOM_RIGHT = { x = 7/8, y = 7/8, w = 1/8, h = 1/8 },
    DSWIPE_ZONE_LEFT_EDGE = { x = 0, y = 0, w = 1/8, h = 1 }, DSWIPE_ZONE_RIGHT_EDGE = { x = 7/8, y = 0, w = 1/8, h = 1 },
}
G_defaults = { readSetting = function(_, name) return assert(zones[name], name) end }
local back_width = 1/4
package.preload["apps/reader/modules/readerview"] = function() return { getTapZones = function(self)
    assert(self.inverse_reading_order == G_reader_settings:isTrue("inverse_reading_order"))
    local forward, backward = { ratio_x = back_width, ratio_y = 0, ratio_w = 1 - back_width, ratio_h = 1 }, { ratio_x = 0, ratio_y = 0, ratio_w = back_width, ratio_h = 1 }
    if mirrored ~= self.inverse_reading_order then forward.ratio_x, backward.ratio_x = 0, 1 - back_width end
    return forward, backward
end } end
-- KOReader's store of pictures: `store.card` is ready, `store.fails` when it is locked.
local store = { asked = 0, closed = 0, openDbConnection = function(self) self.db_conn = { set_busy_timeout = function(_, ms) self.wait = ms end } end }
function store:getBookInfo(file, cover) self.asked = self.asked + 1 assert(cover and file:find("^/a/") and self.wait <= 200, "waits too long") if self.fails then error("database is locked") end return self.card and { cover_bb = self.card } end
function store:closeDbConnection() self.closed = self.closed + 1 if self.fails == "twice" then error("again") end end
package.preload.bookinfomanager = function() return store end
package.preload["ui/renderimage"] = function() return { scaleBlitBuffer = function(_, bb, w, h, free) assert(bb == store.card and free) return { w = w, h = h, free = function(self) self.freed = true end } end } end
local settings = {}
G_reader_settings = { readSetting = function(_, k) return settings[k] end, saveSetting = function(_, k, v) settings[k] = v end, isTrue = function(_, k) return settings[k] == true end }
local canvas_mark, canvas_image
local canvas = { blitFrom = function(_, image) assert(not image.freed) canvas_image = image end, paintRect = function() end, paintBorder = function() end, paintRoundedRect = function(_, x, _, w) canvas_mark = { x = x, w = w } end }

local View = dofile(dir .. "/readingmode.koplugin/articleview.lua")

-- A viewer as the browser makes it, with a text of `pages` pages that ends at `bottom` on the last one.
local calls, functions, host
local function call(name) return function(...) table.insert(calls, name) if functions[name] then return functions[name](...) end end end
local function make(pages, bottom, more)
    calls, functions, updates, windows, soon, warned = {}, {}, {}, {}, {}, nil
    local options = { width = 900, height = 1200, scroll_bar_width = 20 }
    View.prepare(options)
    local function document() return { openPage = function(_, n) assert(n == pages) return { getUsedBBox = function() return 0, 0, 500, bottom end, close = function() end } end } end
    local box = Widget:new{ dimen = Geom:new{ w = options.width, h = options.height }, document = document(), page_count = pages, page_number = 1 }
    function box:setPageNumber(n) self.page_number = n end
    function box:freeBb() self.redrawn = (self.redrawn or 0) + 1 end
    function box:onTapText() return self.link end
    local scroll = Widget:new{ htmlbox_widget = box, html_body = "body", ges_events = { ScrollText = {} }, key_events = {} }
    local view = { title = "example.org/page", markdown = "Title: The *walk*\n\nText", scroll_widget = scroll, button_table = {}, on_bookmark = true, on_save = true,
        readingmode_url = "http://example.org/page", readingmode_article = "/a/this", readingmode_meta = { saved = 7 } }
    for _, n in ipairs{ "handleBack", "handleSave", "handleBookmark", "onClose", "onLinkTapped" } do view[n] = call(n) end
    host = {
        articles = { finish = call("finish"), remove = call("remove"), open = call("open"), download_again = call("download_again"),
            next_unread = function() return { file = "/a/next", title = "Next one", site = "example.org" } end },
        choices = { { "Size", "size", { { "100%", 1 }, { "130%", 1.3 } } } }, layout = function(name) return settings["readingmode_" .. name] or 1 end,
        css = function() return "css" end, save_place = call("save_place"), plain = call("plain"),
        page_for = function(place, count) return math.max(1, math.floor(place.page / place.pages * count + 0.5)) end,
        replace = function(v, _, how) table.insert(calls, "replace") pages = v.new_pages or pages box.page_count, box.page_number, box.document = pages, 1, document() v.readingmode_rest = nil updates[#updates + 1] = how end,
    }
    host.article = function(name, ...) return host.articles[name] and host.articles[name](...) end
    for k, v in pairs(more or {}) do view[k] = v end
    View.build(view, host)
    local page = view.readingmode_full
    page:paintTo(canvas, 0, 0)
    updates = {}
    return page, view, box
end
local function at(x, y) return nil, { pos = Geom:new{ x = x, y = y } } end
local function swipe(page, d, y, x) page:onSwipePage(nil, { ges = "swipe", direction = d, distance = 150, pos = { x = x or 100, y = y or 700 } }) end
local function where(page) local n = updates updates = {} page:paintTo(canvas, 0, 0) return page:number(), table.concat(n, ",") end
local function expect(page, number, how, what) local n, u = where(page) assert(n == number and u == how, ("%s: page %s, updates '%s'"):format(what, n, u)) end
--- The callback behind a text on the screen.
local function find(w, text, cb)
    cb = w.callback or cb
    if w.text == text then return cb or false end
    for _, c in ipairs(w) do local f = find(c, text, cb) if f ~= nil then return f end end
end
local function did(...) local want = table.concat({ ... }, " ") local got = table.concat(calls, " ") calls = {} assert(got == want, "called: " .. got .. " instead of: " .. want) end

-- Show the new hint once even on upgrade. A warning takes priority without using it up.
settings.readingmode_hint_shown = true
make(10, 300, { readingmode_save_failed = true })
assert(not settings.readingmode_menu_hint_shown)
for mode, hint in pairs{ swipe = "Menu · Swipe down from top or up from bottom", tap = "Tap top or bottom for menu" } do
    settings.activate_menu = mode
    assert(make(10, 300).foot_title.text == hint)
    settings.activate_menu, settings.readingmode_menu_hint_shown = nil, nil
end
local page, view, box = make(10, 300)
assert(page.foot_title.text == "Menu · Tap top or bottom, or swipe inward" and settings.readingmode_menu_hint_shown and page.foot_page.text == "1 of 10")
page:show_menu("main") where(page) page:show_menu(nil) where(page) assert(page.foot_title.text:find("Tap top or bottom", 1, true))
page:onTapPage(at(900, 700)) expect(page, 2, "partial", "no update more with the hint") assert(page.foot_title.text == "The walk")

-- Layout and page turns: one update each
page, view, box = make(10, 300)
assert(box.dimen.w == W and box.dimen.h == H - 72 and view.button_table == nil and view[1] == page and not next(view.scroll_widget.ges_events))
assert(page.foot_title.text == "The walk" and page.foot_page.text == "1 of 10")
page:onTapPage(at(900, 700)) expect(page, 2, "partial", "tap right")
swipe(page, "west") expect(page, 3, "partial", "swipe left")
swipe(page, "north") expect(page, 3, "", "swipe up")
page:onTapPage(at(100, 700)) expect(page, 2, "partial", "tap left")
swipe(page, "east") expect(page, 1, "partial", "swipe right")
swipe(page, "south") expect(page, 1, "", "swipe down")
page:onTapPage(at(100, 700)) expect(page, 1, "", "nothing before page 1")
mirrored = true page:onTapPage(at(100, 700)) expect(page, 2, "partial", "right to left") mirrored = false
page:go(99) expect(page, 10, "partial", "last page") page:onTapPage(at(900, 700)) expect(page, 10, "", "nothing after it")

-- The menu opens where a book's two menus do. Check both sides of each boundary.
local top, bottom = math.ceil(H / 8), math.ceil(H * 7 / 8)
local menu_at = { {0, 0}, {W - 1, 0}, {0, top - 1}, {W - 1, top - 1}, {250, 299}, {749, 299}, {250, 1200}, {749, 1200}, {0, bottom}, {W - 1, bottom}, {0, H - 1}, {W - 1, H - 1} }
for _, pos in ipairs(menu_at) do
    for _, how in ipairs{ "onTapPage", "onHoldPage" } do
        page[how](page, at(unpack(pos))) assert(page.menu) expect(page, 10, "ui", "open menu")
        swipe(page, "south", 0) assert(not page.menu) expect(page, 10, "ui", "dismiss menu")
    end
end
-- Between them the left quarter goes back, and all the rest forward.
page:go(5) where(page)
for _, pos in ipairs{ {0, top}, {249, top}, {249, 299}, {249, 700}, {0, bottom - 1} } do
    page:onTapPage(at(unpack(pos))) expect(page, 4, "partial", "back") page:go(5) where(page)
end
for _, pos in ipairs{ {250, 301}, {500, 700}, {751, top}, {W - 1, top}, {749, 1199}, {W - 1, bottom - 1} } do
    page:onHoldPage(at(unpack(pos))) assert(not page.menu) expect(page, 5, "", "slow press in the text")
    page:onTapPage(at(unpack(pos))) expect(page, 6, "partial", "forward") page:go(5) where(page)
end
mirrored = true
page:onTapPage(at(750, 700)) expect(page, 6, "partial", "forward, right to left") page:onTapPage(at(751, 700)) expect(page, 5, "partial", "back, right to left")
page:onTapPage(at(0, bottom)) assert(page.menu) page:onHoldPage(at(0, 0)) assert(page.menu) expect(page, 5, "ui", "hold leaves the menu open")
page:show_menu(nil) where(page) mirrored = false
-- What the reader sets for books counts here too.
back_width = 1/2 page:onTapPage(at(499, 700)) expect(page, 4, "partial", "other setting") page:onTapPage(at(500, 700)) expect(page, 5, "partial", "other setting") back_width = 1/4
zones.DTAP_ZONE_MENU.h = 1/4 page:onTapPage(at(0, 374)) assert(page.menu) page:show_menu(nil) where(page) zones.DTAP_ZONE_MENU.h = 1/8
-- Only sideways swipes turn pages. An inward swipe can begin in either extension.
for _, one in ipairs{ { "south", top - 1 }, { "north", bottom } } do
    swipe(page, one[1], one[2]) assert(page.menu) expect(page, 5, "ui", "swipe to the menu") swipe(page, one[1], one[2]) assert(not page.menu) where(page)
end
swipe(page, "south", 300, 750) assert(page.menu) page:show_menu(nil) where(page)
swipe(page, "north", 1200, 250) assert(page.menu) page:show_menu(nil) where(page)
swipe(page, "south", top) expect(page, 5, "", "down in the text") swipe(page, "north", bottom - 1) expect(page, 5, "", "up in the text")
swipe(page, "south", bottom) expect(page, 5, "", "down at the bottom") swipe(page, "north", 0) expect(page, 5, "", "up at the top")
swipe(page, "west", 0) expect(page, 6, "partial", "sideways at the top") swipe(page, "east", H - 1) expect(page, 5, "partial", "sideways at the bottom")
settings.inverse_reading_order = true
page:onTapPage(at(100, 700)) expect(page, 6, "partial", "inverse tap")
swipe(page, "west") expect(page, 5, "partial", "inverse swipe")
mirrored = true
page:onTapPage(at(100, 700)) expect(page, 4, "partial", "inverse and mirrored tap")
swipe(page, "west") expect(page, 5, "partial", "inverse and mirrored swipe")
mirrored, settings.inverse_reading_order = false, nil
settings.activate_menu = "swipe"
page:onHoldPage(at(500, 5)) assert(not page.menu)
page:onTapPage(at(500, 5)) expect(page, 6, "partial", "swipe only: tap falls through")
settings.page_turns_disable_swipe = true
swipe(page, "west") expect(page, 6, "", "no swipe turns")
swipe(page, "south", 0) assert(page.menu) page:show_menu(nil) where(page)
settings.activate_menu, settings.page_turns_disable_tap = "tap", true
swipe(page, "north", H - 1) expect(page, 6, "", "tap only")
page:onTapPage(at(500, 700)) expect(page, 6, "", "no tap turns")
page:onTapPage(at(500, 10)) assert(page.menu) page:show_menu(nil) where(page)
settings.activate_menu, settings.page_turns_disable_tap, settings.page_turns_disable_swipe = nil, nil, nil
zones.DTAP_ZONE_MENU.h = 1
swipe(page, "north", H - 1) assert(page.menu) page:show_menu(nil) where(page)
zones.DTAP_ZONE_MENU.h = 1/8
for k, z in pairs(zones) do if k:find("^DTAP_ZONE_[MC]") then z.old, z.h = z.h, 0 end end
page:onTapPage(at(500, H - 1)) assert(page.menu, "way out with empty zones") page:show_menu(nil) where(page)
for _, z in pairs(zones) do if z.old then z.h, z.old = z.old, nil end end

-- Only a single assigned light action may reach the underlying device listener.
do
    local profile = {
        one_finger_swipe_left_edge_up = { increase_frontlight = 0 },
        one_finger_swipe_right_edge_down = { decrease_frontlight_warmth = 3 },
        tap_left_bottom_corner = { toggle_frontlight = true }, tap_top_left_corner = { toggle_page_flipping = true },
    }
    local listener = { onToggleFrontlight = call("light"), onIncreaseFlIntensity = call("brighter"), onDecreaseFlWarmth = call("cooler") }
    local fm = "apps/filemanager/filemanager"
    local previous = package.loaded[fm]
    package.loaded[fm] = { instance = { gestures = { data = { gesture_reader = profile } }, devicelistener = listener } }
    functions.brighter = function(_, g) assert(g.distance == 150 and g.direction == "north") end
    functions.cooler = function(_, n) assert(n == 3) end
    swipe(page, "north", H - 1, 0) swipe(page, "south", 10, W - 1) page:onTapPage(at(0, H - 1))
    did("brighter", "cooler", "light") assert(not warned) expect(page, 6, "", "light before menu")
    profile.tap_right_bottom_corner, profile.tap_left_bottom_corner = profile.tap_left_bottom_corner, nil
    page:onTapPage(at(W - 1, H - 1)) did("light")
    profile.one_finger_swipe_left_edge_up.settings = { show_as_quickmenu = true }
    swipe(page, "north", H - 1) assert(page.menu) did()
    swipe(page, "south", 0, W - 1) assert(not page.menu) did()
    page:onTapPage(at(10, 10)) assert(page.menu) page:show_menu(nil) where(page) did()
    functions.light = function() error("light unavailable") end
    page:onTapPage(at(W - 1, H - 1)) did("light")
    assert(warned:find("light unavailable") and not page.failed and #soon == 0) warned = nil
    package.loaded[fm] = previous
end
page:go(10) where(page) assert(page.ges_events.HoldPage[1].ges == "hold")

-- Links come first, but not through the menu
box.link = true assert(box:onTapText(at(20, 20)) and box:onTapText(at(500, 700)))
page:onTapPage(at(500, 100)) assert(page.menu and not box:onTapText())
assert(page[1] == page.menu and page[2] == view.scroll_widget)
where(page) page:onTapPage(at(900, 700)) assert(not page.menu) expect(page, 10, "ui", "closing the menu turns no page") assert(box:onTapText())

-- The menu
page:show_menu("main") where(page)
local bar = page.menu[2][1][3]
bar:onTapBar(nil, { pos = { x = bar.bar.dimen.x + bar.bar.dimen.w / 2 } }) expect(page, 5, "ui", "page bar") assert(bar.text.text == "Page 5 of 10" and bar.percent.text == "50%")
local ends = bar.bar.dimen
assert(canvas_mark.x > ends.x and canvas_mark.x + canvas_mark.w <= ends.x + ends.w, "position marker")
for _, x in ipairs{ ends.x - 1, 5, ends.x + ends.w, W - 5 } do assert(bar:onTapBar(nil, { pos = { x = x } })) expect(page, 5, "", "beside the bar") end
bar:onTapBar(nil, { pos = { x = ends.x } }) expect(page, 1, "ui", "left end") bar:onTapBar(nil, { pos = { x = bar.bar.dimen.x + bar.bar.dimen.w - 1 } }) expect(page, 10, "ui", "right end")
assert(canvas_mark.x + canvas_mark.w <= bar.bar.dimen.x + bar.bar.dimen.w and bar.dimen.h == 80, "marker at the end, tall row")
find(page.menu, "Bookmark")() did("handleBookmark") assert(not page.menu)
page:show_menu("main") find(page.menu, "Reload")() did("download_again")
page:show_menu("main") page.menu[1][1][1][1].callback() page.menu[1][1][1][3].callback() did("handleBack", "onClose")
find(page.menu, "The walk")() assert(windows[1].title:find("http://example.org/page", 1, true) and windows[1].title:find("day 7") and windows[1].title:find("Favorites") and windows[1].title:find("Reload downloads") and #windows[1].buttons == 1) windows[1].buttons[1][1].callback() did("handleSave")
find(page.menu, "Remove")() did() assert(windows[1].text:find("“The walk”", 1, true)) windows[1].ok_callback() did("remove", "onClose") assert(view.readingmode_url == nil)

-- Another size keeps the place, also after trying several
page, view, box = make(10, 300) page:go(6) page:show_menu("text")
view.new_pages = 20 find(page.menu, "130%")() assert(settings.readingmode_size == 1.3 and page:number() == 12 and view.css == "css")
view.new_pages = 10 find(page.menu, "100%")() assert(page:number() == 6 and page.menu) did("replace", "replace")
find(page.menu, "100%")() did()

-- The end: with room, without, and what the buttons do
assert(not page:at_end()) page:go(10) assert(page:at_end() and page.ending_y == 348 and not page.own_page and find(page.ending, "example.org · not opened yet") == false)
page:show_menu(nil) where(page) assert(page[1] == page.ending)
find(page.ending, "Next one")() did("open") assert(windows[1].kind == "info") -- it says when that fails
find(page.ending, "Finished")() did("save_place", "finish", "onClose")
page, view, box = make(3, 1300) assert(page:total() == 4)
page:go(3) where(page) assert(not page:at_end()) page:onTapPage(at(900, 700)) expect(page, 4, "partial", "to the extra page") box.link = true assert(page:at_end() and box.page_number == 3 and not box:onTapText())
page:onTapPage(at(100, 1200)) expect(page, 3, "partial", "and back") assert(box:onTapText())
page:go(4) where(page) view.new_pages = 5 host.replace(view, "", "ui") box.page_number = 3 expect(page, 6, "ui", "pictures moved the end: still there")
page, view = make(3, 300) functions.finish = function() error("no") end find(page.ending, "Finished")() did("save_place", "finish") assert(view.readingmode_url and windows[1].kind == "info")

-- Finished could not be written: the page stays
page, view = make(3, 300) functions.finish = function() return false end find(page.ending, "Finished")() did("save_place", "finish") assert(view.readingmode_url and windows[1].text:find("Try again"))
functions.finish = function() return true end find(page.ending, "Finished")() did("save_place", "finish", "onClose")

-- The saved copy could not be removed: the page stays
page, view = make(3, 300) functions.remove = function() return false end page:remove() windows[1].ok_callback() did("remove") assert(view.readingmode_url and windows[#windows].kind == "info" and windows[#windows].text == "Couldn't remove the saved copy. Try again.")
for _, answer in ipairs{ "none", true } do page, view = make(3, 300) functions.remove = function() if answer == true then return true end end page:remove() windows[1].ok_callback() did("remove", "onClose") end

-- Long titles and addresses leave room for the buttons, with whole characters
page, view = make(3, 300, { markdown = "Title: " .. ("\226\130\172"):rep(3000) .. "\n\nText", readingmode_url = "http://example.org/" .. ("\195\169"):rep(3000) }) page:remove()
assert(windows[1].text == "Close “" .. ("\226\130\172"):rep(119) .. "…” and remove its saved copy?") windows = {} page:about()
assert(windows[1].title:find("http://example.org/" .. ("\195\169"):rep(100) .. "…\n", 1, true) and windows[1].title:find("\n" .. ("\226\130\172"):rep(119) .. "…\n", 1, true) and #windows[1].title < 1100 and windows[1].title:find("last 30 opened"))
assert(#view.readingmode_url > 6000 and #page.title > 6000) windows, settings.readingmode_articles = {}, 12 page:about() assert(windows[1].title:find("last 12 opened") and windows[1].title:find("Bookmark keeps only the link")) settings.readingmode_articles = nil

-- This article comes first. Only the cover and the title open the next one.
local function order(w, list) for _, c in ipairs(w) do if c.text then list[#list + 1] = c.text end order(c, list) end return list end
page = make(3, 300) local texts = order(page.ending, {})
assert(texts[1] == "Remove" and texts[2] == "Finished" and texts[3]:find("^Finished moves") and texts[4] == "Open next in To Be Read" and texts[5] == "Next one" and texts[6] == "example.org · not opened yet" and #texts == 6)
assert(not find(page.ending, "example.org · not opened yet") and not find(page.ending, "Open next in To Be Read"))
local function taps(w, list) if w.callback then list[#list + 1] = w end for _, c in ipairs(w) do taps(c, list) end return list end
assert(#taps(page.ending, {}) == 3) local height = page.ending:getSize().h
-- The picture: only one that is ready, looked up once, when the end is about to be drawn
store.card, store.asked = {}, 0 page = make(3, 300) assert(store.asked == 0, "looked up too early") page:go(3) expect(page, 3, "partial", "one update with a picture")
assert(store.asked == 1 and store.wait == 5000 and canvas_image and canvas_image.w == 140 and canvas_image.h == 210 and page.ending:getSize().h == height, "the picture moves the text")
page:go(2) where(page) page:go(3) where(page) assert(store.asked == 1)
local tappable = taps(page.ending, {}) assert(#tappable == 4 and tappable[3].dimen.w == 140 and tappable[4].dimen.w == 80, "cover and title, as wide as they are")
tappable[3][1]:free() assert(canvas_image.freed)
-- None ready, the store locked, or gone: only the title, and no connection that is out of order
local function plain_end(what) page = make(3, 300) page:go(3) expect(page, 3, "partial", what) assert(#soon == 0 and #taps(page.ending, {}) == 3 and page.ending:getSize().h == height, what) end
store.card, store.closed = nil, 0 plain_end("none") assert(not warned and store.closed == 0)
store.asked = 1 page:show_menu("main") where(page) page:show_menu(nil) where(page) assert(store.asked == 1, "looked again while it is on the screen")
store.card = {} page:go(2) where(page) page:go(3) expect(page, 3, "partial", "made meanwhile") assert(store.asked == 2 and #taps(page.ending, {}) == 4) store.card = nil
for i, how in ipairs{ "once", "twice" } do store.fails = how plain_end("locked") assert(warned:find("database is locked") and store.closed == i and store.db_conn == nil) end store.fails = nil
-- Opening the store waits 5 seconds when it is locked: tried with a short wait first, and not opened then
local opened, first, open_store = 0, nil, store.openDbConnection
package.preload["lua-ljsqlite3/init"] = function() return { open = function(where_)
    assert(where_ == "/covers") first = {}
    return { set_busy_timeout = function(_, ms) first.wait = ms end, exec = function() assert(first.wait <= 200) if store.fails then error("database is locked") end end, close = function() first.closed = true end }
end } end
function store:openDbConnection() opened = opened + 1 open_store(self) end
store.db_location, store.db_created, store.fails, store.db_conn, store.card = "/covers", true, "once", nil, {}
plain_end("locked before it is opened") assert(opened == 0 and first.closed and store.db_conn == nil and warned:find("database is locked"))
store.fails, warned = nil, nil page:go(2) where(page) page:go(3) where(page) assert(opened == 1 and first.closed and #taps(page.ending, {}) == 4 and not warned, "there again")
first = nil page = make(3, 300) page:go(3) where(page) assert(not first and #taps(page.ending, {}) == 4, "it is open already") store.card = nil
package.loaded.bookinfomanager, package.preload.bookinfomanager = nil, nil plain_end("no store") assert(not warned)

-- Without a next article, with one read before, without the functions, not saved, not complete
page = make(3, 300) host.articles.next_unread = function() return { file = "/a/old", title = "Again", site = "example.org" } end page.ending = page:make_ending((page:ask_next())) assert(find(page.ending, "example.org") == false)
host.articles.next_unread = function() end page.ending = page:make_ending((page:ask_next())) assert(find(page.ending, "Finished") and find(page.ending, "Open next in To Be Read") == nil)
host.articles.next_unread, host.articles.finish, host.articles.remove = nil, nil, nil assert(page:make_ending((page:ask_next())) == false)

-- An article downloaded meanwhile appears with the last page, never while that is on the screen
local function suggest(title) host.articles.next_unread = title and function() return { file = "/a/" .. title, title = title, site = "" } end or function() end end
page, view, box = make(10, 300) suggest("Later") where(page) assert(find(page.ending, "Next one")) page:go(9) where(page) assert(find(page.ending, "Next one"))
page:go(10) expect(page, 10, "partial", "one update with another suggestion") assert(find(page.ending, "Later") and not find(page.ending, "Next one"))
local ending = page.ending suggest("Newest") where(page) page:show_menu("main") where(page) page:show_menu(nil) where(page) assert(page.ending == ending, "nothing moves on the last page")
page:go(9) where(page) page:go(10) where(page) assert(find(page.ending, "Newest") and ending.freed) ending = page.ending page:go(9) where(page) page:go(10) where(page) assert(page.ending == ending, "the same one is not made again")
-- It can need a page of its own, or no longer
local tight = 1428 - 48 - (function() suggest(nil) page:go(9) where(page) page:go(10) where(page) return page.ending:getSize().h end)()
page, view, box = make(3, tight) assert(page:total() == 4) suggest(nil) page:go(4) expect(page, 4, "partial", "stays on its own page") assert(page:at_end() and page.after and page:total() == 4)
page:go(3) expect(page, 3, "partial", "back") assert(page:at_end() and page:total() == 3) page:go(2) where(page) suggest("Big") page:go(3) expect(page, 3, "partial", "now without room") assert(not page:at_end() and page.foot_page.text == "3 of 4")
page:go(4) expect(page, 4, "partial", "the page of its own") assert(find(page.ending, "Big") and page:at_end())

-- Not saved
page, view = make(3, 300) view.readingmode_meta.missing = "pictures" page:about()
assert(windows[1].title:find("pictures could not be saved") and not page:not_saved() and #windows[1].buttons == 1)
page, view = make(3, 300, { readingmode_article = false }) view.readingmode_save_failed = true page:saved() expect(page, 1, "ui part", "only the footer") assert(page.foot_title.text == "Not saved · The walk")
page:saved() expect(page, 1, "", "nothing new") page:about() assert(windows[1].title:find("could not be saved") and not windows[1].title:find("Favorites") and #windows[1].buttons == 1) windows = {}
host.articles.save_retry = call("save_retry") page:show_menu("main") where(page) page:about() assert(windows[1].buttons[1][1].text == "Try saving again")
windows[1].buttons[1][1].callback() did("save_retry") assert(windows[1].kind == "info" and page.menu) expect(page, 1, "", "still not saved") windows = {}
functions.save_retry = function(v) v.readingmode_save_failed, v.readingmode_article = nil, "/a/this" end page:about() windows[1].buttons[1][1].callback() did("save_retry") assert(#windows == 0 and not page.menu)
expect(page, 1, "ui", "saved now") assert(page.foot_title.text == "The walk" and page.ending)
page, view = make(3, 300, { readingmode_article = false, readingmode_save_failed = true }) assert(page.foot_title.text == "Not saved · The walk") page:go(3) where(page)
view.readingmode_save_failed, view.readingmode_article = nil, "/a/this" page:saved() expect(page, 3, "ui", "one update for the end and the footer") page:saved() expect(page, 3, "", "saved twice")
page, view = make(3, 300, { readingmode_article = false }) page:go(3) assert(not page:at_end() and page:total() == 3)
page:show_menu("main") assert(find(page.menu, "Remove") == false and find(page.menu, "Text")) page:show_menu(nil) where(page)
view.readingmode_article = "/a/this" page:saved() assert(page:at_end()) expect(page, 3, "ui", "saved while the last page is open")
page, view = make(3, 1300, { readingmode_article = false }) view.readingmode_article = "/a/this" page:saved() expect(page, 1, "ui part", "only the page number changes")
page, view = make(3, 300, { readingmode_rest = "rest" }) assert(page:total() == nil and page.foot_page.text == "1") page:go(9) assert(page:number() == 3 and not page:at_end())
where(page) page:onTapPage(at(10, 10)) assert(page.menu) expect(page, 3, "ui", "menu before full layout")
swipe(page, "south") where(page)
view.readingmode_partial = true where(page) assert(not page.ending and page.foot_title.text == "Only the beginning could be shown") view.readingmode_partial = nil

-- Failures
page, view, box = make(3, 300) box.setPageNumber = function() error("broken") end page:onTapPage(at(900, 700)) assert(warned:find("broken") and #soon == 1) soon[1]() did("plain")
page:onTapPage(at(900, 700)) page:paintTo(canvas, 0, 0) assert(#soon == 1)
for _, name in ipairs{ "handleBack", "handleSave", "handleBookmark", "onClose", "onLinkTapped" } do assert(not pcall(make, 3, 300, { [name] = false }), name) end
print("articleview: all checks passed")
