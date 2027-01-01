-- SPDX-License-Identifier: AGPL-3.0-or-later
-- Subtitles behind the panel: where the soft patches go, which colour they have and when mpv is asked for a picture.
local real=mp
local function run()
    mp={msg=real.msg}
    local ffi=require("ffi")
    local now,timers,watched,events,asked,drawn=100,{},{},{},{},nil
    mp.get_time=function() return now end
    mp.add_timeout=function(seconds,fn)
        local timer={at=now+seconds,fn=fn,kill=function(self) self.dead=true end}
        timers[#timers+1]=timer
        return timer
    end
    mp.add_periodic_timer=function(seconds,fn)
        local timer=mp.add_timeout(seconds,fn)
        timer.every=seconds
        return timer
    end
    local function pass(seconds)
        local finish=now+seconds
        while true do
            local first
            for _,timer in ipairs(timers) do if not timer.dead and timer.at<=finish and (not first or timer.at<first.at) then first=timer end end
            if not first then break end
            now=first.at
            if first.every then first.at=now+first.every else first.dead=true end
            first.fn()
        end
        now=finish
    end
    mp.observe_property=function(name,_,fn) watched[name]=fn end
    mp.unobserve_property=function() watched={} end
    mp.register_event=function(name,fn) events[name]=fn end
    mp.unregister_event=function() events={} end
    mp.create_osd_overlay=function() return {id=7} end
    mp.command_native_async=function(command,fn)
        if command.name=="screenshot-raw" then asked[#asked+1]={flags=command.flags,fn=fn}
        else drawn=command.data; fn(true) end
    end
    local function say(name,value) watched[name](name,value) end
    -- A film in one colour, with a white sign in it.
    local W,H=640,360
    local function picture(sign,r,g,b)
        local data=ffi.new("uint8_t[?]",W*H*4)
        for y=0,H-1 do for x=0,W-1 do
            local at=(y*W+x)*4
            local white=sign and x>=sign[1] and x<sign[3] and y>=sign[2] and y<sign[4]
            data[at],data[at+1],data[at+2]=white and 255 or b,white and 255 or g,white and 255 or r
        end end
        return {w=W,h=H,stride=W*4,format="bgr0",data=ffi.string(data,W*H*4)}
    end
    local function answer(sign)
        if not (#asked==2 and asked[1].flags=="subtitles" and asked[2].flags=="video") then error("The two pictures were not asked for together",2) end
        local two=asked
        asked={}
        two[1].fn(true,picture(sign,40,80,120)); two[2].fn(true,picture(nil,40,80,120))
    end
    local function rest() if #asked>0 then answer({400,330,600,350}) end end
    local function places()
        local list={}
        for x,y,colour,alpha in (drawn or ""):gmatch("\\pos%((%-?%d+),(%-?%d+)%).-\\1c&H(%x+)&\\1a&H(%x+)&") do
            list[#list+1]={x=tonumber(x),y=tonumber(y),colour=colour,alpha=tonumber(alpha,16)}
        end
        return list
    end

    local signs=dofile(os.getenv("MPVRP_MODULES").."/signs.lua")({})
    signs.place()
    assert(not next(watched),"Subtitles were watched without a panel")
    -- The window shows the film twice as large, with a black bar of 40 above and below.
    local panel={panel={100,100,700,600,18,1}}
    signs.place(panel,false,false,false)
    say("osd-dimensions",{w=1280,h=800,ml=0,mr=0,mt=40,mb=40})
    say("sid",1); say("sub-visibility",true); say("pause",false)
    pass(5)
    assert(#asked==0,"A film without a line was photographed")

    say("sub-text","Sign")
    answer({100,100,200,130})
    pass(.55)
    local list=places()
    assert(#list>0,"A sign behind the panel stayed sharp")
    for _,at in ipairs(list) do
        assert(at.x>130 and at.x<440 and at.y>150 and at.y<350,"A patch is far from the sign")
        assert(at.alpha==0,"A patch let the sign through")
    end
    assert(drawn:find("\\clip(100,140,700,640)",1,true),"The patches are not cut off at the edge of the panel")
    -- A new one is checked again soon, in case it moves. After that every two seconds.
    answer({100,100,200,130}); pass(1.5)
    assert(#asked==0,"A sign that stays was photographed too often")
    pass(1); answer({100,100,200,130}); pass(.3)
    -- The panel fades out: so do the patches.
    signs.place({panel={100,100,700,600,18,.5}},false,false,false)
    assert(places()[1].alpha==128,"The patches did not fade with the panel")
    signs.place(panel,false,false,false)

    say("sub-text",""); pass(1)
    assert(drawn=="","The patches stayed after the line was gone")
    pass(10)
    assert(#asked==0,"mpv was asked without a line")

    -- A line beside the panel needs nothing.
    say("sub-text","Below"); answer({400,330,600,350}); pass(1)
    assert(drawn=="","A line beside the panel was covered")
    -- Nothing moves while it is paused, so one look is enough.
    rest(); say("pause",true); pass(3); rest()
    pass(10)
    assert(#asked==0,"A paused film was photographed again and again")

    -- Signs drawn anew with every frame must not ask with every frame.
    say("pause",false); pass(1); rest()
    local count=0
    signs.place(); signs.place(panel,false,false,false)
    say("osd-dimensions",{w=1280,h=800,ml=0,mr=0,mt=40,mb=40}); say("sid",1)
    for i=1,48 do
        say("sub-text","frame "..i)
        if #asked>0 then count=count+1; answer({100+i,100,200+i,130}) end
        pass(1/24)
    end
    assert(count>=3 and count<=5,"A moving sign was photographed "..count.." times in two seconds")

    -- Subtitles that are pictures have no text.
    pass(1); rest(); say("sub-text",""); pass(1)
    say("current-tracks/sub/codec","hdmv_pgs_subtitle"); pass(1)
    assert(#asked==2,"Picture subtitles were missed")
    answer({100,100,200,130}); pass(.5)
    assert(#places()>0)
    say("sub-visibility",false); pass(.5)
    assert(drawn=="","Hidden subtitles were covered")
    say("sub-visibility",true); pass(.6)

    -- The panel closes while the pictures are on their way.
    local late=asked
    signs.place()
    for _,one in ipairs(late) do one.fn(true,picture(nil,0,0,0)) end
    pass(5)
    asked={}
    assert(drawn=="" and not next(watched) and not next(events),"Something was left behind after the panel closed")
end

local ok,err=pcall(run)
mp=real
if not ok then mp.msg.error(err) end
mp.add_timeout(.15,function() mp.commandv("quit",ok and "0" or "1") end)
