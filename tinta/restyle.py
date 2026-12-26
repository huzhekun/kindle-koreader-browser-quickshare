# SPDX-License-Identifier: AGPL-3.0-or-later
# restyle.py TINTA_DIR : the look: lighter lines, round corners and buttons, Inter, our own icons, a two-column
# dashboard. Works by replacing text in Tinta's files and stops if a passage is not there. Run by build.sh.
import re,sys
R=sys.argv[1]+"/"
def ed(f,*subs):
    p=R+f; s=open(p,encoding="utf8",newline="").read()
    for a,b in subs:
        assert s.count(a)>=1,(f,a); s=s.replace(a,b)
    open(p,"w",encoding="utf8",newline="").write(s)
def theme(**kv):
    p=R+"ui/theme.lua"; s=open(p,encoding="utf8",newline="").read()
    for k,v in kv.items():
        s,n=re.subn(r"(?m)^(    (?:.*?\b)?)"+k+r" = [^,{]+(?=,)",lambda m:m.group(1)+k+" = "+str(v),s,1); assert n==1,k
    if "RADIUS_PILL" in s: open(p,"w",encoding="utf8",newline="").write(s); return
    s=s.replace("GRID_PORTRAIT = { 6, 8 }","GRID_PORTRAIT = { 4, 6 }").replace("GRID_LANDSCAPE = { 8, 6 }","GRID_LANDSCAPE = { 6, 4 }")
    s=s.replace("    RADIUS_OVERLAY =","    RADIUS_PILL = 100,           -- buttons: the drawing clamps it to half the height\n    BORDER_BTN = 1.45,\n    RADIUS_OVERLAY =",1).replace("NAV_DIV = true,","NAV_DIV = true, BORDER_BTN = true,",1)
    open(p,"w",encoding="utf8",newline="").write(s)
theme(SB_H=42,SB_PAD=22,NAV_H=80,NAV_DIV=1,MARGIN=22,GAP=9,ROW_GAP=8,FONT_MIN=15,FONT_BODY=18,FONT_CLOCK=19,FONT_TITLE=20,FONT_PRIMARY=25,FONT_PRIMARY_BIG=34,FONT_WNAME=17,
      BORDER=1,BORDER_SEL=2.5,BORDER_DIALOG=1.6,RADIUS=11,RADIUS_OVERLAY=14,GRID_GAP=13,WIDGET_PAD_X=14,WIDGET_PAD_Y=11,WIDGET_FOOTER_H=24,WIDGET_ICON=24,ROW_PAD_X=16,BTN_H=52,PAGER_H=52,
      ICON_GEAR=28,ICON_WIFI_W=20,ICON_WIFI_H=17,ICON_BELL_W=16,ICON_BELL_H=18,BAT_W=30,BAT_H=15,BAT_NUB=3)
ed("ui/draw.lua",
 ("M.BLACK, M.WHITE = BLACK, WHITE","M.BLACK, M.WHITE = BLACK, WHITE\nM.LINE = Blitbuffer.COLOR_GRAY_4     -- outlines (#444)\nM.SOFT = Blitbuffer.COLOR_GRAY_5     -- small print (#555)"),
 ("function M.text(str, size, bold, max_w, fg)\n","function M.text(str, size, bold, max_w, fg)\n    if size and size >= T.FONT_PRIMARY then bold = false end   -- big text is regular weight, whatever the app asks\n"),
 ("function M.text_width(str, size, bold)\n","function M.text_width(str, size, bold)\n    if size and size >= T.FONT_PRIMARY then bold = false end\n"),
 ("border_color = BLACK, dashed = false, radius = 0,\n    pad_x","border_color = M.LINE, dashed = false, radius = 0,\n    pad_x"),
 ("bb:paintBorder(x, y, w, h, b, self.border_color, r > 0 and r or nil)","bb:paintBorder(x, y, w, h, b, (self.bg and self.bg == BLACK) and BLACK or self.border_color, r > 0 and r or nil, 1)"))
ed("ui/button.lua",("border = T.BORDER, radius = T.RADIUS","border = T.BORDER_BTN, radius = T.RADIUS_PILL"),("opts.bold ~= false and not opts.disabled, inner_w","inv or opts.bold == true, inner_w"))
ed("ui/widgetframe.lua",("border_color = Draw.BLACK, ",""),
 ("Draw.Fill:new{ w = w, h = T.BORDER, color = fg }, Draw.space(w, T.px(3)), Draw.hstack(parts, 0)","Draw.space(w, T.BORDER + T.px(3)), Draw.hstack(parts, 0)"),
 ("    local rw = 0\n    local parts = {}\n    if right","    if fg == Draw.BLACK then fg = Draw.SOFT end\n    local rw = 0\n    local parts = {}\n    if right"))
ed("ui/statusbar.lua",("W - T.px(200)), nil, 0)","W - T.px(200)))"),("zone(b, nil, 0)","zone(b)"),("Draw.Fill:new{ w = W, h = T.SB_BORDER }","Draw.space(W, T.SB_BORDER)"),
 ('T.FONT_CLOCK, true)','T.FONT_CLOCK, false)'),("Draw.text(txt, T.FONT_BODY, true), Draw.Battery:new{ pct = bat.pct }","Draw.Battery:new{ pct = bat.pct }, Draw.text(txt, T.FONT_CLOCK, false)"))
