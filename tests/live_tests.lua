-- SPDX-License-Identifier: AGPL-3.0-or-later
-- Subtitles below the glass: mpv steps through the film for them, which nobody may notice. Plays short clips that mpv
-- makes itself, each with the glass on, and watches for pauses that nobody asked for.
local live=dofile(os.getenv("MPVRP_MODULES").."/live.lua")({})
local quit=mp.add_timeout(50,function() mp.msg.error("The clips took too long"); mp.commandv("quit","1") end)

local pauses,ended,loops,loaded=0,nil,0,false
mp.observe_property("pause","bool",function(_,on) if on then pauses=pauses+1 end end)
mp.register_event("end-file",function(event) ended=event.reason end)
mp.register_event("file-loaded",function() loaded=true end)
mp.register_event("seek",function() loops=loops+1 end)
local job
local function resume() local ok,err=coroutine.resume(job); if not ok then mp.msg.error(err); mp.commandv("quit","1") end end
local function wait(seconds) mp.add_timeout(seconds,resume); coroutine.yield() end
local function paused() return mp.get_property_bool("pause") end
-- Waits for something, and says what was wrong when it doesn't come.
local function expect(what,seconds,check)
    local last=mp.get_time()+seconds
    while not check() do
        if mp.get_time()>last then error(what,2) end
        wait(.05)
    end
end
local function clip(pictures,sound)
    return "av://lavfi:testsrc=s=64x36:r=24:d="..pictures.."[out0]"..(sound and ";anullsrc=r=8000,atrim=duration="..sound.."[out1]" or "")
end
-- A real file, as not every version of mpv can jump in clips that are made on the spot.
local files={}
local function file(seconds)
    local name=os.tmpname()
    -- On Windows that can be a name in the root of the drive.
    if package.config:sub(1,1)=="\\" then name=os.getenv("TEMP").."\\mpvrp-live-"..name:gsub("[^%w]","") end
    local video,sound=assert(io.open(name..".y4m","wb")),assert(io.open(name..".wav","wb"))
    video:write("YUV4MPEG2 W64 H36 F24:1 Ip A1:1 C420jpeg\n")
    for i=1,math.floor(seconds*24+.5) do video:write("FRAME\n",string.rep(string.char(40+i%160),64*36),string.rep("\128",64*36/2)) end
    video:close()
    local function number(n,bytes) local out=""; for _=1,bytes do out=out..string.char(n%256); n=math.floor(n/256) end return out end
    local size=math.floor(seconds*8000)
    sound:write("RIFF",number(36+size,4),"WAVEfmt ",number(16,4),number(1,2),number(1,2),number(8000,4),number(8000,4),number(1,2),number(8,2),"data",number(size,4),string.rep("\128",size))
    sound:close(); os.remove(name)
    files[#files+1]=name..".y4m"; files[#files+1]=name..".wav"
    return name
end
local function play(...)
    ended,loops,loaded=nil,0,false
    mp.set_property_bool("pause",false)
    for i,file in ipairs({...}) do mp.commandv("loadfile",file,i==1 and "replace" or "append") end
    expect("A clip did not start",5,function() return loaded and mp.get_property_number("time-pos",0)>.1 end)
    pauses=0
end
local function play_file(seconds)
    local name=file(seconds)
    mp.set_property_native("audio-files",{name..".wav"}); play(name..".y4m"); mp.set_property_native("audio-files",{})
    assert(mp.get_property("current-tracks/audio/id"),"The file has no sound")
end
local function over(what,seconds)
    expect(what,seconds,function() return ended=="eof" end)
    assert(not paused(),what.." (paused at the end)")
end

job=coroutine.create(function()
    wait(.1)
    assert(mp.get_property("blend-subtitles")=="no")
    live.show(true); wait(.1)
    assert(mp.get_property("blend-subtitles")==(live.possible() and "yes" or "no"),"Subtitles were not laid into the picture")
    mp.set_property("blend-subtitles","no"); wait(.1)
    assert(mp.get_property("blend-subtitles")==(live.possible() and "yes" or "no"),"A profile took them out again")

    play(clip(1)); over("A film without sound did not end",3)
    play(clip(1,1.8)); over("Sound that is longer than the film was not played to its end",4)
    play(clip(1.8,1)); over("A film that is longer than its sound did not end",4)
    play(clip(.8,1),clip(3)); ended=nil
    expect("The next file did not start",4,function() return mp.get_property_number("playlist-pos")==1 and mp.get_property_number("time-pos",0)>.3 end)
    assert(not paused(),"The next file started paused")

    -- A pause is one, and after it or a jump the film goes on.
    play_file(6); mp.set_property_bool("pause",true); wait(.6)
    local at=mp.get_property_number("time-pos"); wait(.3)
    assert(paused() and mp.get_property_number("time-pos")==at,"A pause did not last")
    mp.set_property_bool("pause",false); wait(.3); pauses=0
    mp.commandv("seek","3","absolute")
    expect("The film did not go on after a jump",5,function() return mp.get_property_number("time-pos",0)>3.2 end)
    assert(not paused() and pauses==0,"The film was paused after a jump")

    -- The key for the next picture, while it plays and while it is paused.
    mp.commandv("keypress","."); wait(.3)
    assert(paused(),"The key for the next picture did not pause")
    at=mp.get_property_number("time-pos"); mp.commandv("keypress","."); wait(.5)
    local moved=mp.get_property_number("time-pos")-at
    assert(paused() and moved>.01 and moved<.1,"One picture further was not one")

    -- Repeated, and kept open at the end, where mpv pauses itself.
    mp.set_property("loop-file","inf"); play_file(.6)
    expect("A repeated film stopped",5,function() return loops>=3 end)
    expect("A repeated film paused",.3,function() return not paused() end)
    mp.set_property("loop-file","no"); mp.set_property("keep-open","yes"); play_file(.8)
    expect("The end was not reached",3,function() return mp.get_property_bool("eof-reached") end); wait(.5)
    pauses=0; wait(.6)
    assert(pauses==0 and paused(),"The end of a film that stays open was not left alone")
    mp.set_property("keep-open","no")

    -- The glass is gone long before the end.
    play(clip(4,4)); live.show(false); wait(.2)
    assert(mp.get_property("blend-subtitles")=="no","Subtitles were not taken out of the picture")
    over("The film did not end after the glass was gone",6)
    quit:kill(); mp.commandv("quit","0")
end)
mp.add_timeout(0,resume)
mp.register_event("shutdown",function() for _,name in ipairs(files) do os.remove(name) end end)
