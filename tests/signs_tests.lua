-- SPDX-License-Identifier: AGPL-3.0-or-later
-- Subtitles behind the panel: where the soft patches go, which colour they have and when mpv is asked for a picture.
local real=mp
local function run()
    mp={msg=real.msg}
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
        local plain,white=string.char(b,g,r,0),string.char(255,255,255,0)
        local empty=plain:rep(W)
        local crossed=sign and plain:rep(sign[1])..white:rep(sign[3]-sign[1])..plain:rep(W-sign[3])
        local lines={}
        for y=0,H-1 do lines[#lines+1]=sign and y>=sign[2] and y<sign[4] and crossed or empty end
        return {w=W,h=H,stride=W*4,format="bgr0",data=table.concat(lines)}
    end
    local function answer(sign,film_only)
        if film_only then
            if not (#asked==1 and asked[1].flags=="video") then error("The colours were not renewed with the film alone",2) end
            local one=asked
            asked={}
            one[1].fn(true,picture(nil,40,80,120))
            return
        end
        if not (#asked==2 and asked[1].flags=="video" and asked[2].flags=="subtitles") then error("The two pictures were not asked for together",2) end
        local two=asked
        asked={}
        two[1].fn(true,picture(nil,40,80,120)); two[2].fn(true,picture(sign,40,80,120))
    end
    local function rest() if #asked>0 then answer({400,330,600,350},#asked==1) end end
    local function places()
        local list={}
        -- One line holds every other patch of a row, with see-through gaps in between.
        for line in (drawn or ""):gmatch("[^\n]+") do
            local x,y=line:match("\\pos%((%-?[%d.]+),(%-?%d+)%)")
            for tags,width in line:gmatch("{([^{}]*)}m 0 0 l (%d+) 0") do
                local colour,alpha=tags:match("\\1c&H(%x+)&\\1a&H(%x+)&")
                if colour then list[#list+1]={x=tonumber(x),y=tonumber(y),colour=colour,alpha=tonumber(alpha,16)} end
                x=x+width/8
            end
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
    pass(.3)
    local list=places()
    assert(#list>0,"A sign behind the panel stayed sharp")
    for _,at in ipairs(list) do
        assert(at.x>130 and at.x<440 and at.y>150 and at.y<350,"A patch is far from the sign")
        assert(at.alpha==0,"A patch let the sign through")
    end
    assert(drawn:find("\\clip(100,140,700,640)",1,true),"The patches are not cut off at the edge of the panel")
    for _,at in ipairs(list) do assert(at.colour=="785028","A patch does not have the colour of the film: "..at.colour) end
    -- A new one is checked again soon, in case it moves. After that only the film is looked at, every two seconds.
    assert(#asked==0); pass(.95); answer({100,100,200,130}); pass(1.5)
    assert(#asked==0,"A sign that stays was photographed too often")
    pass(.8); answer(nil,true); pass(.3)
    assert(#places()==#list,"The patches moved without a reason")
    -- The panel fades out: so do the patches.
    signs.place({panel={100,100,700,600,18,.5}},false,false,false)
    assert(places()[1].alpha==128,"The patches did not fade with the panel")
    signs.place(panel,false,false,false)

    -- The glass of mpv-aura-osd. Every look colours the patches like its shader does, also while it is paused and while
    -- one look turns into the next.
    say("pause",true); pass(6); rest(); pass(.3)
    for _,limit in ipairs({.9,.8,0,-.5}) do
        signs.place(panel,false,false,false,{saturation=1,limit=limit})
        local b,g,r=places()[1].colour:match("(%x%x)(%x%x)(%x%x)")
        local film={40/255,80/255,120/255}
        local light=.2126*film[1]+.7152*film[2]+.0722*film[3]
        for i,one in ipairs({r,g,b}) do
            local wanted
            if limit>0 then
                local part=math.max(0,math.min(1,(light-.6*(1-limit))/(1-.6*(1-limit))))
                part=part*part*(3-2*part)
                wanted=film[i]*(1-part+(1-limit)/light*part)
            else
                local part=math.max(0,math.min(1,(-limit-light)/(1-light)))
                wanted=film[i]+(1-film[i])*part
            end
            assert(math.abs(tonumber(one,16)-255*wanted)<1.01,"A patch differs from the glass with the limit "..limit)
        end
    end
    assert(#asked==0,"Another look needed another picture")
    -- In a window of the film's own size the picture has the glass in it, so there it needs one.
    signs.place(panel,false,false,true,{saturation=1,limit=.5}); pass(.1); assert(#asked==0); pass(.15)
    assert(#asked==2,"The patches kept the old look"); answer({100,100,200,130}); pass(.3)
    signs.place(panel,false,false,false); say("pause",false); pass(.3); rest()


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
    -- The same text drawn again and again is asked for even less, above all while the panel moves.
    local again=0
    for i=1,96 do
        say("sub-start",i/24); signs.place(panel,false,false,false)
        if #asked>0 then again=again+1; answer({150,100,250,130}) end
        pass(1/24)
    end
    assert(again<=2,"The panel was held up "..again.." times in four seconds")
    -- A jump in the film keeps the sign covered until the new place is there.
    events.seek(); say("sub-text",""); say("sub-start",nil); pass(1)
    assert(#places()>0 and #asked==0,"The sign showed while seeking")
    events["playback-restart"](); pass(.5)
    assert(drawn=="","The patches stayed after a jump")
    say("sub-text","Sign"); answer({100,100,200,130}); pass(.3); rest()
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

    -- With the frosted glass its shadow is drawn here, above the sign. It stays when the sign goes, because changing
    -- to the one of the shader and back flickers. Without subtitles the shader has it.
    rest(); say("sub-visibility",false); pass(3); say("sub-visibility",true)
    answer({100,100,200,130}); pass(.3)
    assert(signs.place(panel,1,false,false),"The shadow stayed below the sign")
    assert(drawn:find("\\iclip(4,",1,true),"The shadow reaches into the panel")
    local shadow=drawn:match("^[^\n]+")
    say("sub-visibility",false); pass(.5)
    assert(signs.place(panel,1,false,false) and drawn==shadow,"The shadow changed when the sign went away")
    say("current-tracks/sub/codec",nil)
    assert(not signs.place(panel,1,false,false) and drawn=="","The shadow was drawn twice")
    signs.place(panel,false,false,false); say("current-tracks/sub/codec","hdmv_pgs_subtitle"); say("sub-visibility",true); pass(.6)

    -- The film was seen before, so a new sign is covered at once, wherever it may be, and a moment later only where
    -- it is.
    say("sub-visibility",false); rest(); pass(3); rest(); say("sub-visibility",true); rest()
    say("current-tracks/sub/codec","ass"); say("sub-text",""); pass(1); rest(); pass(6); rest()
    assert(drawn=="")
    say("sub-text/ass-full","Dialogue: 0,0:00:01.00,0:00:02.00,Signs,,0,0,0,,{\\pos(1,1)}Gate"); say("sub-text","Gate")
    local wide=#places()
    assert(wide>40 and #asked==2,"A new sign waited for a picture before it was covered")
    answer({100,100,200,130}); pass(.3); rest()
    assert(#places()>0 and #places()<wide/2,"Everything behind the panel stayed covered")
    say("sub-text",""); pass(.5); say("sub-visibility",false); pass(3); say("sub-visibility",true)

    -- The panel closes while the pictures are on their way.
    local late=asked
    signs.place()
    for _,one in ipairs(late) do one.fn(true,picture(nil,0,0,0)) end
    pass(5)
    asked={}
    assert(drawn=="" and not next(watched) and not next(events),"Something was left behind after the panel closed")

    -- With the subtitles read ahead, the film is photographed and covered before the sign starts.
    local function line(from,style,words) return "Dialogue: 0,"..from..",0:59:00.00,"..style..",,0,0,0,,"..words.."\r\n" end
    local file="[Events]\r\n"..line("0:01:10.00","Signs","{\\pos(1,1)}Gate")..line("0:01:05.00","Talk","Hello")
        ..line("0:01:10.04","Signs","{\\pos(2,2)}Gate")..line("0:02:00.00","Top","{\\an8}"..("x"):rep(900))
    local props={["current-tracks/sub"]={codec="ass",["ff-index"]=2},path="D:\\film.mkv",["working-directory"]="D:\\",["time-pos"]=60,speed=1}
    mp.get_property_native=function(name) return props[name] end
    mp.get_property=mp.get_property_native; mp.get_property_number=mp.get_property_native
    mp.abort_async_command=function() end
    local plain,ran=mp.command_native_async,nil
    mp.command_native_async=function(command,fn)
        if command.name=="subprocess" then ran=command; fn(true,{status=0,stdout=file}) else plain(command,fn) end
        return 1
    end
    signs=dofile(os.getenv("MPVRP_MODULES").."/signs.lua")({})
    signs.place(panel,false,false,false)
    say("osd-dimensions",{w=1280,h=800,ml=0,mr=0,mt=40,mb=40})
    say("current-tracks/sub/codec","ass"); say("sid",1); say("sub-visibility",true); say("pause",false)
    pass(.5)
    assert(ran and ran.args[1]=="ffmpeg" and ran.args[8]=="0:2","The subtitles were not read ahead")
    for _=1,5 do pass(1.8); rest() end -- 9.5 seconds, and the sign comes after 10
    assert(drawn=="" or not drawn,"Something was covered too early")
    pass(.3); rest()
    local all=#places()
    assert(all>100,"The sign was not expected")
    say("sub-text/ass-full","Dialogue: 0,0:01:10.00,0:59:00.00,Signs,,0,0,0,,{\\pos(1,1)}Gate"); say("sub-text","Gate")
    answer({100,100,200,130}); pass(.3)
    assert(#places()>0 and #places()<all/2,"The cover did not shrink to the sign")
    say("sub-text",""); pass(1)
    -- One that was announced and does not come gives the glass back, and no file from the internet is read twice.
    props["time-pos"]=119.5; events.seek(); events["playback-restart"](); rest(); pass(.3); rest()
    assert(#places()>40); pass(1); rest(); assert(drawn=="","The glass did not come back")
    -- Stretched subtitles are foreseen too: with these, the sign at 70 seconds starts at 106 of the film.
    props["sub-speed"],props["sub-delay"]=1.5,1; props["time-pos"]=104
    events.seek(); events["playback-restart"](); rest(); pass(1.5); rest()
    assert(drawn=="" or not drawn,"A stretched sign was covered too early")
    pass(.35); rest()
    assert(#places()>40,"A stretched sign was not expected")
    props["sub-speed"],props["sub-delay"]=nil,nil
    signs.place(); ran=nil; asked={}
    props.path="https://example.com/film.mkv"; signs.place(panel,false,false,false); say("sid",1)
    assert(not ran,"A stream was read twice")
    signs.place(); pass(5); asked={}
end

local ok,err=pcall(run)
-- Once more with the plain Lua that mpv has on some systems.
if ok and pcall(require,"ffi") then
    local loaded,preload=package.loaded.ffi,package.preload.ffi
    package.loaded.ffi,package.preload.ffi=nil,function() error("plain Lua") end
    mp=real
    ok,err=pcall(run)
    package.loaded.ffi,package.preload.ffi=loaded,preload
end
mp=real
if not ok then mp.msg.error(err) end
mp.add_timeout(.15,function() mp.commandv("quit",ok and "0" or "1") end)