ed("ui/appheader.lua",("Draw.Fill:new{ w = w, h = T.BORDER }","Draw.space(w, T.BORDER)"),("emphasis ~= nil, math.max(T.px(10), mw))","emphasis ~= nil, math.max(T.px(10), mw), emphasis == nil and Draw.SOFT or nil)"),("pad_x = T.px(4)","pad_x = 0"))
ed("ui/navbar.lua",
 ("cols[i].w - T.px(44))","cols[i].w - T.px(12), not enabled and Draw.SOFT or nil)"),("Draw.text(s[1], T.FONT_BODY, enabled,","Draw.text(s[1], T.FONT_MIN, false,"),
 ("local content = enabled and Draw.hstack({ s[4](), label }, T.px(8)) or label","local content = Draw.vstack({ Draw.box{ w = T.px(40), h = T.px(32), align = \"center\", valign = \"center\", child = s[4]() }, label }, T.px(2), \"center\")"),
 ("        if i > 1 then items[#items + 1] = Draw.Fill:new{ w = T.NAV_DIV, h = inner_h } end\n","        if i > 1 then items[#items + 1] = Draw.space(T.NAV_DIV, inner_h) end\n"),
 ("return Draw.vstack({ Draw.Fill:new{ w = W, h = T.NAV_DIV }, Draw.hstack(items, 0) }, 0)","return Draw.vstack({ Draw.hstack({ Draw.space(T.MARGIN, 1), Draw.Fill:new{ w = W - 2 * T.MARGIN, h = T.NAV_DIV, color = Draw.LINE } }, 0), Draw.hstack(items, 0) }, 0)"))
ed("ui/row.lua",("opts.right_bold ~= false and not opts.dim","opts.inv or opts.right_bold == true"))

# ---- second pass, after looking at the renders next to the mockups
import os,shutil
HERE=os.path.dirname(os.path.abspath(__file__))
shutil.copyfile(os.path.join(HERE,"icons.lua"),R+"ui/icons.lua")
theme(NAV_H=90,FONT_HUGE=96,SHEET_ITEM_H=56)
ed("ui/theme.lua",("    MARGIN = 22,","    MARGIN = 22,\n    TOP = 5,                     -- between the status bar and the title line\n    PILL_W = 180,                -- a button that stands alone\n    NAV_ICON = 34,\n    FONT_NAV = 16,\n    FONT_CARD = 50,              -- a card's main value when it is short"))
# drawing: smooth icons, smooth black pills, quiet outline where Tinta used dashes, Inter whenever it is installed
ed("ui/draw.lua",
 ('local Shapes = require("ui/shapes")\n','local Icons = require("ui/icons")\n'),
 ("M.SOFT = Blitbuffer.COLOR_GRAY_5     -- small print (#555)","M.SOFT = Blitbuffer.COLOR_GRAY_5     -- small print (#555)\nM.OFF = Blitbuffer.COLOR_GRAY_9      -- turned off (#999)\nM.FAINT = Blitbuffer.COLOR_GRAY_B    -- outline of something turned off or empty (#BBB)"),
 ("            for _, s in ipairs(Shapes.dashed_border(w, h, b, T.DASH, T.DASH_GAP)) do\n                bb:paintRect(x + s[2], y + s[1], s[3], 1, self.border_color)\n            end\n",
  "            bb:paintBorder(x, y, w, h, b, M.FAINT, r > 0 and r or nil, 1)\n"),
 ("        if r > 0 then bb:paintRoundedRect(x, y, w, h, self.bg, r) else",
  "        if r > 0 and self.bg == BLACK and w > 4 and h > 4 then   -- the fill has hard edges: keep it inside a smooth outline\n            r = math.min(r, math.floor(w / 2), math.floor(h / 2))\n            bb:paintRoundedRect(x + 1, y + 1, w - 2, h - 2, BLACK, math.max(1, r - 1))\n            bb:paintBorder(x, y, w, h, math.min(3, r), BLACK, r, 1)\n        elseif r > 0 then bb:paintRoundedRect(x, y, w, h, self.bg, r) else"),
)
p=R+"ui/draw.lua"; s=open(p,encoding="utf8",newline="").read()
a=s.index("local Spans = Widget:extend"); b=s.index("-- battery: outlined body")
s=s[:a]+'''-- a mask of { y, x, length } runs drawn by an app itself (the analog clock, the battery chart)
local Spans = Widget:extend{ w = 0, h = 0, spans = nil, color = BLACK }
function Spans:getSize() return Geom:new{ w = self.w, h = self.h } end
function Spans:paintTo(bb, x, y)
    for _, s in ipairs(self.spans or {}) do bb:paintRect(x + s[2], y + s[1], s[3], 1, self.color) end
end
M.Spans = Spans

local Icon = Widget:extend{ w = 0, h = 0, name = nil, color = BLACK }
function Icon:getSize() return Geom:new{ w = self.w, h = self.h } end
function Icon:paintTo(bb, x, y)
    local Color8 = Blitbuffer.Color8          -- absent in the tests' stand-in
    local fg = Color8 and self.color:getColor8().a or 0
    local bg = fg >= 0xF0 and 0 or 255   -- white icons sit on black, all others on white
    for _, s in ipairs(Icons.runs(self.name, self.w, self.h)) do
        bb:paintRect(x + s[2], y + s[1], s[3], 1, Color8 and Color8(math.floor(bg + (fg - bg) * s[4] + 0.5)) or self.color)
    end
end
function M.icon(name, w, h, fg) return Icon:new{ name = name, w = w, h = h or w, color = fg or BLACK } end

-- icon sizes come from the theme (scaled)
function M.icon_wifi(state, fg) return M.icon("wifi_" .. (state or "off"), T.ICON_WIFI_W, T.ICON_WIFI_H, fg) end
function M.icon_bell(fg, w, h) return M.icon("bell", w or T.ICON_BELL_W, h or T.ICON_BELL_H, fg) end
function M.icon_gear(d, fg) return M.icon("gear", d or T.ICON_GEAR, nil, fg) end
function M.icon_house(fg) return M.icon("house", T.NAV_ICON, nil, fg) end
function M.icon_bars(fg) return M.icon("bars", T.NAV_ICON, nil, fg) end

'''+s[b:]
s=s.replace("-- * Spans: a pixel mask from ui/shapes (icons).","-- * Spans: a pixel mask drawn by an app. Icon: a line icon from ui/icons, with smooth edges.")
open(p,"w",encoding="utf8",newline="").write(s)
# buttons and rows that are off: grey text in a light outline
ed("ui/button.lua",("local fg = Draw.fg(inv)","local fg = opts.disabled and Draw.OFF or Draw.fg(inv)"))
ed("ui/row.lua",("local fg = Draw.fg(opts.inv)","local fg = opts.dim and Draw.OFF or Draw.fg(opts.inv)"))
# screens: title line close to the status bar, with a back arrow
ed("ui/geom.lua",("rect(T.MARGIN, T.SB_H + T.MARGIN, W - 2 * T.MARGIN, bottom - T.SB_H - 2 * T.MARGIN)","rect(T.MARGIN, T.SB_H + T.TOP, W - 2 * T.MARGIN, bottom - T.SB_H - T.TOP - T.MARGIN)"))
ed("ui/screen.lua",("pad_y = T.MARGIN","pad_y = T.TOP"),
 ("local header = AppHeader.new(inner.w, title, meta, emphasis)","local header = AppHeader.new(inner.w, title, meta, emphasis, #self.stack > 1 and function() self:back() end or nil)"),
 ("    return {\n        home_enabled =","    return {\n        at_home = self:isHome() and not self.menu_open,\n        home_enabled ="))
