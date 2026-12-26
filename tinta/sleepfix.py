# SPDX-License-Identifier: AGPL-3.0-or-later
# sleepfix.py TINTA_DIR : the power button works while Tinta is open. Tinta held powerd's preventScreenSaver at 1,
# and then powerd ignores the button. Now it restarts powerd's idle timer instead, and turns the button (or a
# cover) into its own sleep page. Run by build.sh after restyle.py.
import sys
R=sys.argv[1].rstrip("/")+"/"
def ed(f,*pairs):
    p=R+f; s=open(p,encoding="utf8",newline="").read()
    for a,b in pairs:
        assert s.count(a)==1,(f,s.count(a),a[:80]); s=s.replace(a,b)
    open(p,"w",encoding="utf8",newline="").write(s)

ed("device/backends/kindle.lua",
("""            wrap("intoScreenSaver", function(self, source)
                if S and S.sleeping then
                    self.screen_saver_mode = true
""","""            wrap("intoScreenSaver", function(self, source)
                -- the power button or the cover while awake: our own sleep page instead of KOReader's screensaver
                if S and not S.sleeping then pcall(M.enter, "power") end
                if S and S.sleeping then
                    S.in_ss = true                       -- powerd is on its way already: K.suspend must not press again
                    self.screen_saver_mode = true
"""),
("""                local r = orig_out(self, source)
                if S and S.sleeping""","""                if S then S.in_ss = false end
                local r = orig_out(self, source)
                if S and S.sleeping"""),
("""    -- attach: remember preventScreenSaver and hold it at 1 (R-P9, awake); returns the text for the log
    function K.attach()
        S.prevent_orig = get_prevent()
        S.prevent_awake = 1
        set_prevent(1)                       -- R-P9: the Tinta decides when the Kindle sleeps, not powerd
        return "preventScreenSaver was " .. tostring(S.prevent_orig) .. " via " .. tostring(S.prevent_via)
    end
""","""    -- attach: powerd keeps deciding about the power button (with preventScreenSaver at 1 it ignores it), so the
    -- switch is left alone; stay_awake() keeps powerd's own idle timer from running out before the Tinta's
    function K.attach()
        K.hook()
        return "power button enabled"
    end

    -- called on every tick while the Tinta does not want to sleep
    function K.stay_awake()
        local t = now()
        if S.poked_at and t >= S.poked_at and t - S.poked_at < M.POKE_S then return end
        S.poked_at = t
        set_int("touchScreenSaverTimeout", 1)
    end
"""),
("""        if S.prevent_orig ~= nil then set_prevent(S.prevent_orig) end
""","""        K.unhook()
        K.restore()
"""),
("    function K.stop() K.stop_pump(); K.unhook() end\n","    function K.stop() K.stop_pump() end\n"),
("""    -- after the sleep page settled (Wi-Fi already off): hold the KOReader hooks, prevent 0, powerButton 1, pump
    function K.suspend()
        K.hook()
        S.prevent_awake = get_prevent() or S.prevent_awake
        set_prevent(0)                                   -- R-P9
        S.last_tick = now()
        set_int("powerButton", 1)
""","""    -- after the sleep page settled (Wi-Fi already off): powerButton 1 unless the user pressed it, then the pump
    function K.suspend()
        S.last_tick = now()
        if not S.in_ss then
            S.prevent_was = get_prevent()                -- 1 when something else keeps the Kindle awake
            if S.prevent_was ~= 0 then set_prevent(0) end
            set_int("powerButton", 1)
        end
"""),
("""    -- the power button woke the tinta: preventScreenSaver back to what the Tinta held while awake (R-P9)
    function K.restore() set_prevent(S.prevent_awake or 1) end
""","""    -- the power button woke the tinta: preventScreenSaver back to what the others had
    function K.restore()
        if S.prevent_was == 1 then set_prevent(1) end
        S.prevent_was, S.in_ss, S.poked_at = nil, false, nil
    end
"""))
ed("device/sleep.lua",
("M.WIFI_POLL_S = 1\n","M.WIFI_POLL_S = 1\nM.POKE_S = 60               -- awake: powerd's idle timer (10 min) is restarted this often\n"),
("function M.active() return","-- the host's tick, while the idle time is not over: the device must not fall asleep by itself\nfunction M.stay_awake()\n    if S and not S.sleeping and S.backend.stay_awake then S.backend.stay_awake() end\nend\n\nfunction M.active() return"),
("--   Sleep.attach(host, opts)  Tinta opened: remember preventScreenSaver, hold it at 1 (R-P9, awake)\n--   Sleep.detach()            Tinta closed: stop everything, restore the remembered preventScreenSaver\n",
 "--   Sleep.attach(host, opts)  Tinta opened\n--   Sleep.stay_awake()        every tick while the idle time is not over\n--   Sleep.detach()            Tinta closed: stop everything\n"),
("-- reason: \"now\" | \"idle\" (only for the log)","-- reason: \"now\" | \"idle\" | \"power\" (only for the log)"))
ed("ui/host.lua",
('    if self:idleDue() then return self:sleepNow("idle") end       -- R-P4\n',
 '    if self:idleDue() then return self:sleepNow("idle") end       -- R-P4\n    if self.sleep and self.sleep.stay_awake then self.sleep.stay_awake() end\n'))

