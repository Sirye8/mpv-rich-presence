-- SPDX-License-Identifier: AGPL-3.0-or-later
-- The panel's springs: they arrive, turn around without a jump, and take late frames.
local ok,err=pcall(function()
    local settings={style="springy",speed="normal"}
    local motion=dofile(os.getenv("MPVRP_MODULES").."/motion.lua")(function() return settings end)
    local function run(key,seconds)
        local peak,time=-math.huge,0
        while motion.active(key) and time<seconds do motion.step(1/60); time=time+1/60; peak=math.max(peak,motion.get(key)) end
        return time,peak
    end
    -- The first use of a value has nothing to move from.
    assert(not motion.to("a",0,"panel") and motion.get("a")==0 and not motion.any())
    assert(motion.to("a",1,"panel"))
    local time,peak=run("a",2)
    assert(motion.get("a")==1 and time<1 and peak>1.005 and peak<1.15,"The panel should overshoot a little and settle")
    motion.to("a",0,"leave")
    local lowest=1
    while motion.active("a") do motion.step(1/60); lowest=math.min(lowest,motion.get("a")) end
    assert(lowest>-.005,"Something that leaves must not bounce")
    -- Turning around keeps the position, so there is no jump.
    motion.to("a",1,"panel"); motion.step(.05)
    local before=motion.get("a")
    motion.to("a",0,"leave")
    assert(motion.get("a")==before); motion.step(1/240)
    assert(math.abs(motion.get("a")-before)<.12,"Turning around jumped")
    -- One long frame lands in the same place as many short ones.
    motion.set("b",0); motion.set("c",0)
    motion.to("b",1,"rise"); motion.to("c",1,"rise")
    motion.step(0)
    for _=1,10 do motion.step(.01) end
    local many=motion.get("b")
    motion.set("c",0); motion.to("c",1,"rise"); motion.step(.1)
    assert(math.abs(many-motion.get("c"))<1e-6,"The frame rate changed the motion")
    -- Calm never overshoots, fast is faster, off is instant.
    settings.style="calm"; motion.set("d",0); motion.to("d",1,"rise")
    local calm,calm_peak=run("d",3)
    assert(calm_peak<=1.0001)
    settings.speed="relaxed"; motion.set("d",0); motion.to("d",1,"rise")
    assert(run("d",3)>calm)
    assert(not motion.kick("d",5,"press"),"Calm has no extra hops")
    settings.style="off"
    assert(not motion.to("d",0,"rise") and motion.get("d")==0 and not motion.any())
    settings.style,settings.speed="springy","fast"
    assert(motion.kick("d",5,"press") and motion.target("d")==0)
    motion.step(.02); assert(motion.get("d")>0); motion.finish()
    assert(motion.get("d")==0 and not motion.any())
    -- With the springs of mpv-aura-osd a panel opens as its panels do.
    settings.speed=1; motion.set("e",0); motion.to("e",1,"grow"); motion.step(.1)
    local own=motion.get("e")
    settings.springs={panel={17,.72},retreat={24,1},near={8,1},sink={15,1},follow={26,.8},rise={30,.55},press={42,.6},bounce={24,.62},fade={30,1}}
    motion.set("e",0); motion.to("e",1,"grow"); motion.step(.1)
    -- A spring with a pull of 8 and no bounce is at 1-(1+.8)*exp(-.8) after a tenth of a second.
    assert(math.abs(motion.get("e")-(1-1.8*math.exp(-.8)))<1e-4 and own>motion.get("e"),"Their spring was not used")
    for _,kind in ipairs({"panel","pop","spread","trail","sink","tip","leave","grow","away","back","let","turn","glide","rise","press","slide","fade","scroll","bounce"}) do
        motion.set("f",0); assert(motion.to("f",1,kind),kind); motion.finish()
    end

    -- One look turns into another, with every part of it on the way at the same time.
    local function look() return dofile(os.getenv("MPVRP_MODULES").."/morph.lua")(motion.advance) end
    local dark={color="000000",rim="FFFFFF@0.2",size=10,glass={parts={0,0,0},share=.4},font="Arial",name="dark"}
    local light={color="C8C8C8",rim="FFFFFF@0.6",size=20,glass={parts={200,200,200},share=1},font="Inter",name="light"}
    local morph=look()
    assert(not morph.aim(dark,{22,.82}) and morph.value()==dark,"The first look moved")
    assert(not morph.aim({color="000000",rim="FFFFFF@0.2",size=10,glass={parts={0,0,0},share=.4}},{22,.82}),"An equal look moved")
    assert(morph.aim(light,{22,.82}))
    morph.step(.05,22,.82)
    local halfway=morph.value()
    local part=(halfway.size-10)/10
    assert(part>.1 and part<.9 and math.abs(halfway.glass.parts[1]/200-part)<1e-6 and math.abs(tonumber(halfway.color:sub(1,2),16)/200-part)<.01
        and math.abs(tonumber(halfway.rim:match("@(.*)"))-(.2+.4*part))<.001,"The parts of a look did not move together")
    -- Turning around on the way goes on from there, without a jump.
    morph.aim(dark,{22,.82})
    assert(math.abs(morph.value().size-halfway.size)<1e-9)
    morph.step(1/144,22,.82)
    assert(math.abs(morph.value().size-halfway.size)<1,"A change on the way jumped")
    morph.aim(light,{22,.82})
    local steps=0
    while morph.step(1/144,22,.82) and steps<400 do
        steps=steps+1
        local now=morph.value()
        assert(now.glass.share<=1 and now.color:match("^%x%x%x%x%x%x$") and now.size<20.5,"A color or a share left its range")
    end
    assert(steps<100 and not morph.moving() and morph.value()==light,"The look did not arrive")
    -- Some names can jump, what goes is forgotten, and without a spring all of it is there at once.
    morph.aim({size=30,other=5},{22,.82},{other=1},function(name) return name=="size" end)
    assert(morph.value().size==30 and morph.value().other==1 and morph.value().color==nil)
    morph.aim(dark,nil)
    assert(not morph.moving() and morph.value()==dark)
end)
if not ok then io.stderr:write("motion_tests: "..tostring(err).."\n") end
-- Some mpv versions never leave when a script quits while it is still loading.
mp.add_timeout(.15,function() mp.commandv("quit",ok and "0" or "1") end)
