-- SPDX-License-Identifier: AGPL-3.0-or-later
-- Copyright (C) 2026 Tinta contributors
-- Tinta restyle: line icons with smooth (anti-aliased) edges. Each icon is a list of strokes in its own small
-- coordinate box; the coverage of every pixel is worked out once per size and cached, then painted as grey runs.
local M = {}
local abs, min, max, floor, sqrt, pi = math.abs, math.min, math.max, math.floor, math.sqrt, math.pi
local atan2 = math.atan2 or math.atan
local function rad(d) return d * pi / 180 end

local function dist_line(x, y, s)
    local ax, ay, bx, by = s[2], s[3], s[4], s[5]
    local dx, dy = bx - ax, by - ay
    local t = max(0, min(1, ((x - ax) * dx + (y - ay) * dy) / (dx * dx + dy * dy)))
    local ex, ey = x - ax - t * dx, y - ay - t * dy
    return sqrt(ex * ex + ey * ey) - s[6] / 2
end
-- "a": arc cx, cy, r, from, to (degrees, clockwise from the right), stroke
local function dist_arc(x, y, s)
    local dx, dy, r, a0, a1 = x - s[2], y - s[3], s[4], rad(s[5]), rad(s[6])
    if (atan2(dy, dx) - a0) % (2 * pi) <= a1 - a0 then return abs(sqrt(dx * dx + dy * dy) - r) - s[7] / 2 end
    local x0, y0 = dx - r * math.cos(a0), dy - r * math.sin(a0)
    local x1, y1 = dx - r * math.cos(a1), dy - r * math.sin(a1)
    return sqrt(min(x0 * x0 + y0 * y0, x1 * x1 + y1 * y1)) - s[7] / 2
end
-- "r": rounded rectangle x, y, w, h, radius, stroke (nil = filled); the stroke is centred on the edge
local function dist_rect(x, y, s)
    local r = s[6]
    local qx = abs(x - s[2] - s[4] / 2) - s[4] / 2 + r
    local qy = abs(y - s[3] - s[5] / 2) - s[5] / 2 + r
    local ox, oy = max(qx, 0), max(qy, 0)
    local d = sqrt(ox * ox + oy * oy) + min(max(qx, qy), 0) - r
    return s[7] and abs(d) - s[7] / 2 or d
end
local DIST = { l = dist_line, a = dist_arc, r = dist_rect }

local function arcs(sw) return { "a", 17, 24.3, 20, -134.4, -45.6, sw }, { "a", 17, 25.9, 12, -131.8, -48.2, sw } end
local wo, wi = arcs(4)
M.SHAPES = {
    wifi_on = { 34, 28, wo, wi, { "a", 17, 23, 0.5, 0, 360, 5 } },
    wifi_connecting = { 34, 28, wi, { "a", 17, 23, 0.5, 0, 360, 5 } },
    wifi_off = { 34, 28, wo, wi, { "a", 17, 23, 0.5, 0, 360, 5 }, cut = { "l", 6, 1, 29, 27, 9 }, over = { "l", 6, 1, 29, 27, 3 } },
    bell = { 32, 32, { "a", 16, 12, 8, 180, 360, 3 }, { "l", 8, 12, 8, 19, 3 }, { "l", 24, 12, 24, 19, 3 }, { "l", 8, 19, 5, 24, 3 },
        { "l", 24, 19, 27, 24, 3 }, { "l", 5, 24, 27, 24, 3 }, { "a", 16, 26.5, 3, 20, 160, 3 } },
    gear = { 60, 60, { "a", 30, 30, 14.5, 0, 360, 7 }, { "l", 30, 5, 30, 12, 7 }, { "l", 30, 48, 30, 55, 7 }, { "l", 5, 30, 12, 30, 7 },
        { "l", 48, 30, 55, 30, 7 }, { "l", 12.3, 12.3, 17.3, 17.3, 7 }, { "l", 42.7, 42.7, 47.7, 47.7, 7 },
        { "l", 12.3, 47.7, 17.3, 42.7, 7 }, { "l", 42.7, 17.3, 47.7, 12.3, 7 } },
    house = { 60, 60, { "l", 8, 30, 30, 9, 5 }, { "l", 30, 9, 52, 30, 5 }, { "l", 14, 26, 14, 52, 5 }, { "l", 46, 26, 46, 52, 5 },
        { "l", 14, 52, 25, 52, 5 }, { "l", 35, 52, 46, 52, 5 }, { "l", 25, 38, 25, 52, 5 }, { "l", 35, 38, 35, 52, 5 }, { "l", 25, 38, 35, 38, 5 } },
    grid = { 60, 60, { "r", 8, 8, 19, 19, 3, 5 }, { "r", 33, 8, 19, 19, 3, 5 }, { "r", 8, 33, 19, 19, 3, 5 }, { "r", 30.5, 30.5, 24, 24, 5 } },
    back = { 60, 60, { "l", 38, 11, 19, 30, 5 }, { "l", 19, 30, 38, 49, 5 } },
    forward = { 60, 60, { "l", 22, 11, 41, 30, 5 }, { "l", 41, 30, 22, 49, 5 } },
    refresh = { 60, 60, { "a", 30, 31, 20, 5, 318, 5 }, { "l", 46, 5, 46, 18, 5 }, { "l", 46, 18, 33, 18, 5 } },
    bars = { 60, 60, { "l", 10, 15, 50, 15, 5 }, { "l", 10, 30, 50, 30, 5 }, { "l", 10, 45, 50, 45, 5 } },
}

local cache = {}
-- runs { y, x, length, coverage 0..1 } of an icon drawn as large as fits in w x h, centred
function M.runs(name, w, h)
    local key = name .. "/" .. w .. "x" .. h
    if cache[key] then return cache[key] end
    local def, out = M.SHAPES[name], {}
    local k = min(w / def[1], h / def[2])
    local ox, oy = (w - def[1] * k) / 2, (h - def[2] * k) / 2
    local function cov(d) return max(0, min(1, 0.5 - d * k)) end
    for y = 0, h - 1 do
        local start, level = 0, 0
        for x = 0, w do
            local c = 0
            if x < w then
                local px, py = (x + 0.5 - ox) / k, (y + 0.5 - oy) / k
                local d = math.huge
                for i = 3, #def do d = min(d, DIST[def[i][1]](px, py, def[i])) end
                c = cov(d)
                if def.cut then c = c * (1 - cov(DIST[def.cut[1]](px, py, def.cut))) end
                if def.over then c = max(c, cov(DIST[def.over[1]](px, py, def.over))) end
                c = floor(c * 15 + 0.5) / 15
            end
            if c ~= level or x == w then
                if level > 0 and x > start then out[#out + 1] = { y, start, x - start, level } end
                start, level = x, c
            end
        end
    end
    cache[key] = out
    return out
end

return M