ed("ui/sleepscreen.lua",("G.rect(T.MARGIN, T.MARGIN,","G.rect(T.MARGIN, T.TOP,"))
ed("ui/appheader.lua",("function M.new(w, title, meta, emphasis)\n","function M.new(w, title, meta, emphasis, on_back)\n    local arrow = on_back and T.px(36) or 0\n"),
 ("local title_w = Draw.text(title, T.FONT_TITLE, true, math.floor(w * 0.62))","local title_w = Draw.text(title, T.FONT_TITLE, true, math.floor(w * 0.62) - arrow)"),
 ("local parts = { title_w }","local parts = { title_w }\n    if on_back then\n        parts[1] = Draw.box{ w = tw + arrow, h = T.HEADER_H - T.BORDER, valign = \"center\", on_tap = on_back,\n            child = Draw.hstack({ Draw.hstack({ Draw.icon(\"back\", T.px(26)), Draw.space(arrow - T.px(26), 1) }, 0), title_w }, 0) }\n        tw = tw + arrow\n    end"),
 ("local mw = w - tw - T.SB_GAP - T.px(8)","local mw = w - tw - T.SB_GAP"))
# bottom bar: icons of one family, the mark over the page you are on
ed("ui/navbar.lua",
 ("function() return Draw.icon_house() end","\"grid\""),("function() return Draw.text(\"‹\", T.FONT_TITLE, true) end","\"back\""),("function() return Draw.text(\"↻\", T.FONT_TITLE, true) end","\"refresh\""),("function() return Draw.icon_bars() end","\"bars\""),
 ("        local label = Draw.text(s[1], T.FONT_MIN, false, cols[i].w - T.px(12), not enabled and Draw.SOFT or nil)","        local here = i == 1 and state.at_home\n        local fg = (enabled or here) and Draw.BLACK or Draw.OFF\n        local label = Draw.text(s[1], T.FONT_NAV, here or false, cols[i].w - T.px(12), fg)"),
 ("Draw.box{ w = T.px(40), h = T.px(32), align = \"center\", valign = \"center\", child = s[4]() }, label }, T.px(2), \"center\")","Draw.icon(s[4], T.NAV_ICON, nil, fg), label }, T.px(5), \"center\")\n        if here then   -- thick mark on the line, like the mockup\n            content = Draw.vstack({ Draw.Fill:new{ w = math.floor(cols[i].w * 0.62), h = T.px(4) }, Draw.space(1, T.px(7)), content, Draw.space(1, T.px(11)) }, 0, \"center\")\n        end"),
 ("Geom.split(W, T.NAV_BUTTONS, T.NAV_DIV)","Geom.split(W - 2 * T.MARGIN, T.NAV_BUTTONS, T.NAV_DIV)"),
 ("color = Draw.LINE } }, 0), Draw.hstack(items, 0) }, 0)","color = Draw.LINE } }, 0), Draw.hstack({ Draw.space(T.MARGIN, 1), Draw.hstack(items, 0) }, 0) }, 0)"))
