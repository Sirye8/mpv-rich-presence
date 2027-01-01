-- SPDX-License-Identifier: AGPL-3.0-or-later
-- While a video plays, mpv draws the panel only together with a new video frame, which is 24 times a
-- second for most films. As long as something of the panel is on screen, every frame is repeated as
-- often as the display refreshes, so the panel can move at that speed. The sound still sets the time.
return function(options)
    local label="@rich-presence-pace"
    local M={}
    local visible={}
    local rate,divisor,given_up,release,guard,kept_option
    local drops,bad=0,0

    -- During playback mpv answers a question only between two video frames. What is needed for every
    -- picture of the panel is therefore kept up to date instead of asked for.
    local known,seen={},{}
    function M.get(name)
        if seen[name]==nil then
            seen[name]=false
            mp.observe_property(name,"native",function(_,value) known[name],seen[name]=value,true end)
        end
        if seen[name] then return known[name] end
        -- Without the error text that mpv adds for a value it doesn't have.
        return (mp.get_property_native(name))
    end
    -- For a change that someone else heard of first.
    function M.set(name,value) if seen[name] then known[name]=value end end
    -- Runs a command without waiting until mpv gets to it. Commands still run in order.
    function M.send(command,failed)
        mp.command_native_async(command,function(ok) if not ok and failed then failed() end end)
    end

    local function number(name) return tonumber(mp.get_property_number(name,0)) or 0 end
    local function display()
        local fps=tonumber(M.get("display-fps")) or 0
        -- Any rate the screen has. mpv reports the one the window is on, also after it moved or changed.
        -- Some systems don't tell, and 60 is the most common.
        return fps>=10 and fps or 60
    end
    -- How often the panel is worth drawing.
    function M.rate() return display() end

    -- The rate to repeat frames at, or nil when the video is better left alone.
    local function target()
        if given_up or options.menu_animations==false then return end
        local vo=mp.get_property("current-vo")
        if vo~="gpu-next" and vo~="gpu" then return end
        local track=mp.get_property_native("current-tracks/video")
        if type(track)~="table" or track.image or track.albumart then return end
        if mp.get_property("display-sync-active")=="yes" then return end
        local source=number("container-fps")
        local wanted=display()/math.max(.01,number("speed"))
        -- Heavy shaders run again for every repeated frame, so they set a limit.
        local cost=0
        for _,pass in ipairs((mp.get_property_native("vo-passes") or {}).fresh or {}) do cost=cost+(pass.avg or 0)/1e9 end
        local limit=cost>0 and .8/cost or math.huge
        local parts=divisor or 1
        while wanted/parts>limit and parts<8 do parts=parts+1 end
        divisor=parts
        wanted=wanted/parts
        if source<=0 or wanted<source*1.1 then return end
        return wanted
    end

    local function remove()
        if guard then guard:kill(); guard=nil end
        if not rate then return end
        rate,divisor=nil,nil
        M.send({"no-osd","vf","remove",label})
        if kept_option then M.send({"change-list","watch-later-options","append","vf"}); kept_option=nil end
    end
    local function add(wanted)
        if rate and math.abs(rate-wanted)<.01 then return end
        -- Saved playback positions must not remember this filter.
        if not rate then
            for _,name in ipairs(mp.get_property_native("watch-later-options") or {}) do
                if name=="vf" then kept_option=true end
            end
            if kept_option then M.send({"change-list","watch-later-options","remove","vf"}) end
        end
        rate=wanted
        M.send({"no-osd","vf","add",string.format("%s:lavfi=[fps=%.3f]",label,wanted)},function() given_up=true; remove() end)
        drops,bad=number("frame-drop-count"),0
        if guard or not rate then return end
        guard=mp.add_periodic_timer(1,function()
            local now=number("frame-drop-count")
            bad=now-drops>rate*.45 and bad+1 or 0
            drops=now
            if bad<3 then return end
            -- Half of the frames come too late for a while, so every second one is as good and more even.
            divisor=(divisor or 1)+1
            if divisor>4 then given_up=true end
            M.update()
        end)
    end

    function M.update()
        -- A filter that changes on a paused video makes mpv seek, and mpv draws freely then anyway.
        if mp.get_property_native("pause") or mp.get_property_native("idle-active") then return end
        local wanted=next(visible) and target()
        if wanted then add(wanted) else remove() end
    end

    function M.show(owner,on)
        if (visible[owner]==true)==on then return end
        visible[owner]=on or nil
        if release then release:kill(); release=nil end
        if on then M.update()
        elseif not next(visible) then
            -- One prompt often follows another.
            release=mp.add_timeout(.7,function() release=nil; M.update() end)
        end
    end

    mp.observe_property("pause","bool",function(_,paused) if paused==false and (next(visible) or rate) then M.update() end end)
    mp.observe_property("speed","number",function() if rate then M.update() end end)
    mp.observe_property("display-fps","number",function() if rate then M.update() end end)
    mp.register_event("start-file",function() given_up,divisor=nil,nil; remove() end)
    mp.register_event("playback-restart",function() if next(visible) then M.update() end end)
    return M
end
