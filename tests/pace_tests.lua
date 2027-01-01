-- The repeated frames that let the panel move at the speed of the display while a video plays.
local real=mp
local function verify()
    local commands,observers,events,timers,props={},{},{},{}
    local function reset(values)
        commands,observers,events,timers={},{},{},{}
        props={["current-vo"]="gpu-next",["current-tracks/video"]={id=1},["display-fps"]=144,["container-fps"]=24,speed=1,
            pause=false,["idle-active"]=false,["display-sync-active"]=false,["watch-later-options"]={"start","vf"},["frame-drop-count"]=0}
        for key,value in pairs(values or {}) do props[key]=value end
    end
    mp={
        get_property=function(name) return props[name] end,
        get_property_number=function(name,default) if props[name]==nil then return default,"property unavailable" end return props[name] end,
        -- mpv answers with nothing and an error text for a value it doesn't have.
        get_property_native=function(name) if props[name]==nil or props[name]=="missing" then return nil,"property unavailable" end return props[name] end,
        observe_property=function(name,_,fn) observers[name]=observers[name] or {}; table.insert(observers[name],fn) end,
        register_event=function(name,fn) events[name]=fn end,
        command_native_async=function(command,done) commands[#commands+1]=table.concat(command," "); done(props.fail==nil) end,
        add_timeout=function(seconds,fn)
            local timer={seconds=seconds,fn=fn}; function timer:kill() self.dead=true end
            timers[#timers+1]=timer; return timer
        end,
    }
    mp.add_periodic_timer=mp.add_timeout
    local function change(name,value) props[name]=value; for _,fn in ipairs(observers[name] or {}) do fn(name,value) end end
    local function run(seconds) for _,timer in ipairs(timers) do if timer.seconds==seconds and not timer.dead then timer.fn() end end end
    local function added() for i=#commands,1,-1 do local rate=commands[i]:match("fps=([%d%.]+)%]"); if rate then return tonumber(rate) end end end
    local function removed() for _,command in ipairs(commands) do if command:find("vf remove",1,true) then return true end end return false end
    local function start(values,options)
        reset(values)
        local pace=dofile(os.getenv("MPVRP_MODULES").."/pace.lua")(options or {})
        pace.show("panel",true)
        return pace
    end

    -- Any display, and the one the window is on now.
    for _,fps in ipairs({30,50,59.94,60,75,120,143.999,165,240,360,500}) do
        local pace=start({["display-fps"]=fps})
        assert(math.abs(added()-fps)<.01 and pace.rate()==fps,"The rate of a "..fps.." Hz display was not followed")
    end
    local pace=start()
    change("display-fps",60)
    assert(added()==60 and pace.rate()==60,"Another display did not change the rate")
    pace=start({["display-fps"]=false})
    assert(pace.rate()==60 and added()==60,"An unknown display had no rate")
    pace=start({["display-fps"]="missing"})
    assert(pace.rate()==60,"A rate that mpv doesn't know stopped the panel")
    -- Another speed shows more or fewer frames already.
    start({speed=1.5}); assert(added()==96)
    -- A fast film moves the panel by itself, and repeated frames would cost some of its own.
    for _,values in ipairs({{["container-fps"]=60},{["container-fps"]=50},{["container-fps"]=30,speed=1.5},{speed=2}}) do
        start(values); assert(not added(),"The frames of a fast film were repeated")
    end
    pace=start({["container-fps"]=60}); change("speed",.5); assert(added()==288,"A slowed down film was left alone")

    -- It ends a moment after the last thing closed, and leaves mpv as it was.
    pace=start()
    assert(commands[1]=="change-list watch-later-options remove vf","The filter could be saved with the playback position")
    pace.show("pill",true); pace.show("panel",false); run(.7)
    assert(not removed(),"The frames stopped while a prompt was open")
    pace.show("pill",false)
    assert(not removed())
    run(.7)
    assert(removed() and commands[#commands]=="change-list watch-later-options append vf","Something stayed behind")

    -- Nothing to gain, or nothing that may be touched.
    for _,values in ipairs({{pause=true},{["container-fps"]=144},{["current-vo"]="null"},{["display-sync-active"]=true},
        {["current-tracks/video"]={id=1,albumart=true}},{["current-tracks/video"]={id=1,image=true}},{["current-tracks/video"]=false}}) do
        start(values); assert(not added(),"Frames were repeated where they should not be")
    end
    start(nil,{menu_animations=false}); assert(not added())
    pace=start({pause=true}); change("pause",false); assert(added()==144,"Nothing happened when the video went on")
    pace=start({["current-vo"]="missing"}); assert(not added()); change("current-vo","gpu-next")
    assert(added()==144,"Opened before mpv knew its video output, it stayed slow")
    -- Not available: tried once.
    pace=start({fail=true}); local count=#commands; pace.update(); assert(#commands==count,"A filter that failed was tried again")

    -- Slow shaders, and a computer that drops half of the frames for a while.
    start({["vo-passes"]={fresh={{avg=8e6},{avg=2e6}}}}); assert(added()==72)
    pace=start(); run(1); assert(added()==144)
    for i=1,2 do change("frame-drop-count",i*80); run(1) end
    assert(added()==72,"A computer that cannot keep up was not given less to do")
    pace.show("panel",false); run(.7); pace.show("panel",true)
    assert(added()==72,"The next opening started too fast again")
    -- Heavy shaders of the user are set aside when asked for, and come back in the same order.
    local heavy={["vo-passes"]={fresh={{avg=10e6}}},["glsl-shaders"]={"a.glsl","b.glsl","x/panel-frost.glsl"}}
    local function sent(text) for _,command in ipairs(commands) do if command:find(text,1,true) then return true end end return false end
    pace=start(heavy); assert(added()==72 and not sent("glsl-shaders"),"Shaders were touched without being asked")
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
    -- For a fast film as well, where nothing is repeated but the panel needs some of the time.
    pace=start({["container-fps"]=60,["vo-passes"]=heavy["vo-passes"],["glsl-shaders"]={"a.glsl"}}); assert(not sent("glsl-shaders"))
    pace.light(true); assert(sent("remove a.glsl") and not added()); change("glsl-shaders",{}); pace.update()
    assert(not sent("glsl-shaders pre"),"The shaders came back too early")
    pace.show("panel",false); run(.7); assert(sent("glsl-shaders pre a.glsl"),"The shaders of a fast film did not come back")
    -- They also come back when the panel closes before mpv has told about the change.
    pace=start(heavy); pace.light(true); assert(sent("remove a.glsl")); pace.show("panel",false); run(.7)
    assert(sent("glsl-shaders pre b.glsl") and sent("glsl-shaders pre a.glsl"),"The shaders were lost")
    -- Nothing is repeated for a film that is as fast as the display, so they stay. Those of mpv-aura-osd always do.
    local fast={}; for name,value in pairs(heavy) do fast[name]=value end
    fast["container-fps"]=144
    pace=start(fast); pace.light(true); assert(not sent("glsl-shaders"),"The shaders were set aside for nothing")
    pace=start({["vo-passes"]=heavy["vo-passes"],["glsl-shaders"]={"D:/mpv/scripts/aura/shaders/aura-glass.glsl","b.glsl"}}); pace.light(true)
    assert(sent("remove b.glsl") and not sent("aura-glass")); pace.show("panel",false); run(.7)
    assert(sent("glsl-shaders pre b.glsl"),"The shaders did not come back beside those of mpv-aura-osd")
    -- Windows lets mpv go first for as long as something is open. A choice of the user stays.
    pace=start({priority="no"}); assert(sent("set priority abovenormal"))
    pace.show("panel",false); run(.7); assert(commands[#commands]~="set priority abovenormal" and sent("set priority normal"))
    start({priority="high"}); assert(not sent("set priority")); start(); assert(not sent("set priority"))
    -- The film falls behind the sound: less at once, and nothing when that was not enough.
    start(); props.avsync=.3; run(1); assert(math.abs(added()-48)<.01,"A late film was not helped at once")
    run(1); assert(removed(),"A film that stays late was not left alone")

    -- Known before the first opening, and the next file counts from its first frame.
    pace=start(); pace.show("panel",false); run(.7)
    props["container-fps"]=144; events["playback-restart"](); commands={}
    pace.show("panel",true); assert(not added(),"The rate of the file before was used")

    -- The glass is tried out once before the first opening, also where nothing is repeated. Without a picture it waits.
    for _,fps in ipairs({24,60}) do
        reset({["container-fps"]=fps}); pace=dofile(os.getenv("MPVRP_MODULES").."/pace.lua")({})
        local tries,works=0,false
        pace.rehearse=function() tries=tries+1; return works end
        if fps==60 then events["playback-restart"](); run(1); assert(tries==1); works=true end
        for _=1,2 do events["playback-restart"](); run(1) end
        assert(tries==(fps==60 and 2 or 1),"The glass was not tried out once")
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
