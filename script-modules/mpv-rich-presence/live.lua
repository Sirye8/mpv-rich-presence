-- SPDX-License-Identifier: AGPL-3.0-or-later
-- Subtitles and signs below the glass. Next to a film that plays, mpv puts them on top of every shader, so they would
-- show through the panel. It puts them into the picture first when it keeps that picture, which it does for each one
-- while it steps through the film. `frame-step` with a very large number plays on as usual, with sound and without any
-- picture added, so the glass has every new picture with its signs in it.
-- mpv forgets the number at a jump and at a pause, and pauses a film that ends before it is used up.
return function(options)
    local M={}
    -- mpv-aura-osd does the same. Both add up, and mpv counts to two thousand million.
    local STEPS=10000000
    local wanted,stepping,works,kept=false,false,nil,nil
    local jumped=-9
    local function quiet(...) mp.command_native_async({"no-osd",...},function() end) end

    -- mpv older than 0.40 steps one picture at a time.
    function M.possible()
        if works==nil then
            works=false
            for _,command in ipairs(mp.get_property_native("command-list") or {}) do
                if command.name=="frame-step" then works=#(command.args or {})>0 end
            end
        end
        return works
    end
    local possible=M.possible
    -- A key that shows the next picture ends in a pause, but not with this many more to go.
    local keys
    local function set(on)
        if on==stepping then return end
        stepping=on
        if on and not keys then
            keys={}
            for _,binding in ipairs(mp.get_property_native("input-bindings") or {}) do
                if (binding.priority or 0)>=0 and (binding.cmd or ""):find("frame%-step") and not binding.key:find("[,%s]") then keys[#keys+1]=binding.key end
            end
        end
        for i,key in ipairs(keys or {}) do
            if on then mp.add_forced_key_binding(key,"step"..i,function() mp.set_property_bool("pause",true) end)
            else mp.remove_key_binding("step"..i) end
        end
    end
    local function step()
        -- It ends a pause, so what mpv last reported is not good enough.
        if not wanted or stepping or not possible() or mp.get_property_bool("pause")~=false or mp.get_property_bool("paused-for-cache") then return end
        -- mpv shows the sign of a pause while a film plays when something steps through it already. For one picture that
        -- is a key of the user, and the film would not stop after it. For many it is mpv-aura-osd, and that is enough.
        if (mp.get_property("osd-sym-cc") or ""):sub(-1)=="\2" then return end
        set(true)
        quiet("frame-step",tostring(STEPS),"play")
    end
    local function blend(now)
        if wanted and now=="no" then kept=now; quiet("set","blend-subtitles","yes") end
    end

    -- What the user has for `blend-subtitles`.
    function M.blending() return kept or mp.get_property("blend-subtitles") end

    -- Once the glass is gone the number is only in the way at the end of the film.
    local ending
    local function watch_end()
        if ending then ending:kill(); ending=nil end
        if wanted or not stepping then return end
        ending=mp.add_periodic_timer(1,function()
            if not stepping or wanted then ending:kill(); ending=nil; return end
            local left=mp.get_property_number("time-remaining",99)/math.max(.01,mp.get_property_number("speed",1))
            if left<2.5 and mp.get_property_bool("pause")==false then
                set(false)
                -- As one command nobody hears or sees the pause.
                mp.command("no-osd set pause yes; no-osd set pause no")
            end
        end)
    end

    function M.show(on)
        on=on and true or false
        if on~=wanted then
            wanted=on
            if on then
                if possible() then blend(mp.get_property("blend-subtitles")) end
                step()
            elseif kept then
                quiet("set","blend-subtitles",kept)
                kept=nil
            end
            watch_end()
        end
    end

    -- The pictures are over, and mpv paused because of the number. Nobody asked for that, so it goes on.
    -- From then on the time of the film is that of its sound.
    local function over()
        if mp.get_property_bool("eof-reached") then return true end
        if mp.get_time()-jumped<.2 and mp.get_property("loop-file")~="no" and mp.get_property_number("time-pos",99)<.2 then return true end
        local time,sound=mp.get_property_number("time-pos"),mp.get_property_number("audio-pts")
        return time and sound and math.abs(time-sound)<.00001
    end
    local unsure=0
    local function look()
        if unsure==0 then return end
        if over() then unsure=0; mp.set_property_bool("pause",false); return end
        unsure=unsure-1
        if unsure>0 then mp.add_timeout(.04,look) end
    end
    mp.observe_property("pause","bool",function(_,paused)
        if paused==false then unsure=0; step(); return end
        -- A film on repeat can have jumped to its beginning before this is told.
        if not paused or not stepping and mp.get_time()-jumped>.2 then return end
        unsure=6
        set(false)
        look()
    end)
    mp.observe_property("paused-for-cache","bool",function(_,waits) if waits then set(false) else step() end end)
    mp.observe_property("blend-subtitles","string",function(_,now) blend(now) end)
    mp.register_event("seek",function() if stepping then jumped=mp.get_time() end; set(false); step() end)
    mp.register_event("start-file",function() set(false) end)
    mp.register_event("file-loaded",step)
    -- Otherwise the next file would start paused.
    mp.add_hook("on_unload",10,function()
        if (stepping or unsure>0) and mp.get_property_bool("pause") then mp.set_property_bool("pause",false) end
        unsure=0
        set(false)
    end)
    return M
end
