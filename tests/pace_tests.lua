-- What lets the panel move at the speed of the display while a video plays.
local real=mp
local function verify()
    local commands,observers,events,timers,props={},{},{},{}
    local now=0
    local function reset(values)
        commands,observers,events,timers={},{},{},{}
        props={["current-vo"]="gpu-next",["current-tracks/video"]={id=1},["display-fps"]=144,["container-fps"]=24,speed=1,
            pause=false,["idle-active"]=false,["display-sync-active"]=false,["video-timing-offset"]=.05,["watch-later-options"]={"start","vf"},["frame-drop-count"]=0}
        for key,value in pairs(values or {}) do props[key]=value end
    end
    mp={
        get_time=function() return now end,
        get_property=function(name) return props[name] end,
        get_property_number=function(name,default) if props[name]==nil then return default,"property unavailable" end return props[name] end,
        -- mpv answers with nothing and an error text for a value it doesn't have.
        get_property_native=function(name) if props[name]==nil or props[name]=="missing" then return nil,"property unavailable" end return props[name] end,
        observe_property=function(name,_,fn) observers[name]=observers[name] or {}; table.insert(observers[name],fn) end,
        register_event=function(name,fn) events[name]=fn end,
        command_native_async=function(command,done) commands[#commands+1]=command.name or table.concat(command," "); done(not (props.fail and commands[#commands]:find("vf add",1,true))) end,
        add_timeout=function(seconds,fn)
            local timer={seconds=seconds,fn=fn}; function timer:kill() self.dead=true end
            timers[#timers+1]=timer; return timer
        end,
    }
    mp.add_periodic_timer=mp.add_timeout
    local function change(name,value) props[name]=value; for _,fn in ipairs(observers[name] or {}) do fn(name,value) end end
    local function run(seconds) now=now+seconds; for _,timer in ipairs(timers) do if timer.seconds==seconds and not timer.dead then timer.fn() end end end
    local function added() for i=#commands,1,-1 do local rate=commands[i]:match("fps=([%d%.]+)%]"); if rate then return tonumber(rate) end end end
    local function removed() for _,command in ipairs(commands) do if command:find("vf remove",1,true) then return true end end return false end
    local function start(values,options)
        reset(values)
        local pace=dofile(os.getenv("MPVRP_MODULES").."/pace.lua")(options or {})
        pace.show("panel",true)
        return pace
    end

    local function sent(text) for i=#commands,1,-1 do if commands[i]:find(text,1,true) then return i end end return false end
    local function count(text) local n=0; for _,command in ipairs(commands) do if command:find(text,1,true) then n=n+1 end end return n end
    local function held() return (sent("video-timing-offset 0") or 0)>(sent("video-timing-offset 0.05") or 0) and sent("video-timing-offset 0") end

    -- The panel moves at the rate of any display, and of the one the window is on now.
    for _,fps in ipairs({30,50,59.94,60,75,120,143.999,165,240,360,500}) do
        local pace=start({["display-fps"]=fps})
        assert((fps==30)~=(held() and true or false) and pace.rate()==fps,"The rate of a "..fps.." Hz display was not followed")
    end
    local pace=start()
    change("display-fps",60); assert(pace.rate()==60,"Another display did not change the rate")
    pace=start({["display-fps"]=false}); assert(pace.rate()==60,"An unknown display had no rate")
    pace=start({["display-fps"]="missing"}); assert(pace.rate()==60,"A rate that mpv doesn't know stopped the panel")

    -- The pictures of a slow film are shown as often as the display can. With less time left for it each is shown a whole
    -- number of times, for at least 60 a second, or what fits.
    for _,case in ipairs({{{},144},{{["container-fps"]=24000/1001},144000/1001},{{["container-fps"]=30},144},{{["container-fps"]=12},144},
        {{speed=1.5},96},{{["container-fps"]=60},144},{{["container-fps"]=60,["vo-passes"]={fresh={{avg=10e6}}}}},{{["container-fps"]=50},144},{{["container-fps"]=50,["vo-passes"]={fresh={{avg=5e6}}}},100},{{["vo-passes"]={fresh={{avg=9e6,last=4e6}}}},144},{{speed=2},72},{{["vo-passes"]={fresh={{avg=5e6}}}},72},{{["display-fps"]=60},60},{{["container-fps"]=50,["display-fps"]=75},75},
        {{["container-fps"]=30,["display-fps"]=59.94},60},{{["vo-passes"]={fresh={{avg=8e6},{avg=2e6}}}},48},{{["vo-passes"]={fresh={{avg=30e6}}}}}}) do
        start(case[1]); local now=added()
        assert(held() and (case[2] and now and math.abs(now-case[2])<.01 or not case[2] and not now),"The pictures were shown "..tostring(now).." times a second, not "..tostring(case[2]))
    end
    pace=start({["container-fps"]=60}); change("speed",.5); assert(added()==288,"A slowed down film was left alone")

    -- Between them mpv is asked to draw, without a bar of its own, for as long as something is there.
    pace=start(); pace.nudge(); assert(sent("show-progress"),"Nothing moved until the repeated pictures were there")
    run(.2); local before=count("show-progress"); pace.nudge(); assert(count("show-progress")==before,"mpv was asked for what the film does already")
    pace=start({["osd-bar"]=true,["vo-passes"]={fresh={{avg=5e6}}}}); pace.nudge()
    assert(sent("osd-bar no") and sent("show-progress"),"mpv was not asked to draw")
    pace.show("panel",false); run(.7); assert(sent("osd-bar yes"),"The bar of mpv did not come back")
    local asked=count("show-progress"); pace.nudge(); assert(count("show-progress")==asked,"mpv was still asked to draw")
    -- mpv draws for scripts a hair late at times, unless it takes the display for a faster one.
    pace=start(); assert(sent("override-display-fps 1000")); change("display-fps",1000); assert(pace.rate()==144,"Our own rate was taken for that of the display")
    reset({["display-fps"]=1000,["container-fps"]=60}); pace=dofile(os.getenv("MPVRP_MODULES").."/pace.lua")({})
    change("display-fps",144); change("display-fps",1000); pace.show("panel",true)
    assert(pace.rate()==144 and held(),"The rate that mpv-aura-osd sets was taken for that of the display")
    -- Loses pictures until something is done about it, and says for how long that went on.
    local function overload(each)
        local rate,lost=added(),props["frame-drop-count"] or 0
        for i=1,20 do lost=lost+(each or 12); change("frame-drop-count",lost); run(.25); if added()~=rate then return i/4 end end
    end
    -- mpv-aura-osd repeats them already, and to swap its filter for ours would stop the picture.
    local function aura(rate) change("vf",rate and {{name="lavfi",label="aura-pace",params={graph="fps="..rate}}} or {}) end
    reset(); pace=dofile(os.getenv("MPVRP_MODULES").."/pace.lua")({}); aura(143.999); pace.show("panel",true); pace.nudge()
    assert(held() and not added() and not sent("show-progress"),"Its filter was swapped for ours")
    aura(); assert(not added(),"What was too much for it was tried here")
    reset(); pace=dofile(os.getenv("MPVRP_MODULES").."/pace.lua")({}); aura(143.999); pace.show("panel",true); change("pause",true); aura(); change("pause",false)
    assert(added()==144,"Nothing was there after a pause")
    reset(); pace=dofile(os.getenv("MPVRP_MODULES").."/pace.lua")({}); aura(48); pace.show("panel",true); assert(added()==144,"It was too slow for the panel")
    reset(); pace=dofile(os.getenv("MPVRP_MODULES").."/pace.lua")({}); aura(143.999); pace.show("panel",true)
    overload(); assert(not added(),"Two scripts gave the computer less to do at once")
    aura(71.9995); assert(not added(),"Its lower rate was raised again"); aura(47.9997); aura(48); assert(not added())
    aura(); assert(not added(),"What was too much for it was tried here")
    pace=start(); change("override-display-fps",0); assert(count("override-display-fps 1000")==2,"Another script took it away")
    pace.show("panel",false); run(.7); assert(commands[#commands]~="override-display-fps 1000" and sent("override-display-fps 0"))
    start({["override-display-fps"]=75}); assert(not sent("override-display-fps"),"A rate that the user set was changed")
    start({["display-fps"]=false}); assert(not sent("override-display-fps"))

    -- It ends a moment after the last thing closed, and leaves mpv as it was.
    pace=start()
    assert(sent("change-list watch-later-options remove vf")<sent("fps="),"The filter could be saved with the playback position")
    pace.show("pill",true); pace.show("panel",false); run(.7)
    assert(held() and not removed(),"The panel slowed down while a prompt was open")
    pace.show("pill",false); assert(held()); run(.7)
    assert(removed() and not held() and sent("watch-later-options append vf"),"Something stayed behind")
    -- What the user or a profile chose for mpv comes back, and mpv-aura-osd may have it at 0 in the meantime.
    pace=start({["video-timing-offset"]=.02}); change("video-timing-offset",0); change("video-timing-offset",.03)
    assert(sent("video-timing-offset 0")==#commands,"A profile slowed the panel down")
    pace.show("panel",false); run(.7); assert(sent("video-timing-offset 0.03"))
    pace=start({["video-timing-offset"]=0}); pace.show("panel",false); run(.7); assert(not sent("video-timing-offset 0.05"),"The choice of the user was lost")

    -- Nothing to gain, or nothing that may be touched.
    for _,values in ipairs({{pause=true},{["container-fps"]=120},{["container-fps"]=60,["display-fps"]=60},{["current-vo"]="null"},{["display-sync-active"]=true},
        {["current-tracks/video"]={id=1,albumart=true}},{["current-tracks/video"]={id=1,image=true}},{["current-tracks/video"]=false}}) do
        start(values); assert(not added() and not held(),"A film was touched that should not be")
    end
    start(nil,{menu_animations=false}); assert(not added() and not held() and not sent("override-display-fps"))
    pace=start({pause=true}); change("pause",false); assert(held() and added()==144,"Nothing happened when the video went on")
    pace=start({["current-vo"]="missing"}); assert(not held()); change("current-vo","gpu-next")
    assert(held(),"Opened before mpv knew its video output, it stayed slow")
    -- Not available: tried once.
    pace=start({fail=true}); local tries=count("fps="); pace.update(); assert(tries==1 and count("fps=")==1,"A filter that failed was tried again")

    -- Lost pictures or a film behind its sound: first fewer repeats, then none, then a slower panel, and at most 4 times.
    pace=start(); run(.25); change("frame-drop-count",4); run(.25); assert(added()==144,"A repeat that was lost counted as a picture of the film")
    for i=1,24 do change("frame-drop-count",4+i*4); run(.25) end; assert(added()==144,"A ninth of the repeats cost it the rate of the display")
    change("frame-drop-count",150); run(.25); for _=1,12 do run(.25) end; assert(added()==144,"It was slowed down by something opening")
    local took=overload(); assert(added()==72 and took>=1.5,"A computer that cannot keep up was not given less to do")
    overload(6); assert(added()==48)
    pace=start(); for i=1,8 do change("frame-drop-count",i*34); run(.25) end; assert(removed(),"It went on when most of them were lost")
    pace=start(); overload(); overload(6)
    run(.25); assert(added()==48 and not removed(),"It was given less to do without a reason")
    props.avsync=-.3; run(.25); assert(removed() and pace.rate()==144,"A late film was not helped")
    run(.25); assert(pace.rate()==72); for _=1,9 do run(.25) end; assert(pace.rate()==36)
    props.avsync=0; pace.show("panel",false); run(.7); commands={}; pace.show("panel",true)
    assert(not added() and pace.rate()==36,"The next opening started too fast again")
    -- After a jump the film may be an easier one.
    change("container-fps",24); events["playback-restart"](); assert(added()==144,"It stayed slow for good")
    -- While it stays open it gets another try, but not while something moves, and the next one takes longer.
    local clock,later=os.time,0
    os.time=function() return clock()+later end
    pace=start(); overload(); assert(added()==72)
    later=9; pace.nudge(); run(.25); run(.25); assert(added()==72,"The picture was stopped while the panel moved")
    later=11; run(.25); assert(added()==144,"It stayed slow for as long as the panel was open")
    overload(); assert(added()==72)
    later=22; run(.25); run(.25); assert(added()==72,"It was tried again too soon")
    later=30; run(.25); assert(added()==144)
    os.time=clock

    -- Heavy shaders of the user are set aside when asked for, and come back in the same order.
    local heavy={["vo-passes"]={fresh={{avg=10e6}}},["glsl-shaders"]={"a.glsl","b.glsl","x/panel-frost.glsl"}}
    pace=start(heavy); assert(added()==48 and not sent("glsl-shaders"),"Shaders were touched without being asked")
    pace.light(true)
    assert(added()==144 and sent("remove a.glsl") and sent("remove b.glsl") and not sent("remove x/panel"))
    change("glsl-shaders",{"x/panel-frost.glsl"}); pace.show("panel",false); run(.7)
    local order={}
    for _,command in ipairs(commands) do order[#order+1]=command:match("glsl%-shaders pre (.+)") end
    assert(order[1]=="b.glsl" and order[2]=="a.glsl" and #order==2,"The shaders did not come back")
    -- Light ones stay, and so do others that a profile chose in the meantime.
    pace=start({["glsl-shaders"]={"a.glsl"}}); pace.light(true); assert(not sent("glsl-shaders"))
    pace=start(heavy); pace.light(true); change("glsl-shaders",{"c.glsl"}); pace.show("panel",false); run(.7)
    assert(not sent("glsl-shaders pre"),"The shaders of a profile were replaced")
    -- For a fast film as well.
    pace=start({["container-fps"]=60,["vo-passes"]=heavy["vo-passes"],["glsl-shaders"]={"a.glsl"}}); assert(not sent("glsl-shaders"))
    pace.light(true); assert(sent("remove a.glsl") and added()==144); change("glsl-shaders",{}); pace.update()
    assert(not sent("glsl-shaders pre"),"The shaders came back too early")
    pace.show("panel",false); run(.7); assert(sent("glsl-shaders pre a.glsl"),"The shaders of a fast film did not come back")
    -- They also come back when the panel closes before mpv has told about the change.
    pace=start(heavy); pace.light(true); assert(sent("remove a.glsl")); pace.show("panel",false); run(.7)
    assert(sent("glsl-shaders pre b.glsl") and sent("glsl-shaders pre a.glsl"),"The shaders were lost")
    -- Those of mpv-aura-osd always stay.
    pace=start({["vo-passes"]=heavy["vo-passes"],["glsl-shaders"]={"D:/mpv/scripts/aura/shaders/aura-glass.glsl","b.glsl"}}); pace.light(true)
    assert(sent("remove b.glsl") and not sent("aura-glass")); pace.show("panel",false); run(.7)
    assert(sent("glsl-shaders pre b.glsl"),"The shaders did not come back beside those of mpv-aura-osd")
    -- Windows lets mpv go first for as long as something is open. A choice of the user stays.
    pace=start({priority="no"}); assert(sent("set priority abovenormal"))
    pace.show("panel",false); run(.7); assert(commands[#commands]~="set priority abovenormal" and sent("set priority normal"))
    start({priority="high"}); assert(not sent("set priority")); start(); assert(not sent("set priority"))

    -- Known before the first opening, and the next file counts from its first frame.
    pace=start(); pace.show("panel",false); run(.7)
    props["container-fps"]=144; events["playback-restart"](); commands={}
    pace.show("panel",true); assert(not added(),"The rate of the file before was used")

    -- The glass is tried out once before the first opening, for any film. Without a picture it waits.
    for _,fps in ipairs({24,60}) do
        reset({["container-fps"]=fps}); pace=dofile(os.getenv("MPVRP_MODULES").."/pace.lua")({})
        local tries,works=0,false
        pace.rehearse=function() tries=tries+1; return works end
        events["playback-restart"](); run(1); assert(tries==1); works=true
        for _=1,2 do events["playback-restart"](); run(1) end
        assert(tries==2,"The glass was not tried out once")
    end

    -- Values mpv reports itself, without asking again.
    pace=start()
    props["osd-dimensions"]={w=100,h=50}
    assert(pace.get("osd-dimensions").w==100)
    change("osd-dimensions",{w=200,h=100}); props["osd-dimensions"]=nil
    assert(pace.get("osd-dimensions").w==200)
    pace.set("osd-dimensions",{w=300,h=100}); assert(pace.get("osd-dimensions").w==300)
end
local ok,err=pcall(verify)
mp=real
if not ok then mp.msg.error(err) end
mp.add_timeout(.15,function() mp.commandv("quit",ok and "0" or "1") end)