ed("ui/strings.lua",('nav_home = "Início"','home_edit = "Editar",\n    nav_home = "Painel"'),('nav_home = "Home"','home_edit = "Edit",\n    nav_home = "Dashboard"'))
# Home: title line, then the cards; the refresh time sits in the card's top right corner
ed("ui/home.lua",
 ("    local ok, body = host:callWidget(it.app, it.size, box)\n","""    local cols = select(1, require("ui/orglogic").parse_size(it.size)) or 2
    local fl, fr
    if interactive then
        fl, fr = host:widgetFooter(it.app, cols < 4)
        local m = host:app(it.app)
        if host:status(it.app).kind == "none" and not (m and m.footer) then fl, fr = nil, nil end   -- "settings": says nothing on a card
    else
        -- sleep page: the awake interval ("a cada 30 s") is false while asleep; show the sleep refresh time or nothing
        local at = host.sleep_info and host.sleep_info.at
        fl = at and S.t("sleep_widget_updated", at) or nil
    end
    box.corner = fl
    local ok, body = host:callWidget(it.app, it.size, box)
"""),
 ("""    local cols = select(1, require("ui/orglogic").parse_size(it.size)) or 2
    local fl, fr
    if interactive then
        fl, fr = host:widgetFooter(it.app, cols < 4)
    else
        -- sleep page: the awake interval ("a cada 30 s") is false while asleep; show the sleep refresh time or nothing
        local at = host.sleep_info and host.sleep_info.at
        fl = at and S.t("sleep_widget_updated", at) or nil
    end
    return""","    if box.corner_used then fl, fr = nil, nil end\n    return"),
 ("local inner = G.rect(T.MARGIN, T.MARGIN, regions.inner.w, regions.inner.h)","""local top = T.TOP + T.HEADER_H
    local inner = G.rect(T.MARGIN, top, regions.inner.w, regions.inner.h - T.HEADER_H)
    local edit = Draw.text(S.t("home_edit"), T.FONT_WNAME, false)
    local ew = edit:getSize().w + T.px(30)
    content[1] = { widget = Draw.hstack({
        Draw.box{ w = inner.w - ew, h = T.HEADER_H, valign = "center", child = Draw.text(S.t("nav_home"), T.FONT_TITLE, true) },
        Draw.box{ w = ew, h = T.HEADER_H, align = "right", valign = "center", child = edit, on_tap = function() win:openOrganizer("home") end },
    }, 0), x = inner.x, y = T.TOP }"""),
 ("        content[1] = { widget = Draw.box{ w = inner.w","        content[2] = { widget = Draw.box{ w = inner.w"))
ed("ui/widgetframe.lua",
 ("        inv = inv or false, size = size, cols = cols or 2","        full_h = h - 2 * (T.BORDER + T.WIDGET_PAD_Y),   -- without the bottom line, for a body that shows box.corner itself\n        inv = inv or false, size = size, cols = cols or 2"),
 ("    local body = Draw.box{ w = bb.w, h = bb.h, child = opts.body }\n","    local foot = opts.footer_left or opts.footer_right\n    local body = Draw.box{ w = bb.w, h = foot and bb.h or bb.full_h, child = opts.body }\n    if not foot and opts.body and opts.body:getSize().h == bb.h then body.valign = \"center\" end\n"),
 ("    if opts.footer_left or opts.footer_right then\n","    if foot then\n"),
 ("    else\n        parts[2] = Draw.space(bb.w, T.WIDGET_FOOTER_H)\n    end\n","    end\n"),
 ("-- spec = { title, icon","""-- the head of a card: name on the left, the small corner text (box.corner) and an icon on the right
function M.head(box, title, icon)
    local w, fg = box.w, Draw.fg(box.inv)
    local soft = box.inv and fg or Draw.SOFT
    local corner = box.corner and box.corner ~= "" and Draw.text(box.corner, T.FONT_MIN, false, math.floor(w * 0.5), soft) or nil
    if box.corner ~= nil then box.corner_used = true end
    local rw = (corner and corner:getSize().w or 0) + (icon and icon:getSize().w or 0) + ((corner and icon) and T.GAP or 0)
    local name = Draw.text(title, T.FONT_WNAME, true, w - rw - (rw > 0 and T.GAP or 0), fg)
    local head = { name, Draw.space(w - name:getSize().w - rw, 1) }
    if corner then head[#head + 1] = corner end
    if corner and icon then head[#head + 1] = Draw.space(T.GAP, 1) end
    if icon then head[#head + 1] = icon end
    return Draw.hstack(head, 0)
end

-- the largest of `sizes` at which str fits in w (the last one is cut with an ellipsis if it must)
function M.fit(str, w, fg, bold, ...)
    local sizes = { ... }
    for i, s in ipairs(sizes) do
        if i == #sizes or Draw.text_width(str, s, bold) <= w then return Draw.text(str, s, bold, w, fg) end
    end
end

-- spec = { title, icon"""))
p=R+"ui/widgetframe.lua"; s=open(p,encoding="utf8",newline="").read()
a=s.index("    local items = {}\n    if spec.title then"); b=s.index("-- R-E2:")
s=s[:a]+'''    local items = {}
    local gap = T.px(5)
    if spec.title then items[1] = M.head(box, spec.title, spec.icon) end
    local full = box.corner_used and box.full_h or box.h
    if spec.primary and spec.primary ~= "" then
        items[#items + 1] = M.fit(spec.primary, w, fg, false, T.FONT_CARD, T.FONT_PRIMARY_BIG, T.FONT_PRIMARY)
    end
    if spec.secondary and spec.secondary ~= "" then
        items[#items + 1] = M.fit(spec.secondary, w, fg, false, T.FONT_BODY, T.FONT_MIN)
    end
    for _, l in ipairs(spec.lines or {}) do
        local r = l[2] and l[2] ~= "" and Draw.text(l[2], T.FONT_WNAME, true, math.floor(w * 0.5), fg) or nil
        local rw = r and (r:getSize().w + T.GAP) or 0
        local row = { Draw.box{ w = w - rw, h = T.px(28), valign = "center", child = M.fit(l[1], w - rw, fg, false, T.FONT_WNAME, T.FONT_MIN) } }
        if r then row[2] = Draw.box{ w = rw, h = T.px(28), align = "right", valign = "center", child = r } end
        items[#items + 1] = Draw.hstack(row, 0)
    end
    if spec.note and spec.note ~= "" then items[#items + 1] = Draw.text(spec.note, T.FONT_MIN, false, w, box.inv and fg or Draw.SOFT) end
    -- keep what fits
    local out, used = {}, 0
    for _, it in ipairs(items) do
        local ih = it:getSize().h
        if used + ih > full and #out > 0 then
            if it.free then it:free() end
        else
            out[#out + 1] = it
            used = used + ih + gap
        end
    end
    return Draw.vstack(out, gap)
end

'''+s[b:]
open(p,"w",encoding="utf8",newline="").write(s)
ed("ui/kit.lua",("    basic = WidgetFrame.basic,","    basic = WidgetFrame.basic,\n    head = WidgetFrame.head,     -- card head: name, box.corner, icon"))
ed("apps/nota/view.lua",("local title = ui.text(L(\"name\"), T.FONT_WNAME, true, box.w, fg)","local title = ui.head(box, L(\"name\"))"),
 ("math.max(0, box.h - th - T.px(2))","math.max(0, (box.corner and box.full_h or box.h) - th - T.px(5))"),("child = text } }, T.px(2), \"start\")","child = text } }, T.px(5), \"start\")"),
 ("T.fpx(20)","T.FONT_BODY"),("frame_pad = T.px(10)","frame_pad = T.px(14)"))
