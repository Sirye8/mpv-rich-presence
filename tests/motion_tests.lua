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
end)
if not ok then io.stderr:write("motion_tests: "..tostring(err).."\n") end
-- Some mpv versions never leave when a script quits while it is still loading.
mp.add_timeout(.15,function() mp.commandv("quit",ok and "0" or "1") end)
