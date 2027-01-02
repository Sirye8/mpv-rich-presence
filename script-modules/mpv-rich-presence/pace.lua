-- SPDX-License-Identifier: AGPL-3.0-or-later
-- While a video plays, mpv draws the panel only together with a new video frame, which is 24 times a
-- second for most films. As long as something of the panel is on screen, mpv draws it between those as well,
-- so the panel can move at the speed of the display. About once a second mpv is busy with its cache and doesn't do
-- that for a tenth of a second, so each picture of the film is also shown a few times. Where that costs next to nothing it
-- is as often as the display does, and nothing has to be drawn in between.
-- Every picture is one of the film, and the sound still sets the time.
return function(options)
    local M={}
    local visible={}
    local label="@rich-presence-pace"
    local divisor,release,guard,drops
    local rate,times,times_at,kept_option,given_up -- the pictures a second with the repeated ones, and how often each is there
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
        -- With little to do the card runs slower to save power, so the better of both counts.
        for _,pass in ipairs((mp.get_property_native("vo-passes") or {}).fresh or {}) do cost=cost+math.min(pass.avg or 0,pass.last or math.huge)/1e9 end
    end
    local screen
    local function display()
        local fps=tonumber(M.get("display-fps")) or 0
        -- That one is ours, or that of mpv-aura-osd: see `lift`.
        if fps==1000 then fps=screen or 0 else screen=fps end
        -- Any rate the screen has. mpv reports the one the window is on, also after it moved or changed.
        -- Some systems don't tell, and 60 is the most common.
        return fps>=10 and fps or 60
    end
    -- How often the panel is worth drawing.
    function M.rate()
        local slower=divisor or os.time()-lowered_at<60 and lowered or 1
        return display()/slower
    end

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

    local function film() return value("container-fps")*math.max(.01,value("speed")) end
    -- Whether mpv should draw the panel between two pictures of the film. Then also whether the shaders stay aside.
    local function wanted()
        if options.menu_animations==false then return false end
        local vo=M.get("current-vo")
        if vo~="gpu-next" and vo~="gpu" then return false end
        local track=M.get("current-tracks/video")
        if type(track)~="table" or track.image or track.albumart or M.get("display-sync-active") then return false end
        if (cost or 0)==0 then measure() end
        -- Heavy shaders run again each time, and then most of the time goes to them.
        if cost*display()>.8 then lighten() end
        -- A film that is about as fast as the display moves the panel by itself.
        return film()*1.3<display()
    end

    -- mpv leaves the time between two pictures of a film to the next one, and the panel waits for that as well. Two
    -- things change it, and neither touches the film or its sound. With `video-timing-offset` at 0 mpv doesn't start on
    -- the next picture until it is due. And as long as messages of its own are on their way it puts off what scripts
    -- draw, until something like `show-progress` has it look at them at once. That shows a bar unless `osd-bar` is off.
    local NUDGE={name="show-progress",_flags={"osd-bar"}}
    local free,own_offset,own_bar=false,nil,nil
    -- How often to show each picture: as often as the display does, or so that there are at least 60 a second, or 96 where
    -- a film comes near that.
    local function few() return math.ceil((film()<45 and 60 or 96)/film()) end
    local function repeats()
        local film=film()
        if given_up or film<=1 then return 1 end
        local function fits(count,share) return count<=(times or 99) and film*count*(aside and 0 or cost or 0)<=share end
        -- A whole number of times where that comes out at the rate of the display.
        local most=display()/film
        local whole=math.floor(most*1.01)
        if whole>most*.99 then most=whole end
        if fits(most,.7) then return math.max(1,most) end
        -- Each of them also goes through the shaders of the user, and what is drawn in between needs time as well.
        most=math.min(most,few())
        while most>1 and not fits(most,.5) do most=most-1 end
        return math.max(1,most)
    end
    local repeat_pictures
    -- What mpv-aura-osd has them repeated at. To swap one filter for another stops the picture for a moment, so that of the
    -- one who came first stays. It gives the computer less to do by the same rule as the guard below, and that counts here too.
    local theirs,eased
    -- Those that mpv had ready come first, and until they are through the panel is still drawn in between.
    local arriving
    function repeat_pictures(count)
        local wanted=count>1 and value("container-fps")*count or nil
        if wanted and not rate and not times and theirs and (eased or theirs>=wanted*.97) then return end
        if rate==wanted or rate and wanted and math.abs(rate-wanted)<.01 then return end
        if wanted then
            -- Saved playback positions must not remember this filter.
            if not rate then
                for _,name in ipairs(M.get("watch-later-options") or {}) do if name=="vf" then kept_option=true end end
                if kept_option then M.send({"change-list","watch-later-options","remove","vf"}) end
            end
            if not rate then
                if arriving then arriving:kill() end
                arriving=mp.add_timeout(.2,function() arriving=nil end)
            end
            rate=wanted
            M.send({"no-osd","vf","add",string.format("%s:lavfi=[fps=%.6f]",label,wanted)},function() given_up=true; repeat_pictures(1) end)
        else
            rate=nil
            M.send({"no-osd","vf","remove",label})
            if kept_option then M.send({"change-list","watch-later-options","append","vf"}); kept_option=nil end
        end
    end
    local function none() end
    local moved,patience,since,missed,busy=0,8,0,0,0
    function M.nudge() moved=os.time(); if free and (arriving or not ((rate or theirs or 0)*value("speed")>display()*.9)) then mp.command_native_async(NUDGE,none) end end
    local function hold()
        if free then return end
        since,missed,busy=mp.get_time(),0,0
        free,own_bar=true,M.get("osd-bar") and "yes" or nil
        if own_bar then M.send({"no-osd","set","osd-bar","no"}) end
        M.send({"no-osd","set","video-timing-offset","0"})
        drops=nil
        repeat_pictures(repeats())
        guard=mp.add_periodic_timer(.25,function()
            -- A computer that can't keep up, or a film full of signs, gets less to do before the film suffers.
            local now=value("frame-drop-count")
            local lost=drops and now-drops or 0
            drops=now
            -- It may only have been busy for a moment. Another try stops the picture for a blink, so it waits until nothing
            -- moves, and longer each time.
            if (times or divisor) and lost==0 and os.time()-times_at>patience and os.time()-moved>1 then
                times,divisor,lowered,patience,drops=nil,nil,nil,patience*2,nil
                repeat_pictures(repeats())
                return
            end
            -- What is lost is mostly one of many times that the same picture is shown.
            local late=math.abs(number("avsync"))>=.1
            local often=(rate or theirs or 0)*value("speed")
            local time=mp.get_time()
            local most
            if late then since,missed,busy=time,0,0
            elseif theirs and not rate then since,missed,busy=time,0,0; return
            elseif often>0 then
                -- Up to a quarter of them can go: hardly a picture of the film is missed, and a lower rate moves worse. So
                -- this takes two bad seconds in a row, which is more than the load of something opening. Where most are
                -- gone one is enough, and then the panel moves better without any.
                missed=missed+lost
                if time-since<.99 then return end
                local share=missed/(time-since)/often
                most=share>=.65
                busy=most and 2 or share>=.25 and busy+1 or 0
                since,missed=time,0
                if busy<2 then return end
                busy=0
            elseif lost<3 then return end
            drops=nil
            if rate or theirs and not times then
                local now=repeats()
                times,times_at=most and 1 or now>few() and few() or now-1,os.time()
                repeat_pictures(repeats())
                return
            end
            divisor=math.min((divisor or 1)+1,4)
            lowered,lowered_at=divisor,os.time()
            times_at=lowered_at
        end)
    end
    -- mpv draws for scripts no more often than the screen shows pictures, and lets a request that comes a hair too early
    -- wait for a whole picture more. So while something moves it is told that the screen is faster. Where it can't tell
    -- the rate of the screen it doesn't do that.
    local lifted,own_rate=false,nil
    local function lift(on)
        if on==lifted then return end
        if on then
            own_rate=own_rate or mp.get_property_number("override-display-fps",0)
            if own_rate>0 or display()<10 or not screen or screen<10 then return end
        end
        lifted=on
        M.send({"no-osd","set","override-display-fps",on and "1000" or "0"})
    end
    mp.observe_property("override-display-fps","number",function(_,now)
        -- mpv-aura-osd does the same and has just finished.
        if lifted and now==0 then lifted=false; lift(true) end
    end)
    -- Its rate is told again once mpv goes by the real one.
    mp.observe_property("display-names","native",function(_,names) if lifted and names then lift(false); mp.add_timeout(.2,function() if next(visible) then lift(true) end end) end end)
    mp.observe_property("vf","native",function(_,list)
        local before=theirs
        theirs=nil
        for _,filter in ipairs(type(list)=="table" and list or {}) do
            if filter.label=="aura-pace" and filter.enabled~=false then theirs=tonumber(tostring((filter.params or {}).graph):match("^fps=([%d.]+)")) end
        end
        if free and before and not rate and not M.get("pause") then
            -- While something of ours is open it only goes when it was too much.
            if not theirs then times,times_at=1,os.time() end
            eased=theirs and (theirs<before*.97 or eased and theirs<before*1.03)
        end
        if free and not M.get("pause") then repeat_pictures(repeats()) end
    end)
    local function let_go(keep)
        if guard then guard:kill(); guard=nil end
        if not keep then give_back() end
        divisor,eased=nil,nil
        if not free then return end
        free=false
        repeat_pictures(1)
        M.send({"no-osd","set","video-timing-offset",tostring(own_offset)})
        if own_bar then M.send({"no-osd","set","osd-bar",own_bar}); own_bar=nil end
    end

    function M.update()
        lift(options.menu_animations~=false and next(visible)~=nil)
        -- While the film is paused mpv draws whenever something changes.
        if M.get("pause") or M.get("idle-active") then return end
        if next(visible) and wanted() then hold(); repeat_pictures(repeats()) else let_go(next(visible)~=nil) end
    end

    function M.show(owner,on)
        if (visible[owner]==true)==on then return end
        visible[owner]=on or nil
        if release then release:kill(); release=nil end
        if on then
            -- The computer may only have been busy with something else.
            if times and os.time()-times_at>20 then times=nil end
            hurry(true)
            M.update()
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

    mp.observe_property("pause","bool",function(_,paused) M.set("pause",paused); if paused==false and (next(visible) or free) then M.update() end end)
    -- Right after mpv starts this isn't known yet, and the panel can be open by then.
    mp.observe_property("current-vo","string",function(_,now) M.set("current-vo",now); if next(visible) then M.update() end end)
    for _,name in ipairs({"speed","display-fps"}) do
        mp.observe_property(name,"number",function(_,now)
            M.set(name,now)
            -- Kept from the start: mpv-aura-osd may have changed it by the time something opens here.
            if name=="display-fps" and now and now~=1000 then screen=now end
            if free then M.update() end
        end)
    end
    -- mpv-aura-osd has it at 0 for the same reason at times, which is not what to go back to. At the start it is still
    -- that of the user.
    own_offset=mp.get_property_number("video-timing-offset",.05)
    mp.observe_property("video-timing-offset","number",function(_,now)
        if now and now~=0 then own_offset=now; if free then M.send({"no-osd","set","video-timing-offset","0"}) end end
    end)

    -- A second after playback starts or the window changes its size, everything is known before the first opening.
    -- What mpv does for the first time takes several times as long, so the glass is tried once, without anything to see.
    local later,rehearsed
    local function prepare()
        if later then later:kill() end
        later=mp.add_timeout(1,function()
            later=nil
            if next(visible) then prepare(); return end
            measure()
            for _,name in ipairs({"pause","current-vo","current-tracks/video","container-fps","speed","watch-later-options","osd-bar","frame-drop-count","display-sync-active","idle-active",
                "glsl-shaders","current-tracks/sub/codec","osd-dimensions","osd-scale-by-window","display-hidpi-scale","user-data/osc/margins","mouse-pos"}) do M.get(name) end
            if rehearsed or M.get("pause") then return end
            rehearsed=M.rehearse and M.rehearse()
        end)
    end
    mp.observe_property("osd-dimensions","native",function(_,now) M.set("osd-dimensions",now); prepare() end)
    mp.register_event("start-file",function() given_up,divisor,times,cost,lowered=nil,nil,nil,nil,nil; let_go() end)
    mp.register_event("playback-restart",function()
        -- A new file: its values are asked for, since the changes may not be reported yet.
        for _,name in ipairs({"current-tracks/video","container-fps"}) do M.set(name,(mp.get_property_native(name))) end
        -- Another part of the film may have fewer signs.
        times,patience=nil,8
        prepare()
        if next(visible) then M.update() end
    end)
    return M
end