# open timer: left-aligned with the big number first, like the open applet in the mockup
ed("apps/timer/view.lua",('align = "center", valign = "center", child = big','valign = "center", child = big'),(' align = "center", child = ui.text(',' child = ui.text('),
 ('return { body = ui.vstack(parts, T.GAP, "center") }','return { body = ui.vstack(parts, T.GAP) }'),
 ('T.px(land and 4 or 18)','T.px(land and 4 or 26)'),
 ('ui.button{ label = L("btn_start"), w = w, inv','ui.button{ label = L("btn_start"), w = T.PILL_W, inv'))
# the core's own copy of the grid (used by its tests only) must say the same as the theme
ed("core/layout.lua",("cols = 6, rows = 8","cols = 4, rows = 6"),("cols = 8, rows = 6","cols = 6, rows = 4"))
ed("core/layout.lua",("M.GAP = 8 ","M.GAP = 13"))
# the weather sample: big temperature with the words beside it, then the hours
p=R+"apps/_exemplo_clima/view.lua"; s=open(p,encoding="utf8",newline="").read()
a=s.index("    local top = {"); b=s.index("    local rows = {}")
s=s[:a]+'''    local bw, bh = big:getSize().w + T.px(26), big:getSize().h
    local side = w - bw
    local top = ui.hstack({
        ui.box{ w = bw, h = bh, child = big },
        ui.box{ w = side, h = bh, valign = "center", child = ui.vstack({
            ui.text(vm.secondary, T.FONT_TITLE, false, side),
            ui.text(vm.rain, T.FONT_TITLE, false, side),
        }, T.px(6)) },
    }, 0)
    local top_h = bh + T.px(14)
'''+s[b:]
s=s.replace('''        ui.vstack(top, T.GAP, "center"),''','''        ui.box{ w = w, h = top_h, child = top },''').replace('''    }, T.GAP, "center")''','''    }, 0)''')
open(p,"w",encoding="utf8",newline="").write(s)

# ---- third pass
# Inter even when SimpleUI's font switch is off: take the file from the SimpleUI folder if it is there. Font:getFace reads
# names relative to KOReader's font folder, so nothing has to be registered.
ed("ui/draw.lua",
 ("-- size is in px of this screen (ui/theme",'''local inter = nil   -- nil = not looked for yet, false = not there
local function find_inter()
    inter = false
    pcall(function()
        local FontList = require("fontlist")
        local dirs = {}
        for _, p in ipairs(require("pluginloader").enabled_plugins or {}) do
            if p.path and p.path:find("simpleui", 1, true) then dirs[#dirs + 1] = p.path end
        end
        dirs[#dirs + 1] = "plugins/simpleui.koplugin"
        for _, d in ipairs(dirs) do
            local rel = (d:sub(1, 1) == "/" and ("../"):rep(20) .. d:sub(2) or "../" .. d) .. "/fonts/inter/Inter_18pt-"
            local files = { rel .. "Regular.ttf", rel .. "Bold.ttf" }
            local found = true
            for _, f in ipairs(files) do
                local h = io.open(FontList.fontdir .. "/" .. f, "rb")
                if h then h:close() else found = false end
            end
            if found then
                Font.bold_font_variant[files[1]] = files[2]
                Font.regular_font_variant[files[2]] = files[1]
                inter = files[1]
                return
            end
        end
    end)
end

-- KOReader's interface font when that already is Inter (SimpleUI sets it), else SimpleUI's Inter file, else what KOReader uses
local function font_name()
    local ui_font = Font.fontmap and Font.fontmap[T.FONT]
    if not ui_font or ui_font:find("Inter", 1, true) then return T.FONT end
    if inter == nil then find_inter() end
    return inter or T.FONT
end

-- size is in px of this screen (ui/theme'''),
 ("return Font:getFace(T.FONT, size)","return Font:getFace(font_name(), size)"))
