-- The link with mpv-aura-osd: its look, the switch for it, and where the panel is.
local real=mp
local modules=os.getenv("MPVRP_MODULES")
local function verify()
    local observers,timers,sent,redrawn,now={},{},{},0,0
    mp={
        msg=real.msg,
        get_time=function() return now end,
        get_property=function() return "" end,
        observe_property=function(name,_,fn) observers[name]=fn end,
        add_timeout=function(seconds,fn) local timer={fn=fn,kill=function() end}; timers[#timers+1]=timer; return timer end,
        add_periodic_timer=function(_,fn) local timer={fn=fn}; function timer:kill() self.dead=true end; timers[#timers+1]=timer; return timer end,
        command_native_async=function(command) sent[#sent+1]=command end,
    }
    local options={redraw=function() redrawn=redrawn+1 end,blur_works=function() return true end}
    local link=dofile(modules.."/link.lua")(options)
    options.link=link
    local function look(value) observers["user-data/mpv-aura-osd/look"]("",value) end
    local function here(value) observers["user-data/mpv-aura-osd/link"]("",value) end
    local function given(changes)
        local value={dark=true,background="102418",accent="7ce0a0",ink="08140C",opacity=72,blur=true,strength=18,
            shadow=.5,radius=12,font="Aura Inter",motion="smooth",speed=1.5}
        for key,change in pairs(changes or {}) do value[key]=change end
        return value
    end

    -- Alone there is nothing to follow, and a look without the link doesn't count.
    assert(not link.present() and not link.look({}) and link.layer()==0)
    look(given())
    assert(not link.present(),"A look was followed without mpv-aura-osd")
    here({version=1,name="aura"})
    assert(link.present() and redrawn>0)
    assert(link.layer()>=2000,"The panel stayed behind mpv-aura-osd")
    local now_look=link.look({})
    assert(now_look.accent=="7CE0A0" and now_look.motion=="calm" and now_look.speed==1.5)
    assert(not link.look({follow_aura=false}) and link.present(),"The switch did not stop it")

    -- What makes no sense is not used.
    look(given({background="red"})); assert(not link.present(),"A broken color was used")
    look("text"); assert(not link.present())
    look(given({opacity=900,strength=-4,radius=400,speed="x",motion="other",font="A{\\b1}"}))
    now_look=link.look({})
    assert(now_look.opacity==100 and not now_look.blur and now_look.radius==28 and now_look.speed==1 and now_look.motion=="springy")
    assert(not now_look.font:find("[{}\\]"),"A font name could carry tags")

    -- The colors of the panel, which fade to a new look, and the saved theme again once it is gone.
    local themes=dofile(modules.."/theme.lua")(options)
    here(nil)
    local own=themes.colors(nil,{accent="theme"},{})
    look(given()); here({version=1,name="aura"})
    for _=1,3 do now=now+1; themes.colors(nil,{accent="theme"},{}) end
    local colors=themes.colors(nil,{accent="theme"},{})
    assert(colors.accent=="A0E07C" and colors.ink=="0C1408","The colors of the look were not used: "..tostring(colors.accent))
    assert(colors.radius==12 and colors.shadow==.5 and colors.font=="Aura Inter")
    assert(colors.opacity==.72)
    look(given({opacity=34}))
    assert(math.abs(themes.colors(nil,{accent="theme"},{}).opacity-.63)<.001,"Clear glass was not kept readable")
    look(given({accent="FF9EC8"}))
    themes.colors(nil,{accent="theme"},{})
    now=now+.15
    local halfway=themes.colors(nil,{accent="theme"},{}).accent
    assert(halfway~="A0E07C" and halfway~="C89EFF","A new accent did not fade in")
    now=now+1
    assert(themes.colors(nil,{accent="theme"},{}).accent=="C89EFF")
    assert(themes.colors(nil,{accent="theme",follow_aura=false},{}).accent==own.accent,"Turned off, the saved theme did not come back")
    options.blur_works=function() return false end
    look(given({opacity=40}))
    assert(themes.colors(nil,{accent="theme"},{}).opacity>=.88,"Without blur the panel could not be read")

    -- Where the panel is, sent once per change.
    local boxes={{10.4,20.6,300.2,400}}
    options.boxes=function() return boxes end
    timers={}
    link.moved(); link.moved()
    assert(#timers==1,"Every move set its own timer")
    timers[1].fn()
    assert(#sent==1 and sent[1][2]=="rich_presence" and sent[1][3]=="boxes" and sent[1][4]=="[[10,20,301,400]]",sent[1] and sent[1][4])
    link.moved(); timers[2].fn()
    assert(#sent==1,"The same place was sent twice")
    boxes={}
    link.moved(); timers[3].fn()
    assert(sent[2][4]=="[]")
end
local ok,err=pcall(verify)
mp=real
if not ok then mp.msg.error(err) end
mp.add_timeout(.15,function() mp.commandv("quit",ok and "0" or "1") end)
