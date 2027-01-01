-- The link with mpv-aura-osd: its look, the switch for it, and where the panel is.
local real=mp
local modules=os.getenv("MPVRP_MODULES")
local function verify()
    local observers,timers,sent,redrawn,now={},{},{},0,0
    local told={}
    mp={
        msg=real.msg,
        get_time=function() return now end,
        get_property=function() return "" end,
        observe_property=function(name,_,fn) observers[name]=fn end,
        add_timeout=function(seconds,fn) local timer={fn=fn,kill=function() end}; timers[#timers+1]=timer; return timer end,
        add_periodic_timer=function(_,fn) local timer={fn=fn}; function timer:kill() self.dead=true end; timers[#timers+1]=timer; return timer end,
        command_native_async=function(command) sent[#sent+1]=command end,
        commandv=function(...) told[#told+1]=table.concat({...}," ") end,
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
    local colors=themes.colors(nil,{accent="theme"},{})
    assert(colors.accent=="A0E07C" and colors.ink=="0C1408","The colors of the look were not used: "..tostring(colors.accent))
    assert(colors.radius==12 and colors.shadow==.5 and colors.font=="Aura Inter")
    assert(colors.opacity==.72)
    look(given({opacity=34}))
    assert(math.abs(themes.colors(nil,{accent="theme"},{}).opacity-.63)<.001,"Clear glass was not kept readable")
    look(given({accent="FF9EC8"}))
    -- The new colors are known at once. The panel itself moves there.
    assert(themes.colors(nil,{accent="theme"},{}).accent=="C89EFF")
    assert(themes.colors(nil,{accent="theme",follow_aura=false},{}).accent==own.accent,"Turned off, the saved theme did not come back")
    options.blur_works=function() return false end
    look(given({opacity=40}))
    assert(themes.colors(nil,{accent="theme"},{}).opacity>=.88,"Without blur the panel could not be read")

    -- The whole look: every color, size and spring as it is given, without a theme of our own in between.
    options.blur_works=function() return true end
    local function all(changes)
        local value=given({radius=0,
            colors={top="1A1B22",bottom="0E0F14",solid="17181E",ink="F2F3F7",wash="FFFFFF",accent="8F7BFF",on_accent="0B0B10",
                good="6FD08C",warn="F2C14E",bad="FF6B6B"},
            alphas={dim=.68,faint=.42,track=.16,hover=.12,press=.18,menu=.28},
            glass={mode="live",body_top=.3,body_bottom=.4,rim_top=.16,rim_bottom=.048,saturation=1.4,fit=.2,shadow=1,blur=1,bend=0,fringe=.3},
            sizes={panel_radius=0,row_radius=10,row=36,heading=30,head=46,pad=6,text=14,small=12.5,note=12,title=15},
            springs={panel={17,.72},retreat={24,1},near={14,.7},sink={15,1},follow={26,.8},rise={30,.55},press={42,.6},bounce={24,.62},fade={30,1}},
            scale=1.2,pointer="full",entrance="slide",options={theme="dark",roundness=0}})
        for key,change in pairs(changes or {}) do value[key]=change end
        return value
    end
    look(all())
    local whole=link.look({}).whole
    assert(whole and whole.scale==1.2 and whole.sizes.panel_radius==0 and whole.pointer=="full" and whole.options.theme=="dark")
    assert(link.look({}).radius==0,"Square corners were not followed")
    local twin=themes.colors(nil,{},{})
    assert(twin.twin and twin.text=="F7F3F2" and twin.accent=="FF7B8F" and twin.muted=="F7F3F2@0.68" and twin.method=="aura")
    assert(twin.scale==1.2 and twin.glass.rim_top==.16 and twin.glass.shadow==1)
    -- Dark and light glass meet where nothing is limited, and not where everything turns black.
    assert(math.abs(twin.strength.limit-.8)<1e-9)
    assert(not themes.colors(nil,{follow_aura=false},{}).twin,"Turned off, the whole look was still used")
    -- With a part missing or broken, as from an older version, the few values that are there have to do.
    for name,value in pairs({colors={top="1A1B22"},alphas=0,sizes={row="x"},springs={panel={17,.72}},scale="big"}) do
        look(all({[name]=value}))
        assert(link.present() and not link.look({}).whole,"Half a look was used: "..name)
    end
    look(all()); look(all({glass={mode="live",body_top=9,body_bottom=-1,rim_top=.1,rim_bottom=.1,saturation=99,fit=0,shadow=9,blur=90,bend=5,fringe=5}}))
    local held=link.look({}).whole.glass
    assert(held.body_top==1 and held.body_bottom==0 and held.blur==4 and held.shadow==1.5 and held.bend==1)
    -- An option is sent to whoever gave the look, by a name that is only a name.
    link.set("roundness",.5)
    assert(told[1]=="script-message-to aura set-look roundness 0.5",told[1])
    here(nil); here({version=1,name="a b;quit"}); link.set("roundness",1)
    here(nil); link.set("roundness",1)
    assert(#told==1,"An option went to a name that is none")
    here({version=1,name="aura"})
    -- Where its menus are, for a tooltip that would cover their words.
    local function theirs(value) observers["user-data/mpv-aura-osd/boxes"]("",value) end
    assert(not link.over(0,0,100,100))
    theirs({{50,50,80,80},{"x"}})
    assert(link.over(0,0,60,60) and not link.over(0,0,50,50) and not link.over(90,0,120,200))
    theirs("text"); assert(not link.over(0,0,100,100))
    theirs({1,"x",{}}); assert(not link.over(0,0,100,100),"A broken box was used")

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