# bottom bar: everything hangs from the line, the mark touches it
ed("ui/navbar.lua",
 ("        local content = Draw.vstack({ Draw.icon(s[4], T.NAV_ICON, nil, fg), label }, T.px(5), \"center\")\n","        local content = Draw.vstack({ here and Draw.Fill:new{ w = cols[i].w - T.px(14), h = T.px(4) } or Draw.space(1, T.px(4)),\n            Draw.space(1, T.px(9)), Draw.icon(s[4], T.NAV_ICON, nil, fg), Draw.space(1, T.px(6)), label }, 0, \"center\")\n"),
 ("align = \"center\", valign = \"center\",\n            child = content","align = \"center\",\n            child = content"))
p=R+"ui/navbar.lua"; s=open(p,encoding="utf8",newline="").read()
a=s.index("        if here then   --"); b=s.index("        if i > 1 then items")
open(p,"w",encoding="utf8",newline="").write(s[:a]+s[b:])
# buttons: an icon instead of a label, and a choice row drawn as one pill with the chosen part black
ed("ui/button.lua",
 ("    local child = label\n","    local child = opts.icon and Draw.icon(opts.icon, T.px(26), nil, fg) or label\n"),
 ("    return Draw.hstack(items, T.GAP)\n",'''    return Draw.hstack(items, T.GAP)
end

-- one pill split into choices (same specs as M.row); every part is as tall as a button to tap
function M.choice(specs, w, h)
    h = math.floor(h or T.BTN_H)
    local pad = T.BORDER + T.px(4)
    local widths = require("ui/geom").share(w - 2 * pad, #specs, 0)
    local items = {}
    for i, s in ipairs(specs) do
        items[i] = Draw.box{ w = widths[i], h = h, align = "center", valign = "center", on_tap = s[2],
            child = Draw.box{ w = widths[i], h = h - 2 * pad, bg = s.inv and Draw.BLACK or nil, radius = T.RADIUS_PILL,
                align = "center", valign = "center",
                child = Draw.text(s[1], T.FONT_BODY, s.inv or false, widths[i] - T.px(8), Draw.fg(s.inv)) } }
    end
    return Draw.Layers:new{ w = w, h = h,
        { widget = Draw.box{ w = w, h = h, bg = Draw.WHITE, border = T.BORDER, radius = T.RADIUS_PILL } },
        { widget = Draw.hstack(items, 0), x = pad } }
'''))
ed("ui/button.lua",("function M.row(specs, w, h)\n","function M.row(specs, w, h)\n    if specs.choice then return M.choice(specs, w, h) end\n"))
ed("ui/pager.lua",('label = "‹"','icon = "back", label = ""'),('label = "›"','icon = "forward", label = ""'))
# rows: values as large as the title, small print grey, a drawn arrow
ed("ui/row.lua",
 ('    if opts.right and opts.right ~= "" then\n','''    if opts.right == "›" then
        right = Draw.icon("forward", T.px(22), nil, fg)
        right_w = T.px(22) + T.SB_GAP
    elseif opts.right and opts.right ~= "" then
'''),
 ("Draw.text(opts.right, T.FONT_MIN,","Draw.text(opts.right, T.FONT_WNAME,"),
 ("Draw.text(opts.sub, T.FONT_MIN, false, left_w, fg)","Draw.text(opts.sub, T.FONT_MIN, false, left_w, not (opts.inv or opts.dim) and Draw.SOFT or fg)"))
ed("ui/toast.lua",("radius = T.RADIUS","radius = T.RADIUS_PILL"))
# dialog: as tall as its text
ed("ui/dialog.lua",("    local text = Draw.textbox(d.text or \"\", T.FONT_BODY, inner, math.floor(H * 0.45))\n",'''    local text = Draw.textbox(d.text or "", T.FONT_BODY, inner)
    if text:getSize().h > H * 0.45 then
        text:free()
        text = Draw.textbox(d.text or "", T.FONT_BODY, inner, math.floor(H * 0.45))
    end
'''),("local gap = T.px(14)","local gap = T.px(18)"))
theme(DIALOG_PAD=22)
# menu: a card with round corners just above the bottom bar
ed("ui/geom.lua",("-- menu sheet: full width, bottom edge on top of the navigation bar (or the screen bottom)","-- menu sheet: as wide as the cards, a gap above the navigation bar (or the screen bottom)"),
 ("local h = T.SHEET_BORDER + T.SHEET_TITLE_H + n_items * T.SHEET_ITEM_H\n","local h = 2 * T.BORDER_DIALOG + T.SHEET_TITLE_H + n_items * T.SHEET_ITEM_H + T.px(6)\n"),
 ("    h = math.min(h, bottom - T.SB_H)\n    return rect(0, bottom - h, regions.W, h)","    local gap = T.GAP\n    h = math.min(h, bottom - gap - T.SB_H)\n    return rect(T.MARGIN, bottom - gap - h, regions.W - 2 * T.MARGIN, h)"))
