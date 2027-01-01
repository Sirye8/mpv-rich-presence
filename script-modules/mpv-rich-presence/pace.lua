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
    -- What the computer could not keep up with a moment ago, it can't at the next opening either.
    local lowered,lowered_at=nil,0

    -- During playback mpv answers a question only between two video frames. What is needed for every
    -- picture of the panel is therefore kept up to date instead of asked for.
    local known,seen={},{}
    function M.get(name)
        if not seen[name] then
            -- The first answer is kept as well: mpv only reports changes once the script has nothing left to do,
            -- and an opening panel asks for the same things many times before that.
            -- Without the error text that mpv adds for a value it doesn't have.
            known[name]=(mp.get_property_native(name))
            seen[name]=true
            mp.observe_property(name,"native",function(_,value) known[name]=value end)
        end
        return known[name]
    end
    -- For a change that someone else heard of first.
    function M.set(name,value) if seen[name] then known[name]=value end end
    -- Runs a command without waiting until mpv gets to it. Commands still run in order.
    function M.send(command,failed,done)
        mp.command_native_async(command,function(ok)
            if not ok and failed then failed() end
            if done then done() end
        end)
    end

    -- Only the first answer: mpv adds an error text when there is none, such as the sound of a silent video.
    local function number(name) return tonumber((mp.get_property_number(name,0))) or 0 end
    local function value(name) return tonumber((M.get(name))) or 0 end
    -- Seconds the graphics card needs for a video frame. mpv takes a while to tell, so it is asked before
    -- something opens.
    local cost
    local function measure()
        cost=0
        for _,pass in ipairs((mp.get_property_native("vo-passes") or {}).fresh or {}) do cost=cost+(pass.avg or 0)/1e9 end
    end
    local function display()
        local fps=tonumber(M.get("display-fps")) or 0
        -- Any rate the screen has. mpv reports the one the window is on, also after it moved or changed.
        -- Some systems don't tell, and 60 is the most common.
        return fps>=10 and fps or 60
    end
    -- How often the panel is worth drawing.
    function M.rate() return display() end

    -- Shaders of the user run again for every repeated frame. Someone who wants that can have them set aside while
    -- the panel is open, when they are what keeps it from moving at the rate of the display.
    local light,aside=false,nil
    -- Those of the user first, then the glass of the panel and what mpv-aura-osd put there, which puts it back at once.
    local function shaders()
        local list,others={},{}
        for _,file in ipairs(M.get("glsl-shaders") or {}) do
            local into=(file:find("panel%-%a+%.glsl$") or file:find("aura%-%a+%.glsl$")) and others or list
            into[#into+1]=file
        end
        return list,others
    end
    local function lighten()
        if aside then return true end
        if not light or not next(visible) then return false end
        local list,others=shaders()
        if #list==0 then return false end
        aside,divisor=list,nil
        -- mpv reports the change later, and they may have to come back before that.
        M.set("glsl-shaders",others)
        for _,file in ipairs(list) do M.send({"change-list","glsl-shaders","remove",file}) end
        return true
    end
    local function give_back()
        local list=aside
        aside=nil
        -- A profile may have chosen others in the meantime.
        if not list or #shaders()>0 then return end
        local all={}
        for _,file in ipairs(list) do all[#all+1]=file end
        for _,file in ipairs(M.get("glsl-shaders") or {}) do all[#all+1]=file end
        M.set("glsl-shaders",all)
        for i=#list,1,-1 do M.send({"change-list","glsl-shaders","pre",list[i]}) end
    end

    -- With a busy processor the panel gets its turn too late. Windows gives it one sooner for as long as it is open.
    local priority
    local function hurry(on)
        if on and not priority then
            local now=mp.get_property("priority")
            if now~="no" and now~="" and now~="normal" then return end
            priority=now
            M.send({"set","priority","abovenormal"})
        elseif not on and priority then
            -- "no" would leave it as it is.
            M.send({"set","priority","normal"})
            priority=nil
        end
    end

    -- The rate to repeat frames at, or nil when the video is better left alone. Then also whether the shaders stay aside.
    local function target()
        if given_up or options.menu_animations==false then return end
        local vo=M.get("current-vo")
        if vo~="gpu-next" and vo~="gpu" then return end
        local track=M.get("current-tracks/video")
        if type(track)~="table" or track.image or track.albumart then return end
        if M.get("display-sync-active") then return end
        local source=value("container-fps")
        local wanted=display()/math.max(.01,value("speed"))
        if source<=0 or wanted<source*1.1 then return end
        if (cost or 0)==0 then measure() end
        -- A film this fast moves the panel well enough by itself. Every repeated frame has to come in the time of one
        -- refresh, and a late one can take a frame of the film with it.
        local film=source*math.max(.01,value("speed"))
        if film>=45 then return nil,cost*film>.5 and lighten() end
        -- Heavy shaders run again for every repeated frame, so they set a limit.
        local limit=cost>0 and .8/cost or math.huge
        if wanted>limit and lighten() then limit=math.huge end
        local parts=divisor or os.time()-lowered_at<60 and lowered or 1
        while wanted/parts>limit and parts<8 do parts=parts+1 end
        divisor=parts
        wanted=wanted/parts
        if wanted<source*1.1 then return end
        return wanted
    end

    local function remove(keep)
        if guard then guard:kill(); guard=nil end
        if not keep then give_back() end
        divisor=nil
        if not rate then return end
        rate=nil
        M.send({"no-osd","vf","remove",label})
        if kept_option then M.send({"change-list","watch-later-options","append","vf"}); kept_option=nil end
    end
    local function add(wanted)
        if rate and math.abs(rate-wanted)<.01 then return end
        -- Saved playback positions must not remember this filter.
        if not rate then
            for _,name in ipairs(M.get("watch-later-options") or {}) do
                if name=="vf" then kept_option=true end
            end
            if kept_option then M.send({"change-list","watch-later-options","remove","vf"}) end
        end
        rate=wanted
        M.send({"no-osd","vf","add",string.format("%s:lavfi=[fps=%.3f]",label,wanted)},function() given_up=true; remove() end)
        drops,bad=nil,0
        if guard or not rate then return end
        guard=mp.add_periodic_timer(1,function()
            local now=value("frame-drop-count")
            bad=drops and now-drops>rate*.45 and bad+1 or 0
            drops=now
            -- Without the shaders it can still be too much.
            local spent=0
            if aside then for _,pass in ipairs((mp.get_property_native("vo-passes") or {}).fresh or {}) do spent=spent+(pass.avg or 0)/1e9 end end
            if spent*rate>.95 then bad=2 end
            -- The film itself falls behind the sound. It matters more than the panel.
            local late=number("avsync")>.1
            if bad<2 and not late then return end
            -- Half of the frames come too late for a while, so every second one is as good and more even.
            bad,drops=0,nil
            divisor=(divisor or 1)+(late and 2 or 1)
            lowered,lowered_at=math.min(divisor,4),os.time()
            if divisor>4 then given_up=true end
            M.update()
        end)
    end

    function M.update()
        -- A filter that changes on a paused video makes mpv seek, and mpv draws freely then anyway.
        if M.get("pause") or M.get("idle-active") then return end
        local wanted,keep
        if next(visible) then wanted,keep=target() end
        if wanted then add(wanted) else remove(keep) end
    end

    function M.show(owner,on)
        if (visible[owner]==true)==on then return end
        visible[owner]=on or nil
        if release then release:kill(); release=nil end
        if on then hurry(true); M.update()
        elseif not next(visible) then
            -- One prompt often follows another.
            release=mp.add_timeout(.7,function() release=nil; hurry(false); give_back(); M.update() end)
        end
    end
    function M.light(on)
        if light==on then return end
        light,divisor=on,nil
        if not on then give_back() end
        if next(visible) then M.update() end
    end

    mp.observe_property("pause","bool",function(_,paused) M.set("pause",paused); if paused==false and (next(visible) or rate) then M.update() end end)
    -- Right after mpv starts this isn't known yet, and the panel can be open by then.
    mp.observe_property("current-vo","string",function(_,now) M.set("current-vo",now); if next(visible) then M.update() end end)
    mp.observe_property("speed","number",function(_,now) M.set("speed",now); if rate or next(visible) then M.update() end end)
    mp.observe_property("display-fps","number",function(_,now) M.set("display-fps",now); if rate then M.update() end end)

    -- A second after playback starts or the window changes its size, everything is known before the first opening.
    -- What mpv does for the first time takes several times as long, so the glass and the filter are tried once,
    -- without anything to see.
    local later,rehearsed
    local function prepare()
        if later then later:kill() end
        later=mp.add_timeout(1,function()
            later=nil
            if next(visible) then prepare(); return end
            measure()
            for _,name in ipairs({"pause","current-vo","current-tracks/video","container-fps","display-sync-active","idle-active",
                "glsl-shaders","current-tracks/sub/codec","osd-dimensions","osd-scale-by-window","display-hidpi-scale","user-data/osc/margins","mouse-pos"}) do M.get(name) end
            if rehearsed or M.get("pause") then return end
            local wanted=target()
            if wanted then add(wanted) end
            -- The glass is also needed over a film that needs no filter.
            local glass=M.rehearse and M.rehearse()
            if not wanted and not glass then return end
            rehearsed=true
            mp.add_timeout(.3,M.update)
        end)
    end
    mp.observe_property("osd-dimensions","native",function(_,now) M.set("osd-dimensions",now); prepare() end)
    mp.register_event("start-file",function() given_up,divisor,cost,lowered=nil,nil,nil,nil; remove() end)
    mp.register_event("playback-restart",function()
        -- A new file: its values are asked for, since the changes may not be reported yet.
        for _,name in ipairs({"current-tracks/video","container-fps"}) do M.set(name,(mp.get_property_native(name))) end
        prepare()
        if next(visible) then M.update() end
    end)
    return M
end