ed("tests/test_sleep.lua",
("""    eq("attach: preventScreenSaver held at 1 while awake", W.props.preventScreenSaver, "1")
    check("attach: set through liblipclua (string property)", W.calls[1] and W.calls[1][1] == "preventScreenSaver" and W.calls[1][3] == "string")
""","""    eq("attach: preventScreenSaver left alone (the power button works)", #calls_of(W, "preventScreenSaver"), 0)
    Sleep.stay_awake(); Sleep.stay_awake()
    eq("awake: powerd's idle timer restarted, once a minute", #calls_of(W, "touchScreenSaverTimeout"), 1)
    W.advance(Sleep.POKE_S); Sleep.stay_awake()
    eq("awake: restarted again a minute later", #calls_of(W, "touchScreenSaverTimeout"), 2)
"""),
('    eq("detach: the remembered value is restored", W.props.preventScreenSaver, "0")\n',
 '    eq("detach: preventScreenSaver still left alone", #calls_of(W, "preventScreenSaver"), 0)\n'),
('    eq("button: preventScreenSaver back to 1 (R-P9)", W.props.preventScreenSaver, "1")\n',
 '    eq("button: preventScreenSaver stays 0, as it was", W.props.preventScreenSaver, "0")\n'),
('    check("button: hooks removed (KOReader\'s methods are back)", W.device.intoScreenSaver == orig[1]\n        and W.device.outofScreenSaver == orig[2] and W.device.wakeupFromSuspend == orig[3])\n',''),
("""    Sleep.detach()
    eq("button then close: the original preventScreenSaver is restored", W.props.preventScreenSaver, "0")
end
""","""    Sleep.detach()
    check("close: hooks removed (KOReader's methods are back)", W.device.intoScreenSaver == orig[1]
        and W.device.outofScreenSaver == orig[2] and W.device.wakeupFromSuspend == orig[3])
end

-- the real power button while awake: powerd goes first, the sleep page follows, nothing is pressed again
do
    local W = world()
    install_powerd(W)
    W.wifi.on, W.wifi.connected = true, true
    Sleep.attach(W.host, { log_path = W.log_path })
    for round = 1, 2 do
        W.after_wake, W.wifi.on = nil, true
        W.props.state, W.suspend_pressed_at = "screenSaver", W.t
        W.device:intoScreenSaver()
        check("power " .. round .. ": the sleep page, not KOReader's screensaver", Sleep.active() and W.host.sleeping
            and count(W.host_calls, "draw") == round and count(W.orig_calls, "into") == 0)
        check("power " .. round .. ": KOReader told", count(W.orig_calls, "beforeSuspend") == round and W.device.screen_saver_mode)
        W.advance(Sleep.SETTLE_S + 8)
        eq("power " .. round .. ": the button is not pressed again", #calls_of(W, "powerButton"), 0)
        check("power " .. round .. ": Wi-Fi off, wake-up asked for", W.wifi.disable_calls == round and #calls_of(W, "rtcWakeup") > 0)
        W.props.state = "active"
        W.device:outofScreenSaver()
        check("power " .. round .. ": awake again", not Sleep.active() and W.after_wake ~= nil and W.after_wake.wifi == true)
        W.advance(5)
    end
    -- off and on again before the page has settled
    W.props.state, W.after_wake = "screenSaver", nil
    W.device:intoScreenSaver(); W.advance(1)
    W.props.state = "active"; W.device:outofScreenSaver(); W.advance(40)
    check("power: a quick second press wakes it", not Sleep.active() and W.after_wake ~= nil and #calls_of(W, "powerButton") == 0)
    -- the idle sleep still presses the button itself; a press by the user just before that counts instead
    Sleep.enter("idle"); W.advance(1)
    W.props.state = "screenSaver"; W.device:intoScreenSaver(); W.advance(6)
    check("idle, then the user's press: not pressed again", Sleep.active() and #calls_of(W, "powerButton") == 0)
    W.props.state = "active"; W.device:outofScreenSaver()
    Sleep.enter("idle"); W.advance(Sleep.SETTLE_S)
    eq("idle afterwards: pressed by the Tinta", #calls_of(W, "powerButton"), 1)
    Sleep.detach()
end

-- something else (a Quick Share session) keeps the Kindle awake: "Sleep now" pauses that and gives it back
do
    local W = world()
    install_powerd(W)
    W.props.preventScreenSaver = "1"
    Sleep.attach(W.host, { log_path = W.log_path })
    Sleep.enter("now")
    W.advance(Sleep.SETTLE_S + 4)
    eq("held by another: 0 while asleep", W.props.preventScreenSaver, "0")
    W.props.state = "active"
    W.device:outofScreenSaver()
    eq("held by another: 1 again after waking", W.props.preventScreenSaver, "1")
    Sleep.detach()
end
"""),
('    eq("abort: preventScreenSaver restored", W.props.preventScreenSaver, "1")\n',
 '    eq("abort: preventScreenSaver restored", W.props.preventScreenSaver, "0")\n'))