p=R+"ui/sheet.lua"; s=open(p,encoding="utf8",newline="").read()
a=s.index("    local W = regions.W"); b=s.index("    return { { widget = backdrop")
s=s[:a]+'''    local b = T.BORDER_DIALOG
    local W, pad = r.w - 2 * b, T.px(20)
    local backdrop = Draw.box{ w = regions.W, h = regions.H, on_tap = on_close }
    local rows = {
        Draw.box{ w = W, h = T.SHEET_TITLE_H, pad_x = pad, valign = "center",
            child = Draw.text(title, T.FONT_BODY, true, W - 2 * pad) },
    }
    local n_fit = math.floor((r.h - 2 * b - T.SHEET_TITLE_H) / T.SHEET_ITEM_H)
    for i, it in ipairs(items) do
        if i > n_fit then break end
        local value = it[2] and Draw.text(it[2], T.FONT_BODY, true, math.floor(W * 0.4)) or nil
        local vw = value and value:getSize().w or 0
        local parts = { Draw.text(it[1], T.FONT_BODY, false, W - 2 * pad - vw - T.GAP) }
        if value then
            parts[2] = Draw.space(math.max(0, W - 2 * pad - parts[1]:getSize().w - vw), 1)
            parts[3] = value
        end
        rows[#rows + 1] = Draw.hstack({ Draw.space(pad, 1), Draw.Fill:new{ w = W - 2 * pad, h = T.BORDER, color = Draw.FAINT } }, 0)
        rows[#rows + 1] = Draw.box{ w = W, h = T.SHEET_ITEM_H - T.BORDER, pad_x = pad, valign = "center",
            child = Draw.hstack(parts, 0), on_tap = it[3] }
    end
    local sheet = Draw.box{ w = r.w, h = r.h, bg = Draw.WHITE, border = b, radius = T.RADIUS_OVERLAY,
        child = Draw.vstack(rows, 0), on_tap = function() end }
'''+s[b:]
open(p,"w",encoding="utf8",newline="").write(s)
# wide cards: value on the left, the list on the right; the corner takes whichever footer text there is
ed("ui/home.lua",("    box.corner = fl\n","    box.corner = (fl and fl ~= \"\") and fl or fr or \"\"\n"))
p=R+"ui/widgetframe.lua"; s=open(p,encoding="utf8",newline="").read()
a=s.index("function M.basic(box, spec)"); b=s.index("-- R-E2:")
s=s[:a]+'''function M.basic(box, spec)
    local w, fg = box.w, Draw.fg(box.inv)
    local soft = box.inv and fg or Draw.SOFT
    if box.size == "1x1" then
        local parts, used = {}, 0
        if spec.icon then parts[1] = spec.icon end
        if spec.number and spec.number ~= "" then parts[#parts + 1] = Draw.text(spec.number, T.FONT_PRIMARY, false, w, fg) end
        for _, p in ipairs(parts) do used = used + p:getSize().h + T.px(2) end
        local name = Draw.text(spec.short or spec.title or "?", T.FONT_MIN, #parts == 0, w, #parts > 0 and soft or fg)
        if #parts == 0 or used + name:getSize().h <= box.h then parts[#parts + 1] = name end
        return Draw.vstack(parts, T.px(2), "center")
    end
    local gap = T.px(5)
    local head = spec.title and M.head(box, spec.title, spec.icon) or nil
    local room = (box.corner_used and box.full_h or box.h) - (head and head:getSize().h + gap or 0)
    local lines = spec.lines or {}
    local has_primary = spec.primary and spec.primary ~= ""
    -- wide cards: value on the left, the lines on the right
    local wide = (box.cols or 2) >= 4 and box.rows == 2 and has_primary and #lines > 0
    local lw = wide and math.floor(w * 0.42) or w
    local cw = wide and w - lw - T.px(20) or w
    local main, more = {}, {}
    if spec.secondary and spec.secondary ~= "" then main[1] = M.fit(spec.secondary, lw, fg, false, T.FONT_BODY, T.FONT_MIN) end
    if has_primary then
        -- the largest size that leaves room for the second line
        local left = room - (main[1] and main[1]:getSize().h + gap or 0)
        local sizes = { T.FONT_CARD, T.FONT_PRIMARY_BIG, T.FONT_PRIMARY }
        for i, s in ipairs(sizes) do
            local big = Draw.text(spec.primary, s, false, i == #sizes and lw or nil, fg)
            local bs = big:getSize()
            if i == #sizes or (bs.w <= lw and bs.h <= left) then table.insert(main, 1, big); break end
            big:free()
        end
    end
    for _, l in ipairs(lines) do
        local lh = T.px(28)
        local label = M.fit(l[1], cw, fg, false, T.FONT_WNAME, T.FONT_MIN)
        local value = l[2] and l[2] ~= "" and Draw.text(l[2], T.FONT_WNAME, true, math.max(cw * 0.5, cw - label:getSize().w - T.GAP), fg) or nil
        local vw = value and value:getSize().w + T.GAP or 0
        if value and label:getSize().w > cw - vw then
            label:free()
            label = M.fit(l[1], cw - vw, fg, false, T.FONT_WNAME, T.FONT_MIN)
        end
        local row = { Draw.box{ w = cw - vw, h = lh, valign = "center", child = label } }
        if value then row[2] = Draw.box{ w = vw, h = lh, align = "right", valign = "center", child = value } end
        more[#more + 1] = Draw.hstack(row, 0)
    end
    if spec.note and spec.note ~= "" then more[#more + 1] = Draw.text(spec.note, T.FONT_MIN, false, cw, soft) end
    local function keep(list)   -- the first ones that fit
        local out, used = {}, 0
        for _, it in ipairs(list) do
            local ih = it:getSize().h
            if used + ih > room and (#out > 0 or not has_primary) then
                if it.free then it:free() end
            else
                out[#out + 1] = it
                used = used + ih + gap
            end
        end
        return Draw.vstack(out, gap)
    end
    local body
    if wide then
        body = Draw.hstack({ Draw.box{ w = lw, h = room, valign = "center", child = keep(main) }, Draw.space(T.px(20), 1),
            Draw.box{ w = cw, h = room, valign = "center", child = keep(more) } }, 0)
    else
        for _, it in ipairs(more) do main[#main + 1] = it end
        body = keep(main)
    end
    return head and Draw.vstack({ head, body }, gap) or body
end

'''+s[b:]
open(p,"w",encoding="utf8",newline="").write(s)
# battery: the estimate is centred beside the drawing
ed("apps/bateria/view.lua",("child = ui.textbox(vm.line, T.FONT_BODY, ew, top_h)","child = line"),
 ("    local top = ui.hstack({\n","    local line = ui.textbox(vm.line, T.FONT_BODY, ew)\n    if line:getSize().h > top_h then line = ui.textbox(vm.line, T.FONT_BODY, ew, top_h) end\n    local top = ui.hstack({\n"))
