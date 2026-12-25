--[[
Adds Quick Share to the SimpleUI plugin, when that is installed: a button for
its bottom bar and an icon for its status bar. Uses only what SimpleUI offers
to other plugins (features/sui_quickactions, screens/sui_topbar_registry),
plus its tab and status bar settings to put both there once.

host = { dir, status(), label(short), tap() }; status() is "off", "starting", "on",
"receiving" or "problem". Returns nil without SimpleUI. Must run from init():
SimpleUI forgets tabs whose action does not exist yet when it starts.
]]
local _ = require("gettext")

local ID = "quickshare" -- saved in SimpleUI's settings: never change it
local EVENT = "QuickShareStateChanged"
local ICONS = { off = "off", starting = "on", on = "on", receiving = "receiving", problem = "problem" }

return function(host)
    local ok, QA = pcall(require, "features/sui_quickactions")
    local ok_config, Config = pcall(require, "infra/sui_config")
    local ok_store, Store = pcall(require, "infra/sui_store")
    if not (ok and ok_config and ok_store and type(QA) == "table" and QA.register) then return end

    local function icon() return host.dir .. "/icons/" .. ICONS[host.status()] .. ".svg" end
    local registered = pcall(QA.register, {
        id = ID,
        label = _("Quick Share"),
        icon = host.dir .. "/icons/off.svg",
        kind = "toggle", -- an open book stays open
        get_icon = icon,
        get_label = function() return host.label(#Config.loadTabConfig() > 5) end,
        is_active = function() -- false: drawn grey
            local status = host.status()
            return status ~= "off" and status ~= "starting"
        end,
        execute = host.tap,
    })
    if not registered then return end

    local ok_bar, StatusBar = pcall(require, "screens/sui_topbar_registry") -- newer than 3.2.0
    ok_bar = ok_bar and type(StatusBar) == "table" and pcall(StatusBar.registerItem, ID, _("Quick Share"), function()
        local status = host.status()
        if status == "on" or status == "receiving" then return "nerd:E701", "" end
    end, EVENT)

    local link = {}

    local function rebuild()
        local ok_core, Core = pcall(require, "infra/sui_core")
        local plugin = ok_core and Core.getLivePlugin and Core.getLivePlugin()
        if plugin and plugin._scheduleRebuild then plugin:_scheduleRebuild() end
    end

    local function position()
        for i, id in ipairs(Config.loadTabConfig()) do
            if id == ID then return i end
        end
    end

    --- Whether the button is in the bottom bar, and the bar is on.
    function link.shown()
        local fine, there = pcall(function()
            return Store:nilOrTrue("simpleui_enabled") and Store:nilOrTrue("simpleui_bar_enabled") and position() ~= nil
        end)
        return fine and there
    end

    --- Puts the button in the bar or takes it out. False when the bar is full.
    function link.setShown(on)
        local tabs = {}
        for _i, id in ipairs(Config.loadTabConfig()) do
            if id ~= ID then tabs[#tabs + 1] = id end
        end
        if on then
            if #tabs >= Config.effectiveMaxTabs() then return false end
            table.insert(tabs, tabs[#tabs] == "power" and #tabs or #tabs + 1, ID)
        end
        Config.saveTabConfig(tabs)
        rebuild()
        return true
    end

    --- The first time only: later the user may have moved or removed them.
    --- Call it once SimpleUI has started.
    function link.place()
        if not G_reader_settings:isTrue("quickshare_button_placed") then
            local fine, placed = pcall(function() return position() ~= nil or link.setShown(true) end)
            if fine and placed then G_reader_settings:saveSetting("quickshare_button_placed", true) end
        end
        if ok_bar and not G_reader_settings:isTrue("quickshare_icon_placed") then
            local fine = pcall(function()
                local bar = Config.getTopbarConfig()
                if not bar.side[ID] then
                    bar.side[ID] = "right"
                    table.insert(bar.order_right, 1, ID)
                    Config.saveTopbarConfig(bar)
                end
            end)
            if fine then G_reader_settings:saveSetting("quickshare_icon_placed", true) end
        end
    end

    --- Redraws the button and the icon.
    function link.changed()
        pcall(QA.refreshStates)
        if ok_bar then
            require("ui/uimanager"):broadcastEvent(require("ui/event"):new(EVENT))
        end
    end

    return link
end