# open timer: the words stand beside the big number
p=R+"apps/timer/view.lua"; s=open(p,encoding="utf8",newline="").read()
a=s.index("    local parts = {\n        ui.box{ w = w, h = T.FONT_TITLE"); b=s.index("    local function btn_row")
s=s[:a]+'''    local bw = big:getSize().w + T.px(26)
    local side = math.max(1, w - bw)
    local parts = {
        (ui.hstack or ui.vstack)({
            ui.box{ w = bw, h = big_h, child = big },
            ui.box{ w = side, h = big_h, valign = "center", child = ui.vstack({
                ui.text(vm.status, T.FONT_TITLE, false, side), ui.text(vm.secondary, T.FONT_TITLE, false, side) }, T.px(6)) },
        }, 0),
    }
'''+s[b:]
s=s.replace("parts[#parts + 1] = btn_row(specs)\n","parts[#parts + 1] = btn_row(specs)\n        parts[#parts + 1] = ui.space(w, T.px(land and 1 or 8))\n")
s=s.replace("        local specs = {}\n","        local specs = { choice = true }   -- one pill, the chosen part black\n")
s=s.replace('ui.text(L("pomo_note"), T.FONT_MIN, false, w)','ui.text(L("pomo_note"), T.FONT_MIN, false, w, ui.draw and ui.draw.SOFT)')
open(p,"w",encoding="utf8",newline="").write(s)
# organizer: two tabs as one pill, light map cells with the translated names
ed("ui/organizer.lua",("local tabs = Button.row({","local tabs = Button.choice({"),
 ("local short = m.short or m.name or it.app","local short = host:appName(it.app)"),
 ("border = T.BORDER, radius = T.px1(3),","border = T.BORDER, radius = T.px1(6),"),
 ('local lines = { Draw.text(label, T.FONT_MIN, true,','local lines = { Draw.text(label, T.FONT_MIN, selected,'),
 ('Draw.text(size_label(it.size), T.FONT_MIN, true,','Draw.text(size_label(it.size), T.FONT_MIN, false,'))
# one name for the page everywhere: Dashboard (English), Painel (Portuguese)
p=R+"ui/strings.lua"; s=open(p,encoding="utf8",newline="").read()
s=re.sub(r'"[^"\n]*"',lambda m:re.sub(r"\bHome\b","Dashboard",m.group(0)).replace("Organizar o início","Organizar o painel").replace("Início","Painel").replace("Organize home","Organize dashboard").replace("on Dashboard","on the Dashboard").replace("to Dashboard","to the Dashboard"),s)
open(p,"w",encoding="utf8",newline="").write(s)
ed("apps/sistema/strings.lua",("Home and sleep page","Dashboard and sleep page"),("Início e página de repouso","Painel e página de repouso"))

# the clock scaled a width measured at 100 px: rounding made some times ("05:57") a little too wide and cut them to "05:…"
ed("apps/relogio/view.lua",
 ("    return math.max(min_size or ui.theme.FONT_MIN, math.min(max_size, by_w, by_h))\n",
  "    local least = min_size or ui.theme.FONT_MIN\n    local size = math.max(least, math.min(max_size, by_w, by_h))\n    while size > least and ui.draw.text_width(str, size, bold) > w do size = size - 1 end\n    return size\n"))

# a way out in the menu itself (it was only in System)
ed("ui/host.lua",
 ('    items[#items + 1] = { S.t("menu_sleep"), nil, close_then(function() self:sleepNow() end) }\n',
  '    items[#items + 1] = { S.t("menu_sleep"), nil, close_then(function() self:sleepNow() end) }\n    items[#items + 1] = { S.t("menu_close"), nil, function() self:close() end }\n'))
p=R+"ui/strings.lua"; s=open(p,encoding="utf8",newline="").read()
s,n=re.subn(r'(\n    menu_sleep = "([^"\n]*)",)',lambda m:m.group(1)+'\n    menu_close = "'+("Close" if "leep" in m.group(2) else "Fechar")+'",',s); assert n==2
open(p,"w",encoding="utf8",newline="").write(s)
