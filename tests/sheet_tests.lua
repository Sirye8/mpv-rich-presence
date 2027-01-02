-- SPDX-License-Identifier: AGPL-3.0-or-later
-- Exercise the installed renderer without a Discord or provider connection.
local quit=mp.commandv
local original=mp
local bindings,timers,observed={},{},{}
local updates,removes,closed=0,0,0
local clock=0
local width,height=1280,720
local x,y=0,0
local bounds,mouse_enabled,mouse_bindings,paint,paint_height
local margins={}
local overlays={}
local input
package.loaded["mp.input"]={get=function(value) input=value end}
mp={
    add_forced_key_binding=function(key,id,fn) bindings[key]=fn end,
    remove_key_binding=function(id)
        local key=id:gsub("^rich_presence_sheet_",""):gsub("^rich_presence_ask_",""):gsub("^rich_presence_pick_","")
        bindings[key]=nil
    end,
    observe_property=function(name,kind,fn)
            -- The font is followed for good.
            if name=="options/osd-font" then return end observed[fn]=true end,
    unobserve_property=function(fn) observed[fn]=nil end,
    get_osd_size=function() return width,height end,
    get_time=function() return clock end,
    get_property=function() return "old terminal status" end,
    get_property_native=function(name,fallback) return name=="user-data/osc/margins" and margins or fallback end,
    set_property=function() end,
    set_key_bindings=function(list) mouse_bindings=list end,
    enable_key_bindings=function() mouse_enabled=true end,
    disable_key_bindings=function() mouse_enabled=false end,
    set_mouse_area=function(...) bounds={...} end,
    get_mouse_pos=function() return x,y end,
    -- The panel is several pictures on top of each other. The checks read all of them together.
    create_osd_overlay=function()
        local overlay={}
        overlays[#overlays+1]=overlay
        local function join()
            local parts={}
            for _,o in ipairs(overlays) do parts[#parts+1]=o.data end
            paint=table.concat(parts,"\n").."\n"
        end
        function overlay:update() updates=updates+1; paint_height=self.res_y; join() end
        function overlay:remove()
            removes=removes+1
            for i,o in ipairs(overlays) do if o==self then table.remove(overlays,i) break end end
            join()
        end
        return overlay
    end,
    add_periodic_timer=function(seconds,fn)
        local timer={killed=false,fn=fn,seconds=seconds}; timer.kill=function(self) self.killed=true end
        timers[#timers+1]=timer; return timer
    end,
}
-- A one-shot timer is over once it has run.
mp.add_timeout=function(seconds,fn)
    local timer
    timer=mp.add_periodic_timer(seconds,function() timer.killed=true; fn() end)
    return timer
end
local rows={{id="a",label="First",tip="Description for the first option.",run=function() end},{id="b",label="Second",run=function() end}}
local function verify()
    local modules=os.getenv("MPVRP_MODULES")
    local sheet=dofile(modules.."/sheet.lua")
    local ui=sheet({sections={},animate=false,rows=function() return rows end,refresh=function() end,
        closed=function() closed=closed+1 end})
    ui.show("Test")
    local before=updates
    ui.draw()
    assert(updates==before,"Unchanged frame was redrawn")
    assert(bounds[1]<24 and bounds[2]>=42 and bounds[2]<65 and bounds[4]<height*.65 and mouse_enabled)
    assert(mouse_bindings[3][1]=="mbtn_left","Pointer clicks must use the scoped mouse section")
    local first=ui.hits[1]
    x,y=(first.x+1)*height/paint_height,(first.y+1)*height/paint_height
    ui.mouse_moved(nil,{hover=true})
    local hover=timers[#timers]
    hover.killed=true
    hover.fn()
    assert(paint:find("Description for the first option.",1,true),"Hover help was not drawn")
    ui.mouse_moved(nil,{hover=false})
    assert(not paint:find("Description for the first option.",1,true),"Hover help survived pointer exit")
    bindings.DOWN()
    assert(ui.memory.Test.focus==2)
    table.insert(rows,1,{id="new",label="Added asynchronously"})
    ui.draw()
    assert(ui.memory.Test.focus==3,"Asynchronous data moved focus to another action")
    for i=4,40 do rows[i]={id=tostring(i),label="Row "..i} end
    ui.draw()
    mouse_bindings[2][2]()
    local scrolled=ui.memory.Test.offset
    assert(scrolled>60 and ui.memory.Test.focus==3,"Wheel moved focus instead of the viewport")
    ui.draw()
    assert(ui.memory.Test.offset==scrolled,"Refresh reset the scroll offset")
    bindings.UP()
    -- Only a read-only row sits above, so the page scrolls to the top and shows it too.
    assert(ui.memory.Test.offset==0 and ui.memory.Test.focus==2,"Keyboard did not reveal the focused row")
    for i=1,30 do table.insert(rows,1,{id="above"..i,label="Inserted "..i}) end
    ui.draw()
    assert(ui.memory.Test.focus==32 and ui.memory.Test.offset>600 and ui.memory.Test.offset<=32*50,
        "Rows added above pushed the focused row out of view")
    for _=1,30 do table.remove(rows,1) end
    ui.draw()
    assert(ui.memory.Test.focus==2 and ui.memory.Test.offset<60,"Rows removed above hid the focused row")
    local _,top,right,bottom=unpack(bounds)
    x,y=right-4*height/paint_height,top+90*height/paint_height
    mouse_bindings[3][3]()
    y=bottom-16*height/paint_height
    ui.mouse_moved(nil,{hover=true})
    mouse_bindings[3][4]()
    assert(ui.memory.Test.offset>20*38 and ui.memory.Test.focus==2,"Dragging the scrollbar did not move the viewport")
    local pasted
    ui.text("ID","",function(value) pasted=value end)
    assert(not bindings.DOWN and paint:find("Done",1,true),"Inline editor did not retain the panel")
    bindings.any_unicode({event="press",key_text="123456 日本語"})
    bindings.BS()
    bindings.any_unicode({event="press",key_text="語"})
    bindings.ENTER()
    assert(pasted=="123456 日本語" and bindings.DOWN,"Text entry did not restore controls")
    ui.text("ID","keep",function() error("Cancelled edit was committed") end)
    bindings.any_unicode({event="press",key_text="new"})
    bindings.ESC()
    assert(bindings.DOWN,"Cancel did not restore controls")
    do  -- Keys and clicks inside the text box, and what is cut goes through the clipboard of mpv.
        local kept,clipboard,set=nil,nil,mp.set_property
        mp.set_property=function(name,value) if name=="clipboard/text" then clipboard=value end end
        local function open(value) kept=nil; ui.text("Path",value,function(now) kept=now end) end
        local function type_in(value) bindings.any_unicode({event="press",key_text=value}) end
        local function expect(value,why) bindings.ENTER(); assert(kept==value,why..": "..tostring(kept)) end
        open("one two  three"); bindings.END(); bindings["Ctrl+BS"](); type_in("3"); expect("one two  3","Ctrl+Backspace")
        open("one two  three"); bindings.HOME(); bindings["Ctrl+DEL"](); type_in("1"); expect("1 two  three","Ctrl+Delete")
        open("one two"); bindings.END(); bindings["Ctrl+LEFT"](); type_in("x"); bindings["Ctrl+RIGHT"](); type_in("y")
        expect("one xtwoy","Ctrl+arrows")
        open("日本語"); bindings.END(); bindings.LEFT(); bindings.BS(); expect("日語","Erasing a whole character")
        open("keep this"); bindings["Ctrl+c"](); expect("keep this","Copying changed the text")
        assert(clipboard=="keep this","Ctrl+C did not copy")
        open("take this"); bindings["Ctrl+x"](); expect("","Ctrl+X left text")
        assert(clipboard=="take this","Ctrl+X did not copy")
        open("abc"); bindings.END(); bindings["Ctrl+a"](); type_in("z"); expect("z","Typing over a selection")
        local function box()
            for _,item in ipairs(ui.hits) do if item.editor then return item end end
        end
        local function click(at)
            local item=box()
            x,y=at(item)*height/paint_height,(item.y+item.b)/2*height/paint_height
            ui.mouse_moved(nil,{x=x,y=y,hover=true}); mouse_bindings[3][3](); mouse_bindings[3][4]()
        end
        open("abc"); click(function(item) return item.x+4 end); type_in("x"); expect("xabc","A click at the start")
        clock=clock+5
        open("abc"); click(function(item) return item.r-60 end); type_in("x"); expect("abcx","A click after the text")
        clock=clock+5
        open("abc"); click(function(item) return item.x+4 end); clock=clock+.1; click(function(item) return item.x+4 end)
        type_in("x"); expect("x","A double click")
        open("abc"); click(function(item) return item.r-20 end); expect("","The clear button")
        mp.set_property=set; ui.at_x,ui.at_y=nil,nil
    end
    width,height=480,720
    ui.draw()
    assert(ui.text_columns()>30 and bounds[3]<width,"Narrow sheet exceeded the window")
    for _,hit in ipairs(ui.hits) do assert(hit.x<hit.r and hit.y<hit.b,"Invalid resized hit target") end
    ui.close()
    assert(next(bindings)==nil and next(observed)==nil and closed==1 and not mouse_enabled)
    for _,timer in ipairs(timers) do assert(timer.killed,"Timer remained active after close") end
    before=updates
    ui.draw()
    assert(updates==before,"Closed menu redrew")
    local picked
    ui.show("Test")
    bindings.HOME()
    local function find_hit(key)
        for _,hit in ipairs(ui.hits) do if hit.key==key and ui.seen(hit) then return hit end end
    end
    local function at(hit)
        local factor=math.min(math.max(.76,math.min(height/740,2.4)),width/300,height/380)
        x,y=(hit.x+4)*factor,(hit.y+4)*factor
    end
    local function click()
        mouse_bindings[3][3]()
        mouse_bindings[3][4]()
    end
    local original_anchor, original_back=find_hit("row:a"),find_hit("back")
    ui.choose("a",{{label="First choice",value=1,selected=true},{label="Second choice",value=2}},
        function(value) picked=value end)
    assert(paint:find("First choice",1,true) and paint:find("Second choice",1,true))
    assert(paint:find("Added asynchronously",1,true))
    assert(find_hit("row:a").y==original_anchor.y and find_hit("back").y==original_back.y,
        "Opening a dropdown moved the settings or footer")
    bindings.DOWN()
    bindings.ESC()
    assert(picked==nil and not paint:find("Second choice",1,true))
    ui.choose("a",{{label="First choice",value=1},{label="Second choice",value=2,selected=true}},
        function(value) picked=value end)
    bindings.ENTER()
    assert(picked==2 and ui.open and not paint:find("First choice",1,true))
    local entries={}
    for i=1,15 do entries[i]={label="Option "..i,value=i,selected=i==1} end
    for _,row in ipairs(rows) do
        if row.id=="a" then row.run=function() ui.choose("a",entries,function(value) picked=value end) end end
    end
    ui.draw()
    at(find_hit("row:a")); click()
    assert(find_hit("choice:1") and not find_hit("choice:15"))
    at(find_hit("row:a")); click()
    assert(not find_hit("choice:1"))
    at(find_hit("row:a")); click()
    x,y=0,0
    ui.mouse_moved(nil,{hover=false})
    local away=timers[#timers]
    assert(away.seconds==.32 and not away.killed)
    at(find_hit("choice:1"))
    ui.mouse_moved(nil,{hover=true})
    assert(away.killed,"Entering the dropdown did not cancel hover-away dismissal")
    mouse_bindings[2][2]()
    assert(find_hit("choice:4") and not find_hit("choice:1"),"Dropdown wheel moved the page instead of the options")
    for _=1,5 do mouse_bindings[2][2]() end
    at(find_hit("choice:15")); click()
    assert(picked==15 and not find_hit("choice:15"))
    at(find_hit("row:a")); click()
    x,y=0,0
    ui.mouse_moved(nil,{hover=false})
    away=timers[#timers]
    away.killed=true
    away.fn()
    assert(not find_hit("choice:1") and ui.open,"Moving away should close only the dropdown")
    ui.close()

    -- A changed value is drawn as the old value, an arrow shape and the new value on its own.
    width,height=1280,720
    local changes=sheet({sections={},animate=false,rows=function()
        return {{id="one",label="Progress · Episode gap   4 → 7",change=true},{id="two",label="Undo   Show · episode 5 → 6, Planning → Watching",change=true},
            {id="three",label="Undo   "..string.rep("Long title ",40).."1 → 2",change=true},{id="four",label="Button   TMDB → IMDb"}}
    end,refresh=function() end,closed=function() end})
    changes.show("Changes")
    for _,text in ipairs({"}7\n","}Progress · Episode gap\n","}Show · episode 5 ","}Watching\n","}TMDB ","Long title"}) do
        assert(paint:find(text,1,true),"A changed value was not drawn: "..text)
    end
    assert(not paint:find("→",1,true) and paint:find("\\p3}m ",1,true),"An arrow was drawn as text")
    changes.close()

    -- Tab goes from one group to the next and around.
    local grouped=sheet({sections={},animate=false,rows=function()
        local function run() end
        return {{id="a",label="A",run=run},{id="b",label="B",run=run},{heading=true,label="More"},{id="c",label="C",run=run},{id="go",label="Go",run=run,primary=true}}
    end,refresh=function() end,closed=function() end})
    grouped.show("Groups")
    for _,focus in ipairs({4,5,1}) do
        bindings.TAB()
        assert(grouped.memory.Groups.focus==focus,"Tab did not move to the next group")
    end
    grouped.close()

    -- A few short choices sit side by side: a click or an arrow key picks one at once.
    local mode="b"
    local side=sheet({sections={},animate=false,rows=function()
        local options={}
        for i,name in ipairs({"a","b","c"}) do options[i]={label="Mode "..name,value=name,selected=name==mode} end
        return {{id="mode",label="Mode   "..mode,run=function() end,dropdown=true,options=options,pick=function(value) mode=value end}}
    end,refresh=function() end,closed=function() end})
    side.show("Side")
    bindings.RIGHT(); assert(mode=="c")
    bindings.RIGHT(); assert(mode=="c","The last choice went somewhere")
    bindings.LEFT(); assert(mode=="b")
    for _,hit in ipairs(side.hits) do
        if hit.key=="row:mode=1" then
            x,y=(hit.x+4)*height/paint_height,(hit.y+4)*height/paint_height
            mouse_bindings[3][3](); mouse_bindings[3][4]()
        end
    end
    assert(mode=="a","Clicking a choice did not pick it")
    side.close()

    local count=3
    local function adjust(delta) count=count+delta end
    local stepper=sheet({sections={},animate=false,rows=function()
        return {{id="draft",label="Draft   "..count,stepper=true,adjust=adjust}}
    end,refresh=function() end,closed=function() end})
    stepper.show("Draft test")
    for i=1,2 do
        local control=stepper.hits[i]
        x,y=(control.x+4)*height/paint_height,(control.y+4)*height/paint_height
        mouse_bindings[3][3]()
        mouse_bindings[3][4]()
        assert(count==(i==1 and 2 or 3),"Draft mouse control did not adjust progress")
    end
    bindings.RIGHT()
    assert(count==4 and paint:find("Draft",1,true) and paint:find("}4\n",1,true),"Draft did not adjust with Right")
    stepper.close()

    width,height=1280,720
    local builds=0
    local position="top-left"
    local help=dofile(modules.."/menu_help.lua")
    local options=help("Discord","Privacy & windows",true,{"full","generic","hidden"},"generic")
    local animated=sheet({sections={"Recognition & folders"},animate=true,position=function() return position end,
        rows=function()
            builds=builds+1
            return {{id="discord",label="Discord   generic",tip=options,run=function() end}}
        end,
        refresh=function() end,closed=function() end})
    animated.show("Test")
    local function animation()
        local active
        for _,timer in ipairs(timers) do
            if not timer.killed and timer.seconds<=1/60+1e-9 then
                assert(not active,"More than one animation ticker")
                active=timer
            end
        end
        return active
    end
    -- Lets every spring arrive.
    local function settle()
        for _=1,240 do
            local active=animation()
            if not active then return end
            clock=clock+1/60
            active.fn()
        end
        error("The animation never ended")
    end
    local opening=assert(animation())
    local initial=paint
    clock=clock+.09
    opening.fn()
    assert(builds==1 and paint~=initial,"An animation frame rebuilt the layout or failed to paint")
    settle()
    assert(paint:find("\\1a&H21&",1,true),"Panel fill is not translucent")
    local hit=animated.hits[1]
    x,y=(hit.x+4)*height/paint_height,(hit.y+4)*height/paint_height
    animated.mouse_moved(nil,{hover=true})
    local wait=timers[#timers]
    wait.killed=true
    wait.fn()
    assert(paint:find("Options",1,true) and paint:find("Generic",1,true) and not paint:find("•",1,true) and paint:find("Hidden",1,true),
        "Choice help did not show distinct options and the current selection")
    settle()
    for _,anchor in ipairs({"top-left","top-center","top-right","bottom-left","bottom-center","bottom-right"}) do
        position=anchor
        animated.draw()
        settle()
        local left,top,right,bottom=bounds[1],bounds[2],bounds[3],bounds[4]
        assert(left>=0 and right<=width and bottom<height*.88,"Panel leaves the playback area")
        if anchor:find("bottom",1,true) then assert(top>height*.4) else assert(top>=42 and top<65) end
        if anchor:find("center",1,true) then assert(math.abs(left+right-width)<3) end
        if anchor:find("right",1,true) then assert(right>width-24) end
    end
    margins={t=.1,b=.18}
    position="top-left"
    animated.draw()
    assert(bounds[2]>height*.1,"Panel overlapped the OSC title bar")
    position="bottom-right"
    animated.draw()
    assert(bounds[4]<height*.82,"Panel overlapped the bottom OSC")
    margins={}
    animated.push("Next")
    assert(animation())
    animated.close()
    assert(not mouse_enabled and next(bindings)==nil,"Closing kept input captured")
    clock=clock+.05
    animation().fn()
    animated.show("Test")
    settle()
    assert(animated.open,"Rapid reopen failed to settle")
    animated.close()
    settle()
    assert(next(observed)==nil and not paint:find("%S"),"Closing left an observer or a picture behind")

    -- A long page glides by pixels: nothing is laid out again on the way, and rows are cut at the edges.
    local long_rows,laid={},0
    for i=1,40 do long_rows[i]={id="l"..i,label="Long row "..i,run=function() end} end
    local long=sheet({sections={},animate=true,rows=function() laid=laid+1; return long_rows end,refresh=function() end,closed=function() end})
    long.show("Long"); settle()
    local function row_y(name)
        for _,item in ipairs(long.hits) do if item.key=="row:"..name then return item.y end end
    end
    local resting=row_y("l5")
    x,y=(bounds[1]+bounds[3])/2,(bounds[2]+bounds[4])/2
    long.mouse_moved(nil,{hover=true}); settle()
    local before_scroll=laid
    mouse_bindings[2][2]()
    local last,places=row_y("l5"),0
    for _=1,120 do
        local active=animation(); if not active then break end
        clock=clock+1/60; active.fn()
        local now=row_y("l5")
        assert(now<=last+.01,"The page went back while it was scrolling down")
        if now<last-.01 then places=places+1 end
        last=now
    end
    assert(places>8 and laid==before_scroll,"Scrolling jumped or laid the page out again")
    assert(math.abs(resting-last-long.memory.Long.offset)<1,"The page did not stop where it was sent")
    assert(paint:find("\\clip(",1,true),"Rows were not cut at the edge of the page")
    for _=1,200 do mouse_bindings[2][2]() end
    settle()
    local bottom_row; for _,item in ipairs(long.hits) do if item.key=="row:l40" then bottom_row=item end end
    assert(bottom_row and long.seen(bottom_row) and paint:find("Long row 40",1,true) and not paint:find("Long row 1\n",1,true),"The end of the page was not reached")
    mouse_bindings[2][2](); settle()
    assert(math.abs(bottom_row.y-row_y("l40"))<.01,"The page did not come back from its end")
    -- The bar stays under the pointer.
    local px=height/paint_height
    x,y=bounds[3]-4*px,bounds[2]+80*px
    for _=1,40 do mouse_bindings[1][2]() end; settle()
    mouse_bindings[3][3]()
    local offsets={}
    for i=1,5 do
        y=y+20*px; long.mouse_moved(nil,{hover=true})
        offsets[i]=long.memory.Long.offset
        assert(i==1 or offsets[i]>offsets[i-1],"The page did not follow the scroll bar")
    end
    assert(math.abs((offsets[5]-offsets[4])-(offsets[3]-offsets[2]))<1,"The page did not move evenly with the scroll bar")
    mouse_bindings[3][4](); settle()
    long.close(); settle()

    local full_value = "[SubsPlease] Youjo Senki S2 - 07 (1080p).mkv"
    local long_url = "https://example.com/"..string.rep("longsegment",300).."/end-of-link"
    do  -- The text box comes to rest, and stops breathing once it is closed.
        local boxed=sheet({sections={},animate=true,rows=function() return {{id="name",label="Name   was",run=function() end}} end,
            refresh=function() end,closed=function() end})
        boxed.show("Box"); settle()
        local from,kept=#timers+1,nil
        boxed.text("Name","was",function(value) kept=value end); settle()
        bindings.any_unicode({event="press",key_text="New"}); settle()
        bindings.any_unicode({event="press",key_text="er"}); bindings.BS(); settle()
        assert(paint:find("New",1,true) and paint:find("\\p4}m 0 4 b",1,true),"The typed text or its caret is missing")
        assert(not paint:find("was",1,true),"Deleted text stayed on screen")
        bindings.ENTER(); settle()
        assert(kept=="Newe" and not paint:find("\\p4}m 0 4 b",1,true),"The text box stayed after it was closed")
        boxed.text("Name","was",function() end)
        boxed.close(); settle()
        for i=from,#timers do assert(timers[i].killed,"The text box left a timer running") end
    end
    local text_panel=sheet({sections={},animate=true,rows=function() return {
        {id="details",label="Details   "..full_value,tip="Read-only value."},
        {id="link",label="Link   "..long_url,tip="Open in your default browser. TooltipEndMarker.",run=function() end,link=true},
    } end,refresh=function() end,closed=function() end})
    text_panel.show("Text")
    settle()
    assert(paint:find(full_value,1,true),"Text was shortened despite having room")
    hit=text_panel.hits[2]
    x,y=(hit.x+4)*height/paint_height,(hit.y+4)*height/paint_height
    text_panel.mouse_moved(nil,{hover=true})
    wait=timers[#timers]
    wait.killed=true
    wait.fn()
    clock=clock+.4
    animation().fn()
    assert(paint:find("\\clip(",1,true) and paint:find(long_url,1,true),"Long row did not scroll with its full text")
    assert(paint:find("Scroll to read the full tooltip",1,true),"Long tooltip did not offer scrolling")
    assert(not paint:find("TooltipEndMarker.",1,true))
    for _=1,25 do mouse_bindings[2][2]() end
    for _=1,60 do local active=animation(); if not active then break end; clock=clock+1/60; active.fn() end
    assert(paint:find("TooltipEndMarker.",1,true),"The end of the tooltip could not be reached")
    text_panel.close()
    settle()

    -- Character widths: marks and joiners add nothing, CJK and emoji take a full em.
    local m=ui.measure
    assert(m("e\204\129",15)==m("e",15),"A combining accent added width")
    assert(m("日本語",15)>=m("abc",15)*2,"CJK text was measured too narrow")
    assert(m("\240\159\145\141\240\159\143\189",15)==m("\240\159\145\141",15),"A skin tone modifier added width")
    -- Rounding may differ by a pixel when the measured font is not Segoe UI.
    assert(math.abs(m("\240\159\145\169\226\128\141\240\159\146\187",15)-2*m("\240\159\145\169",15))<=1,"A zero-width joiner added width")
    assert(m("مرحبا بالعالم",15)>0 and m("שלום",15)>0,"Right-to-left text had no width")
    -- With animations off, cut-off text gets a tooltip with the full value.
    local long_value="Full value "..string.rep("long text ",20)
    local still_rows={{id="still",label="Title   "..long_value,run=function() end}}
    local still=sheet({sections={},animate=false,rows=function() return still_rows end,refresh=function() end,closed=function() end})
    still.show("Still")
    local cut_hit
    for _,hit in ipairs(still.hits) do if hit.key=="row:still" then cut_hit=hit end end
    x,y=(cut_hit.x+4)*height/paint_height,(cut_hit.y+4)*height/paint_height
    still.mouse_moved(nil,{hover=true})
    local tip_timer=timers[#timers]
    tip_timer.killed=true
    tip_timer.fn()
    assert(paint:find("long text long text",1,true),"Cut-off text had no full-text tooltip without animation")
    still.close()
    -- A doubled interface scale stays inside the window.
    local large=sheet({sections={"Alpha"},animate=false,scale=2,rows=function() return still_rows end,refresh=function() end,closed=function() end})
    large.show("Alpha")
    assert(bounds[3]<=width and bounds[4]<=height,"A doubled scale left the window")
    large.close()
    -- Without room beside the panel, the drawn card goes below the rows, and the page gets shorter for it.
    do
        local many={}
        for i=1,30 do many[i]={id="n"..i,label="Narrow row "..i,run=function() end} end
        local card,at={header="Watching",name="Fixture",large_image="https://example.com/cover.png"},nil
        local narrow=sheet({sections={},animate=false,rows=function() return many end,refresh=function() end,closed=function() end,
            card_preview=function() return card end,card_images={show=function(_,x,y) at={x,y} end}})
        local before=width
        width=math.floor(height*.75); narrow.show("Card")
        local lowest=0
        for _,hit in ipairs(narrow.hits) do if hit.key:match("^row:") then lowest=math.max(lowest,math.min(hit.b,bounds[4])) end end
        assert(at and at[1]>bounds[1] and at[1]<bounds[3] and at[2]<bounds[4] and at[2]>bounds[2]+100,"The card did not move into the panel")
        narrow.close(); width=before
    end
    -- Card images stay visible unless something overlaps them, and a tooltip finds a place next to the card.
    local card_rows,shown={}
    for i=1,16 do card_rows[i]={id="c"..i,label="Card row "..i,tip="Help for card row "..i..".",run=function() end} end
    local card_ui=sheet({sections={},animate=false,rows=function() return card_rows end,refresh=function() end,closed=function() end,
        card_preview=function() return {header="Watching",name="Fixture",details="Details",
            large_image="https://example.com/cover.png",small_image="https://example.com/badge.png"} end,
        card_images={show=function(large_url,_,_,_,small_url) shown={large=large_url,small=small_url} end}})
    card_ui.show("Card")
    local function hover_tip(id)
        local target
        for _,hit in ipairs(card_ui.hits) do if hit.key=="row:"..id then target=hit end end
        x,y=(target.x+4)*height/paint_height,(target.y+4)*height/paint_height
        card_ui.mouse_moved(nil,{hover=true})
        local wait_tip=timers[#timers]
        wait_tip.killed=true
        wait_tip.fn()
        assert(paint:find("Help for card row "..id:sub(2)..".",1,true),"Tooltip for "..id.." was not drawn")
    end
    assert(shown.large and shown.small,"Card images were not shown")
    local lowest
    for _,hit in ipairs(card_ui.hits) do
        if hit.key:match("^row:c") and card_ui.seen(hit) and (not lowest or hit.y>lowest.y) then lowest=hit end
    end
    hover_tip(lowest.key:sub(5))
    assert(shown.large and shown.small,"A tooltip clear of the card hid its images")
    hover_tip("c1")
    assert(shown.large and shown.small,"A tooltip lay over the card next to it")
    card_ui.mouse_moved(nil,{hover=false})
    assert(shown.large and shown.small,"Images did not return after the tooltip closed")
    card_ui.close()
    local sections_ui=sheet({sections={"Alpha","Beta"},animate=false,rows=function() return rows end,refresh=function() end,closed=function() end})
    sections_ui.show("Beta")
    sections_ui.push("Beta details")
    sections_ui.close()
    sections_ui.show()
    assert(sections_ui.page=="Menu","Reopening did not start on the first page")
    sections_ui.close()
    -- Opened from the menu of another script, going back from the first page returns there. Closing doesn't.
    local returned=0
    local function caller() returned=returned+1 end
    sections_ui.show("Beta",nil,caller)
    sections_ui.push("Beta details")
    sections_ui.back()
    assert(sections_ui.open and sections_ui.page=="Beta" and returned==0,"Going back skipped a page")
    sections_ui.back()
    assert(not sections_ui.open and returned==1,"Going back did not return to the other menu")
    sections_ui.show("Beta",nil,caller)
    sections_ui.close()
    assert(returned==1,"Closing returned to the other menu")
    sections_ui.show("Beta")
    sections_ui.back()
    assert(sections_ui.open and sections_ui.page=="Menu" and returned==1,"The other menu was remembered")
    sections_ui.close()
    local resumed=sheet({sections={"Alpha","Beta"},animate=false,resume=function() return true end,rows=function() return rows end,refresh=function() end,closed=function() end})
    resumed.show("Beta")
    resumed.push("Beta details")
    resumed.close()
    resumed.show()
    assert(resumed.page=="Beta","Reopening did not return to the last section")
    resumed.close()
    -- Search results can share a title. Each refresh builds new rows; focus must stay on the one picked.
    local chosen
    local function same_titles()
        local list={}
        for i=1,3 do list[i]={id="Yesterday · Help!",label="Yesterday · Help!",run=function() chosen=i end} end
        return list
    end
    local same_ui=sheet({sections={},animate=false,rows=same_titles,refresh=function() end,closed=function() end})
    same_ui.show("Results")
    bindings.DOWN()
    bindings.DOWN()
    same_ui.draw()
    bindings.ENTER()
    assert(chosen==3,"Rows with the same title moved focus to another result")
    same_ui.close()
    -- Footer text from the model is escaped, so braces in it cannot start ASS tags.
    local braced=sheet({sections={},animate=false,compact=true,rows=same_titles,refresh=function() end,
        closed=function() end,footer=function() return "Later {\\b1}" end,position=function() return "top-right" end})
    braced.show("Results")
    assert(paint:find("Later \\{",1,true) and not paint:find("Later {",1,true),"Footer text was not escaped")
    braced.close()
    local shared_look,shared_sent=nil,{}
    local model,job,opened,applied,choices,select_choice,typed,last_request
    local menu=dofile(modules.."/menu.lua")(function(value)
        model=value
        local panel={open=true,page="AniList",memory={},draw=function() end,text_columns=function() return 38 end,
            tile_columns=function() return 2 end}
        panel.push=function(page) panel.page=page end
        panel.back=function() panel.page="AniList" end
        panel.choose=function(_,entries,select) choices,select_choice=entries,select end
        panel.text=function(_,value,fn) fn(typed or value) end
        return panel
    end,function(req)
        job=req.job or job
        if req.action~="snapshot" then last_request=req end
        if req.action=="apply" then applied=req end
    end,{tmdb_key="",acoustid_key="",link={present=function() return shared_look~=nil end,set=function(name,value) shared_sent[#shared_sent+1]=name.."="..tostring(value) end,
            look=function(saved) return not (saved and saved.follow_aura==false) and shared_look or nil end},
        open_url=function(url) opened=url end},help)
    local initial={session=8,allowed=true,match=42,title="Fixture anime",episode="2",watch_episode=true,
        tracking={mode="manual"},
        account={id=5,name="Viewer",generation="test",avatar={medium="https://s4.anilist.co/avatar.png"}},episode_watch={elapsed=100.4,first_watched=1000,last_watched=103000},
        card={details="Fixture details",state="Fixture state",start=1,["end"]=2,
            buttons={{label="View on AniList",url="https://anilist.co/anime/42"}}},
        service={message="Progress refreshed.",elapsed=999}}
    menu.update(initial)
    assert(job and job.op=="read" and job.quiet,"Automatic list read sent a normal notification")
    -- The drawn Discord card follows the outgoing card on Now playing and the card editing pages only.
    assert(not model.card_preview("Now playing"),"A card without a name was drawn")
    initial.card.name="Fixture anime"
    initial.card.type="Watching"
    initial.card.large_image="https://s4.anilist.co/cover.png"
    initial.card.small_image="mpv"
    menu.update(initial)
    local drawn=model.card_preview("Now playing")
    assert(drawn.header=="Watching" and drawn.name=="Fixture anime" and drawn.details=="Fixture details" and drawn["end"]==2)
    assert(drawn.large_image=="https://s4.anilist.co/cover.png" and not drawn.small_image,"A non-https badge was fetched")
    assert(model.card_preview("Appearance") and model.card_preview("Button 2") and not model.card_preview("AniList"))
    assert(model.card_scale()==1); initial.panel_options={card_size="large"}; menu.update(initial)
    assert(model.card_scale()==1.25,"The size of the preview was not used")
    initial.panel_options=nil; menu.update(initial)
    initial.card.name=nil
    local function find(page,id)
        for _,row in ipairs(model.rows(page)) do if row.id==id then return row end end
    end
    initial.episode_watch.counting="other"
    menu.update(initial)
    assert(find("AniList","Counting watch time").label=="Counting watch time   Another mpv window")
    assert(find("AniList","Publishing to Discord").label:find("Another window",1,true))
    local account=find("Accounts","Account")
    assert(account.link and account.avatar=="https://s4.anilist.co/avatar.png")
    account.run()
    assert(opened=="https://anilist.co/user/Viewer")
    find("Saved data","Reset all watch data").run()
    find("Confirm","Confirm").run()
    assert(job.op=="reset-watch" and job.notice_page=="Saved data")
    assert(model.theme().opacity==.68 and model.theme().blur and model.theme().method=="frosted")
    -- A look saved by an earlier version keeps the glass it was built on.
    initial.panel_theme={strength=9}
    menu.update(initial)
    assert(model.theme().opacity==.87 and model.theme().strength==9 and not model.theme().method,"An older saved look changed")
    initial.panel_theme={preset="glass"}
    menu.update(initial)
    assert(model.theme().opacity==.87,"A saved Dark glass theme changed")
    initial.panel_theme=nil
    menu.update(initial)
    -- The panel edge follows the theme instead of one fixed color.
    local glass_rim=model.theme().rim
    initial.panel_theme={preset="custom",background="F4F1EA",accent="2A5DB0"}
    menu.update(initial)
    assert(model.theme().rim~=glass_rim,"The rim color ignored the theme")
    initial.panel_theme=nil
    menu.update(initial)
    find("Panel look","Density").pick("compact")
    assert(applied.category=="panel-options" and applied.values.density=="compact")
    find("Panel look","Background blur").run()
    assert(applied.values.preset=="custom" and applied.values.blur==false)
    find("Panel look","Panel theme preset").run()
    assert(choices[1].selected and choices[1].label=="Frosted glass" and choices[2].label=="Light glass" and choices[4].label=="Midnight")
    select_choice("midnight")
    assert(applied.values.preset=="midnight" and not applied.values.background)
    find("Panel look","Blur method").run()
    select_choice("gaussian")
    assert(applied.values.preset=="custom" and applied.values.method=="gaussian")
    -- Where the accent comes from, and the settings that go with it.
    find("Panel look","Accent from").run()
    assert(choices[1].selected and choices[3].label=="Theme","The cover was not the default, or Windows was offered without its color")
    select_choice("custom")
    assert(applied.values.accent=="custom" and applied.values.accent_color)
    assert(not find("Panel look","Follow Windows light and dark") and not find("Panel look","Accent color"))
    initial.system={light=true,accent="0078D4"}
    initial.panel_options={accent="windows"}
    menu.update(initial)
    find("Panel look","Follow Windows light and dark").run()
    assert(applied.values.scheme=="windows")
    initial.panel_options={scheme="windows"}
    menu.update(initial)
    assert(model.theme().text=="100D09" and model.theme().error,"Windows is light but the panel stayed dark")
    initial.system,initial.panel_options=nil,nil
    menu.update(initial)
    find("Panel look","Speed").run()
    select_choice("relaxed")
    assert(applied.values.speed=="relaxed")
    find("Panel look","Rise under the pointer").run()
    assert(applied.values.lift==false)
    find("Panel look","Magnetic").run()
    assert(applied.values.magnetic==false)
    find("Panel look","Card preview size").run(); select_choice("small")
    assert(applied.values.card_size=="small")
    assert(not find("Panel look","Follow mpv-aura-osd's look"),"mpv-aura-osd was offered without running")
    -- Following mpv-aura-osd, its options take the place of the ones here and are sent to it.
    shared_look={accent="8F7BFF",motion="springy",speed=1,whole={options={theme="dark",accent="theme",glass="live",glass_strength=.3,glass_blur=1,
        glass_bend=0,glass_fringe=.3,glass_highlight=1,glass_color=1,roundness=1,shadow=1,font="Aura Inter",scale=1,scale_fullscreen=1.2,
        motion="springy",speed="normal",pointer="full",entrance="slide"}}}
    local real_theme=model.theme; model.theme=function() return nil end
    local function last() return table.remove(shared_sent) end
    assert(find("Panel look","Follow mpv-aura-osd's look") and not find("Panel look","Panel theme preset") and not find("Panel look","Rise under the pointer"))
    find("Panel look","Theme").run(); select_choice("nord")
    assert(last()=="theme=nord" and not last(),"Nord brings its own accent, which was chosen already")
    shared_look.whole.options.theme="nord"
    find("Panel look","Theme").run(); select_choice("light")
    assert(last()=="theme=light" and last()=="accent=violet","Light has no accent of its own")
    local tint=find("Panel look","Tint").slider
    assert(tint.min==.1 and tint.max==.95 and tint.text=="30%")
    tint.set(.5); assert(last()=="glass_strength=0.5")
    tint.set(7); assert(last()=="glass_strength=0.95")
    tint.set(.3); assert(not last(),"The same value was sent again")
    typed="120"; find("Panel look","Blur").run(); assert(last()=="glass_blur=1.2")
    typed="900"; find("Panel look","Blur").run(); assert(not last(),"A value out of range was sent")
    typed="  Inter{\\b1} "; find("Panel look","Font").run(); assert(last()=="font=Interb1")
    typed=nil
    shared_look.whole.options.accent="ff00aa"
    assert(find("Panel look","Accent color"),"A color of your own could not be changed")
    shared_look.whole.options.glass="solid"
    assert(not find("Panel look","Blur") and not find("Panel look","Tint"),"Solid glass has nothing to blur")
    for _,name in ipairs({"Theme","Accent","Glass","Motion","Speed","Pointer effects","Controls come in","Highlight","Shadow","Roundness",
        "Size in a window","Size in fullscreen","Font"}) do assert(find("Panel look",name),name) end
    -- An older version without its options: only its motion and theme count, and the switch stays.
    shared_look.whole=nil
    assert(find("Panel look","Follow mpv-aura-osd's look") and not find("Panel look","Theme") and not find("Panel look","Panel theme preset"))
    initial.panel_options={follow_aura=false}; menu.update(initial)
    assert(find("Panel look","Panel theme preset"),"Not following, the own options did not come back")
    initial.panel_options=nil; shared_look=nil; menu.update(initial); model.theme=real_theme; model.changed()
    -- Updates: what is out, the two switches, and mpv-aura-osd only while it is missing.
    assert(find("Updates","Updates aren't available here") and not find("Updates","Get mpv-aura-osd"))
    local asked,missing,answers,pages={},true,{},{}
    local updates={info={version="3.2",latest="3.3",size=36*1048576,ready="",checked=1000},
        install=function() asked[#asked+1]="install" end,companion_missing=function() return missing end}
    updates.run=function(command,done) asked[#asked+1]=command; if done then done(answers[command]) end end
    local with_updates
    dofile(modules.."/menu.lua")(function(value)
        with_updates=value
        local panel={open=true,page="Updates",memory={},draw=function() end,text_columns=function() return 38 end,
            tile_columns=function() return 2 end,toast=function(text) pages.said=text end}
        panel.push=function(page) pages[#pages+1]=page; panel.page=page end
        panel.back=function() panel.page="Updates" end
        return panel
    end,function(req) if req.action=="apply" then applied=req end end,
        {tmdb_key="",acoustid_key="",updates=updates,build_info={version="3.2"},open_url=function() end},help).update({session=8,panel_options={}})
    local function at(id,page) for _,row in ipairs(with_updates.rows(page or "Updates")) do if row.id==id then return row end end end
    for _,row in ipairs(with_updates.rows("Updates")) do
        assert(row.heading or type(row.tip)=="string" or type(row.tip)=="table" and row.tip.options,"No usable help for "..tostring(row.id))
    end
    assert(at("Install update").label=="Install v3.3 (36 MB)")
    at("Install update").run(); assert(asked[1]=="install")
    assert(at("Check for updates").toggle and not at("Install updates by itself").toggle)
    at("Install updates by itself").run()
    assert(applied.category=="panel-options" and applied.values.update_auto==true and asked[2]=="install")
    updates.info.ready="3.3"
    assert(not at("Install update") and at("Don't install it"))
    -- Busy rows stay where they are, so a second Enter can't reach the next one, and nothing runs twice.
    updates.busy,updates.doing="Checking…","check"
    local before=#asked
    at("Don't install it").run(); at("Check now").run(); at("Get mpv-aura-osd").run()
    assert(#asked==before and at("Check now").label=="Check now   Checking…")
    updates.busy,updates.doing=nil,nil
    at("Check for updates").run()
    assert(applied.values.update_check==false and not at("Install updates by itself"))
    -- Nothing is downloaded before it was confirmed.
    answers.companion={companion={available=false}}
    asked={}; at("Get mpv-aura-osd").run()
    assert(#asked==1 and #pages==0)
    answers.companion={companion={available=true,version="1.0",size=3*1048576}}
    answers["get-companion"]={companion={installed=true,others={"uosc"}}}
    at("Get mpv-aura-osd").run()
    assert(pages[1]=="Confirm" and asked[#asked]=="companion","It was installed without asking")
    at("Confirm","Confirm").run()
    assert(asked[#asked]=="get-companion")
    assert(at("mpv-aura-osd").label=="mpv-aura-osd   Installed" and at("Left to do").label=="Then take uosc out of scripts")
    missing,updates.added=false,nil
    assert(not at("Get mpv-aura-osd") and not at("mpv-aura-osd"))
    -- Card edits are saved as they are made, and shown at once without waiting for the plugin.
    find("Card text","Release group").run()
    assert(applied.category=="appearance" and applied.scope=="global" and applied.values.group==false and not applied.replace)
    assert(find("Card text","Release group").toggle==false,"The saved edit was not shown")
    find("Appearance","Media layout").run()
    select_choice("anime")
    find("Appearance","Preset").run()
    select_choice("clean")
    assert(applied.values.anime_layout.preset=="clean" and not applied.replace,"A layout preset replaced the whole card")
    find("Appearance","Media layout").run()
    select_choice("all")
    find("Appearance","Preset").run()
    select_choice("clean")
    assert(applied.values.preset=="clean" and applied.replace)
    menu.update(initial)
    -- Locks: one for everything hides the single ones.
    find("Panel look","Lock everything").run()
    assert(applied.values.lock_all==true and not find("Panel look","Lock size") and model.place().lock_size)
    find("Panel look","Lock everything").run()
    assert(applied.values.lock_all==false and find("Panel look","Lock home page") and not model.place().lock_size)
    find("Panel look","Remember position").run()
    assert(applied.values.remember==false)
    menu.update(initial)
    -- Last.fm: account, current scrobble, love, queue and scoped scrobbling settings.
    menu.update({session=8,scrobble_allowed=true,scrobbling={enabled=true},lastfm={
        account={name="listener",url="https://www.last.fm/user/listener",persistent=true},
        listen={identity={8,"A","T"},track={artist="Artist",track="Track"},credited=65,point=100},
        track={loved=false},queued=2,history={tracks={{artist="Artist",track="Old",timestamp=1700000000,status="sent"}}}}})
    assert(find("Last.fm","Account").label=="Account   listener")
    assert(find("Last.fm","Now listening").label=="Now listening   Artist – Track")
    assert(find("Last.fm","Scrobble progress").label=="Scrobble progress   01:05 of 01:40")
    find("Last.fm","Love on Last.fm").run()
    assert(job.op=="lastfm-love")
    assert(find("Now playing","Love on Last.fm"),"Now playing did not offer Love on Last.fm")
    assert(find("Now playing","Last.fm status").label=="Last.fm   01:05 of 01:40","Now playing lacks the scrobble progress")
    find("Now playing","Hide Discord for 1 hour").run()
    assert(last_request.action=="hide_minutes" and last_request.minutes==60)
    find("Last.fm","Queued scrobbles").run()
    assert(job.op=="lastfm-send")
    find("Last.fm","Scrobbling").run()
    assert(applied.category=="scrobbling" and applied.values.enabled==false)
    find("Last.fm","Scrobble point").run()
    select_choice("75")
    assert(applied.category=="scrobbling" and applied.values.threshold==75)
    assert(find("Recent scrobbles","Recent scrobble 1").label:match("Artist – Old · sent$"))
    find("Disconnect Last.fm","Disconnect and keep queue").run()
    assert(job.op=="lastfm-disconnect" and not job.forget_queue)
    menu.update({session=8,lastfm={account={}}})
    find("Last.fm","Connect Last.fm").run()
    assert(job.op=="lastfm-connect")
    -- Diagnostics names the installed release; a source checkout says so.
    menu.update({session=8,version="2.3"})
    assert(find("Diagnostics","Release").label=="Release   v2.3 · source build","Diagnostics did not show the release")
    assert(find("Diagnostics","Release").tip:match("installed version"))
    -- Timed hiding shows its end time and resumes in one step; duplicate rows are gone.
    menu.update({session=8,hidden_seconds=600})
    assert(find("Privacy & windows","Hidden until").label:match("^Hidden until   %d%d:%d%d$"))
    find("Privacy & windows","Resume Discord now").run()
    assert(last_request.action=="hide_minutes" and last_request.minutes==0)
    find("Privacy & windows","Hide Discord").run()
    select_choice("180")
    assert(last_request.action=="hide_minutes" and last_request.minutes==180)
    assert(not find("Privacy & windows","Use this window") and not find("Recognition & folders","Folder filters"))
    -- A file that is private in mpv-aura-osd says so. Without that nothing mentions it.
    assert(not find("Privacy & windows","This file"),"An ordinary file was called private")
    menu.update({session=8,private_elsewhere=true})
    assert(find("Privacy & windows","This file").label=="This file   Private in mpv-aura-osd","A private file was not explained")
    -- One search form: the chosen provider, a prefilled title, and IDs or links from three sites.
    menu.update({session=8,allowed=true,match=42,title="Fixture anime",provider="local"})
    assert(find("Recognition & folders","Search").label=="Search   Fixture anime")
    find("Recognition & folders","Search").run()
    assert(job.op=="search" and job.provider=="anilist" and job.query=="Fixture anime")
    typed="https://www.themoviedb.org/tv/84958-loki"
    find("Recognition & folders","Enter ID or link").run()
    assert(job.op=="search" and job.provider=="tmdb-tv" and job.identifier==84958 and job.query=="")
    typed="https://anilist.co/anime/21"
    find("Recognition & folders","Enter ID or link").run()
    find("Confirm","Confirm").run()
    assert(applied.category=="match" and applied.values.id==21)
    typed=nil
    find("Recognition & folders","Search provider").run()
    select_choice("tvmaze")
    typed="73"
    find("Recognition & folders","Enter ID or link").run()
    assert(job.provider=="tvmaze" and job.identifier==73)
    typed=nil
    find("Recognition & folders","Save for").run()
    assert(choices[2].disabled and choices[3].disabled)
    menu.update({session=8,has_file=true,has_local_folder=true})
    assert(find("Recognition & folders","Save for").label=="Save for   File")
    find("Recognition & folders","Save for").run()
    select_choice("global")
    assert(applied.category=="save-scopes" and applied.values["Recognition & folders"]=="global")
    -- The narrow first page names the lists page like its title does, and still opens it.
    local lists=find("Menu","AniList")
    assert(lists.label:match("^Anime lists") and lists.tip,"The first page used the page's old name")
    for _,item in ipairs(model.rows("Menu")) do assert(not item.label:find("AniList",1,true)) end
    -- Quick switches change the setting for all media, and a generic card comes back as a generic card.
    local function tile(name)
        for _,cell in ipairs(find("Menu","Quick switches").cells) do if cell.id==name then return cell end end
    end
    menu.update({session=8,has_file=true,privacy={mode="generic"}})
    assert(tile("Sharing").on and tile("Sharing").sub=="Generic card")
    tile("Sharing").run()
    assert(applied.category=="privacy" and applied.scope=="global" and applied.values.mode=="hidden")
    menu.update({session=8,has_file=true,privacy={mode="hidden"},panel_options={sharing_mode="generic"}})
    assert(not tile("Sharing").on)
    tile("Sharing").run()
    assert(applied.values.mode=="generic","The switch turned a generic card into a full one")
    menu.update({session=8,has_file=true,privacy={mode="full"},reason="Sharing off"})
    assert(not tile("Sharing").on and tile("Sharing").sub=="Turned off","The card was off, but its switch was not")
    local send,sent=mp.commandv
    mp.commandv=function(...) sent=table.concat({...}," ") end
    tile("Sharing").run(); mp.commandv=send
    assert(sent=="script-message-to rich_presence on","The switch did not turn the card on again")
    tile("Tracking").run()
    assert(menu.page=="Accounts","Tracking without an account did not offer to connect one")
    tile("Hide for 1 hour").run()
    assert(last_request.action=="hide_minutes" and last_request.minutes==60)
    -- Every section of the panel can be opened from here.
    for _,name in ipairs(model.sections) do assert(find("Menu",name),name.." is missing from the first page") end
    -- Search looks through the settings of every page and opens the one that was picked.
    typed="blur str"
    find("Menu","Search settings").run()
    assert(menu.page=="Panel look" and menu.memory["Panel look"].id=="Blur strength","Search did not open the setting")
    typed="scrobble point"
    menu.page="Menu"
    find("Menu","Search settings").run()
    assert(menu.page=="Last.fm" and menu.memory["Last.fm"].id=="Scrobble point")
    typed=nil
    assert(find("Menu","Result 1").label=="Scrobble point   Last.fm")
    assert(model.before_leave("Menu")==false and not find("Menu","Result 1"),"Back did not clear the search first")
    assert(model.before_leave("Menu")==true)
    menu.update({session=8,has_file=true,has_local_folder=true})
    find("Menu","Recognition & folders").run()
    assert(find("Recognition & folders","Save for").label=="Save for   Global")
    find("Recognition & folders","Media recognition").run()
    select_choice("anime")
    find("Confirm","Confirm").run()
    assert(applied.category=="sources" and applied.scope=="global")
    menu.update(initial)
    assert(find("AniList","Episode watch time").label=="Episode watch time   01:40","Watch time was not read from the current record")
    assert(find("AniList","Watch started") and find("AniList","Last watched"))
    assert(not find("Card preview","start") and not find("Card preview","end"),"Discord timestamps leaked into the preview")
    assert(find("Card preview","Details").tip:match("^Read only%.") and type(find("Card text","Details").tip)=="table",
        "Preview and editable help were mixed")
    find("Card preview","Public button 1").run()
    assert(opened=="https://anilist.co/anime/42","Preview link did not open its URL")
    assert(find("Providers","TMDB attribution").label=="This product uses the TMDB API but is not endorsed or certified by TMDB.")
    assert(not find("AniList","Message"),"A saved worker message was repeated")
    model.notice("Disconnected.","AniList")
    assert(find("AniList","Message").label=="Disconnected.")
    menu.page="Privacy & windows"
    model.changed()
    model.notice("Progress refreshed.","AniList")
    assert(not find("Privacy & windows","Message"),"Account notice appeared on a different page")
    find("Disconnect account","Forget local watch history").run()
    assert(menu.page=="Confirm")
    local parts={}
    for _,row in ipairs(model.rows("Confirm")) do if row.plain then parts[#parts+1]=row.label end end
    assert(table.concat(parts," "):find("forget local history?",1,true),"Confirmation split a word")

    menu.page="AniList"
    local proposal={key="5/42/2/0",title="Fixture anime",media=42,episode=2,before=1,
        status="CURRENT",base={id=9,status="PAUSED"}}
    local snapshot={session=8,allowed=true,match=42,title="Fixture anime",episode="2",watch_episode=true,
        account={id=5,name="Viewer",generation="test"},service={proposal=proposal},pending={proposal}}
    menu.update(snapshot)
    find("AniList","Update and switch to Watching").run()
    local function confirmation()
        local text={}
        for _,row in ipairs(model.rows("Confirm")) do if row.plain then text[#text+1]=row.label end end
        return table.concat(text," ")
    end
    assert(confirmation():find("Paused → Watching",1,true))
    find("Confirm","Confirm").run()
    assert(job.op=="accept" and not job.keep_status and job.proposal==proposal.key)
    assert(find("Pending updates","Proposal "..proposal.key).label:find("Ready",1,true),"Playing update is not Ready")
    proposal.offline=true
    menu.update(snapshot)
    assert(find("Pending updates","Proposal "..proposal.key).label:find("Needs a refresh",1,true))
    find("Pending updates","Check pending "..proposal.key).run()
    assert(job.op=="read","Check now did not read the list")
    proposal.offline=nil
    proposal.base.progress=1
    snapshot.service.entry={media=42,viewer=5,session=8,progress=2,id=9,status="CURRENT"}
    menu.update(snapshot)
    assert(find("Pending updates","Proposal "..proposal.key).label:find("Conflict",1,true),"Changed list did not show a conflict")
    proposal.base.progress=nil
    snapshot.service.entry=nil
    snapshot.episode="3"
    proposal.needs_review=true
    menu.update(snapshot)
    assert(find("Pending updates","Proposal "..proposal.key).label:find("Unconfirmed",1,true))
    proposal.needs_review=nil
    snapshot.episode="2"
    menu.update(snapshot)
    find("Pending updates","Update progress only").run()
    assert(confirmation():find("Keep Paused for later updates",1,true))
    find("Confirm","Confirm").run()
    assert(job.op=="accept" and job.keep_status)
    proposal.status="COMPLETED"
    proposal.repeat_count=3
    proposal.base={id=9,status="REPEATING",["repeat"]=2}
    menu.update(snapshot)
    find("AniList","Finish rewatch").run()
    assert(confirmation():find("Rewatching → Completed",1,true) and confirmation():find("Rewatches 2 → 3",1,true))

    -- Pending updates can be checked and applied from the list without playing the episode.
    snapshot.episode="7"
    snapshot.watch_episode=false
    proposal.status=nil
    proposal.repeat_count=nil
    proposal.before=0
    proposal.revision="r1"
    proposal.base={id=9,status="CURRENT",progress=0}
    menu.update(snapshot)
    assert(find("Pending updates","Proposal "..proposal.key).label:find("Play to apply",1,true))
    find("Pending updates","Review "..proposal.key).run()
    assert(job.op=="check-pending" and job.proposal==proposal.key,"Review now did not check the update")
    proposal.review={state="ready",checked=os.time()}
    menu.update(snapshot)
    assert(find("Pending updates","Proposal "..proposal.key).label:find("Checked",1,true))
    find("Pending updates","Update episode 2").run()
    assert(confirmation():find("Records episodes 1 to 2 one at a time",1,true),"Stepping was not explained")
    find("Confirm","Confirm").run()
    assert(job.op=="apply-pending" and job.revision=="r1","A checked update was not applied from the list")
    snapshot.anilist_updates={step=false}
    menu.update(snapshot)
    find("Pending updates","Update episode 2").run()
    assert(confirmation():find("Episode gap",1,true))
    find("AniList","Step through episodes").run()
    assert(applied.category=="anilist-updates" and applied.values.step==true and applied.scope=="global")
    snapshot.anilist_updates=nil
    proposal.review={state="conflict",checked=os.time()}
    menu.update(snapshot)
    assert(find("Pending updates","Proposal "..proposal.key).label:find("Changed on AniList",1,true))
    assert(not find("Pending updates","Review "..proposal.key),"A conflict offered Review now again")
    proposal.review={state="done",progress=3,checked=os.time()}
    menu.update(snapshot)
    assert(find("Pending updates","Proposal "..proposal.key).label:find("Already on AniList",1,true))
    find("Pending updates","Remove "..proposal.key).run()
    assert(job.op=="skip" and job.proposal==proposal.key)
    proposal.review=nil
    local later={key="5/42/3/0",title="Fixture anime",media=42,episode=3,before=0,base={id=9,status="CURRENT"}}
    snapshot.pending={proposal,later}
    menu.update(snapshot)
    assert(find("Pending updates","Proposal "..proposal.key).label:find("Covered by episode 3",1,true))
    assert(not find("Pending updates","Review "..proposal.key) and find("Pending updates","Review "..later.key))
    find("Pending updates","If already on AniList").run()
    snapshot.pending={proposal}
    snapshot.episode="2"
    snapshot.watch_episode=true
    -- Step progress, Cancel and the pending count on Now playing.
    snapshot.step_progress={title="Fixture anime",step=3,target=5}
    menu.update(snapshot)
    assert(find("Now playing","Updating AniList").label=="Updating AniList   Fixture anime · episode 3 of 5")
    assert(find("AniList","Updating AniList"))
    find("Now playing","Cancel update").run()
    assert(last_request.action=="cancel_steps","Cancel did not stop the steps")
    snapshot.step_progress=nil
    menu.update(snapshot)
    assert(not find("Now playing","Cancel update"))
    assert(find("Now playing","Pending updates").label=="Pending updates   1")
    find("Now playing","Pending updates").run()
    assert(menu.page=="Pending updates","Pending count did not open the list")

    menu.page="AniList"
    snapshot.tracking={mode="off"}
    snapshot.episode_watch={elapsed=0}
    menu.update(snapshot)
    local watch=find("AniList","Episode watch time")
    assert(watch.label=="Episode watch time   Tracking is off","An empty record hid the off state")
    assert(watch.tip:find("Manual, Ask, or Auto",1,true))
    assert(not find("AniList","Watch started"))
    find("AniList","Tracking").run()
    select_choice("manual")
    assert(applied.category=="tracking" and applied.values.mode=="manual")
    snapshot.episode_watch={elapsed=19.2,first_watched=1000,last_watched=20000}
    menu.update(snapshot)
    assert(find("AniList","Episode watch time").label=="Episode watch time   Tracking is off · 00:19 saved")
    assert(find("AniList","Watch started") and find("AniList","Last watched"))
    snapshot.episode_watch={}
    snapshot.tracking.mode="manual"
    menu.update(snapshot)
    assert(find("AniList","Episode watch time").label=="Episode watch time   No time recorded yet")
    local rewatch=find("AniList","Rewatch tracking").tip.options
    assert(rewatch[1].detail:find("episode 1",1,true) and rewatch[2].detail:find("already marked Rewatching",1,true))
    snapshot.tracking.mode="ask"
    menu.update(snapshot)
    assert(find("AniList","Ask timing").label=="Ask timing   At threshold")
    find("AniList","Ask timing").run()
    select_choice("end")
    assert(applied.values.ask_timing=="end")
    assert(find("AniList","Ask prompt timeout"))
    assert(not find("AniList","Ask prompt position") and not find("AniList","Before leaving position"),"Positions shown while the pill is shared")
    snapshot.panel_options={prompts="corners"}
    menu.update(snapshot)
    assert(find("AniList","Ask prompt position"))
    assert(find("AniList","Before leaving position").label=="Before leaving position   Center")
    find("AniList","Before leaving position").run()
    select_choice("top-right")
    assert(applied.values.ask_leave_position=="top-right")
    snapshot.tracking.mode="auto"
    menu.update(snapshot)
    assert(find("AniList","Before leaving position") and not find("AniList","Ask timing"))
    snapshot.panel_options=nil
    menu.update(snapshot)
    find("AniList","Ask prompt timeout").run()
    assert(choices[1].label=="Never")
    select_choice("never")
    assert(applied.values.ask_timeout==0)
    snapshot.tracking.ask_timeout=0
    snapshot.total=12
    snapshot.service.entry={media=42,viewer=5,session=8,progress=3,id=9,status="CURRENT"}
    menu.update(snapshot)
    assert(find("AniList","Ask prompt timeout").label=="Ask prompt timeout   Never")
    -- The card of the playing anime records one more episode at once, and opens the editor.
    local function edit(id) return find("Edit entry",id) end
    local card_row=find("AniList","List entry")
    assert(card_row.media.detail=="3 of 12 · Watching" and find("Now playing","List entry").media.step)
    card_row.media.step()
    assert(job.op=="list-step" and job.progress==3 and job.base.progress==3 and not job.key)
    card_row.run()
    assert(menu.page=="Edit entry","The card did not open the editor")
    local draft=edit("Episodes watched")
    assert(draft.stepper and draft.label=="Episodes watched   3" and not edit("Save entry"))
    draft.adjust(1)
    assert(edit("Episodes watched").label=="Episodes watched   4" and edit("Episodes watched").note=="was 3")
    edit("Save entry").run()
    assert(job.op=="write" and job.target==4 and job.base.progress==3 and not job.pick,"One episode should save without a question")
    assert(edit("Saving…") and not edit("Save entry"),"A second save could be sent before the first is answered")
    snapshot.service.notice="n1"
    menu.update(snapshot)
    assert(edit("Save entry"),"A failed save lost the edit")
    edit("Episodes watched").adjust(-1)
    assert(not edit("Save entry"))
    typed="7"; edit("Episodes watched").run(); typed=nil
    edit("Save entry").run()
    assert(confirmation():find("Records episodes 4 to 7 one at a time",1,true),"A jump was sent without a question")
    edit("Discard edits").run()
    -- The editor collects a draft, names both lists' values, and forgets a value once the entry matches.
    local function pick_value(id,value) edit(id).run(); select_choice(value) end
    local function pick_status(name)
        for _,cell in ipairs(edit("Status").cells) do if cell.label==name then return cell.run() end end
        error("No status "..name)
    end
    snapshot.account.score_format="POINT_100"
    snapshot.mal={account={name="MalViewer"}}
    snapshot.service.details={media=42,score=80,raw=80,startedAt="",completedAt="",notes="One\nTwo",private=false,
        hiddenFromStatusLists=false,favourite=false}
    snapshot.service.other={id=7,media=42,progress=3,status="CURRENT",total=11,priority=0,tags=""}
    menu.update(snapshot)
    assert(edit("Score").label=="Score   80 / 100" and find("AniList","Tracking list").label=="Tracking list   Both")
    assert(edit("List entry").media.extra=="MyAnimeList: 3 of 11 · Watching")
    assert(find("AniList","Score format").label=="Score format   From AniList · 100 points")
    local score=edit("Score").slider
    assert(score.max==100 and score.step==1)
    score.set(85)
    assert(edit("Score").label=="Score   85 / 100" and edit("Score").slider.was==80)
    assert(edit("Score").tip:find("MyAnimeList gets 9 / 10",1,true))
    typed="100.5"; edit("Score").run()
    assert(edit("Score").label=="Score   85 / 100","A score outside the format was kept")
    assert(not edit("Notes"))
    edit("More fields").run()
    typed="One↵Three"; edit("Notes").run()
    typed="2026-13x"; pick_value("Start date","type")
    assert(edit("Start date").label=="Start date   None")
    typed="2026-04"; pick_value("Start date","type")
    typed="b , a"; edit("Tags").run()
    typed=nil
    edit("Private").run()
    edit("Rewatches").adjust(1)
    pick_value("Priority","2")
    assert(edit("Save entry").label=="Save   7 changes")
    assert(edit("Save entry").tip:find("Score 80 / 100 → 85 / 100 (MyAnimeList 9)",1,true))
    edit("Save entry").run()
    local sent=job.fields
    assert(job.op=="edit-entry" and sent.score==85 and sent.notes=="One\nThree" and sent.startedAt=="2026-04" and sent.tags=="b, a"
        and sent.private==true and sent["repeat"]==1 and sent.priority==2 and sent.progress==nil and sent.status==nil)
    for key,value in pairs({score=85,raw=85,notes="One\nThree",startedAt="2026-04",private=true}) do snapshot.service.details[key]=value end
    snapshot.service.entry["repeat"]=1
    snapshot.service.other.priority,snapshot.service.other.tags=2,"b, a"
    snapshot.service.notice="n2"
    menu.update(snapshot)
    assert(not edit("Save entry"),"Saved values still counted as changes")
    -- Completing an entry moves progress to the last episode, and progress still goes through the stepping update.
    pick_status("Completed"); edit("Score").slider.set(0)
    assert(edit("Episodes watched").label=="Episodes watched   12")
    edit("Save entry").run()
    assert(confirmation():find("Episodes 3 → 12 (MyAnimeList 11)",1,true) and confirmation():find("Watching → Completed",1,true))
    find("Confirm","Confirm").run()
    assert(job.op=="write" and job.target==12 and job.status=="COMPLETED" and job.fields.score==0)
    snapshot.service.notice="n3"
    menu.update(snapshot)
    edit("Discard edits").run()
    -- Lists that disagree show both values, and nothing is sent without a choice.
    snapshot.service.differences={progress={3,5},raw={85,60}}
    menu.update(snapshot)
    assert(edit("Episodes differ").label=="Episodes differ   AniList 3 · MyAnimeList 5" and not edit("Status differs"))
    assert(edit("Score differs").label=="Score differs   AniList 85 / 100 · MyAnimeList 6 / 10")
    edit("Use MyAnimeList values").run()
    find("Confirm","Confirm").run()
    assert(job.op=="read" and job.use=="myanimelist")
    snapshot.service.differences=nil
    snapshot.service.other={media=42,progress=0}
    menu.update(snapshot)
    edit("Add to MyAnimeList").run(); find("Confirm","Confirm").run()
    assert(job.use=="anilist" and not edit("Remove from both lists"))
    snapshot.service.other={error="This anime is not on MyAnimeList."}
    menu.update(snapshot)
    assert(edit("List entry").media.extra_state=="warn" and not edit("Priority"))
    edit("Remove from AniList").run()
    assert(confirmation():find("Undo last change can put them back",1,true))
    find("Confirm","Confirm").run()
    assert(job.op=="remove-entry" and not job.both)
    find("AniList","Tracking list").run(); select_choice("anilist")
    assert(applied.values.list=="anilist")
    snapshot.anilist_updates={list="anilist",score_format="POINT_5"}
    menu.update(snapshot)
    assert(not edit("List entry").media.extra and not find("AniList","When the lists disagree"))
    assert(edit("Score").slider.max==5)
    snapshot.anilist_updates={score_format="POINT_10_DECIMAL"}
    menu.update(snapshot)
    edit("Score").slider.set(8.3)
    assert(edit("Score").label=="Score   8.3 / 10" and edit("Score").slider.value==8.3)
    edit("Score").adjust(1)
    assert(edit("Score").label=="Score   8.4 / 10")
    edit("Discard edits").run()
    -- An anime on neither list can be added with a status.
    snapshot.service.entry.id=nil
    menu.update(snapshot)
    pick_status("Planning")
    assert(edit("Save entry").label=="Add to list   1 change")
    edit("Save entry").run()
    assert(job.op=="edit-entry" and job.fields.status=="PLANNING" and job.fields.progress==nil)
    snapshot.service.notice="n4"
    menu.update(snapshot)
    edit("Discard edits").run()
    -- My list: any anime can be opened, edited and stepped, and the last change can be undone.
    snapshot.service.entry.id=9
    snapshot.service.details={media=42,score=8,raw=80,startedAt="",completedAt="",notes=""}
    snapshot.anilist_updates=nil
    snapshot.service.context,snapshot.service.generation=8,"test"
    menu.page="My list"
    menu.update(snapshot)
    assert(job.op=="list-read" and job.status=="CURRENT" and job.sort=="updated","My list was not read")
    job=nil
    menu.update(snapshot)
    assert(not job,"My list was asked for twice")
    snapshot.service.library={status="CURRENT",sort="updated",query="",page=1,pages=2,count=41,total=60,counts={CURRENT=41,PLANNING=19},items={
        {key=77,title="Other show",progress=4,total=26,status="CURRENT",score=0,cover="https://s4.anilist.co/a.jpg"},
        {key=78,title="Endless show",progress=812,total=0,status="CURRENT",score=90},
        {key=79,title="Done show",progress=26,total=26,status="COMPLETED",score=0}}}
    menu.update(snapshot)
    assert(find("My list","anime77").media.detail=="4 of 26" and find("My list","anime78").media.detail=="812 watched · Score 90 / 100")
    assert(find("My list","anime79").media.detail=="All 26 episodes" and not find("My list","anime79").media.step)
    find("My list","anime77").media.step()
    assert(job.op=="list-step" and job.key==77 and job.progress==4)
    local function tool(id) for _,cell in ipairs(find("My list","List view").cells) do if cell.id==id then return cell end end end
    assert(not tool("list-undo").run,"Undo was offered with nothing to undo")
    tool("list-view").run()
    assert(applied.category=="anilist-updates" and applied.values.view=="covers")
    snapshot.anilist_updates={view="covers"}
    menu.update(snapshot)
    local covers=find("My list","covers1")
    assert(covers.tiles==2 and #covers.cells==2 and #find("My list","covers2").cells==1 and covers.cells[1].label=="Other show")
    snapshot.anilist_updates=nil
    menu.update(snapshot)
    typed="fri"; tool("list-search").run(); typed=nil
    assert(job.op=="list-read" and job.query=="fri" and job.page==1 and find("My list","Clear list search"))
    find("My list","Clear list search").run()
    find("My list","List pages").cells[2].run()
    assert(job.page==2)
    find("My list","anime77").run()
    assert(menu.page=="Edit entry" and job.op=="list-open" and job.key==77 and edit("List status"))
    snapshot.service.picked={key=77,media=1077,title="Other show",total=26,entry={media=1077,viewer=5,session=8,progress=4,id=70,status="PAUSED"},
        details={media=1077,score=0,raw=0,startedAt="",completedAt="",notes=""}}
    menu.update(snapshot)
    assert(edit("List entry").media.title=="Other show" and not edit("Mark current episode watched"))
    pick_status("Watching")
    edit("Save entry").run()
    assert(job.op=="edit-entry" and job.pick==1077 and job.base.id==70 and job.fields.status=="CURRENT")
    -- Another file starts: the open anime and its edits stay, and it is read again for the new session.
    snapshot.session,snapshot.service=9,{}
    menu.update(snapshot)
    assert(menu.page=="Edit entry" and edit("List status"))
    snapshot.service={context=9,generation="test",notice="n5",picked={key=77,media=1077,title="Other show",total=26,
        entry={media=1077,viewer=5,session=9,progress=4,id=70,status="PAUSED"}},
        undo={id="u1",title="Other show",before={progress=4,raw=0},after={progress=5,raw=80},names={}}}
    menu.update(snapshot)
    assert(edit("Save entry"),"Edits of an anime from My list were lost with the file")
    assert(edit("Undo last change").label=="Undo last change   Other show · score, episode 4 → 5")
    edit("Undo last change").run()
    assert(job.op=="undo" and job.change=="u1")
    snapshot.service.undo={id="u2",title="Other show",removed=true,before={},after={},names={}}
    menu.update(snapshot)
    edit("Undo last change").run()
    assert(confirmation():find("Put Other show back",1,true) and confirmation():find("Custom lists",1,true))
    snapshot.private=true
    menu.update(snapshot)
    assert(find("My list","My list").label:find("private session",1,true) and edit("List entry").label:find("private session",1,true))
    snapshot.private,snapshot.session=nil,8
    snapshot.service={entry={media=42,viewer=5,session=8,progress=3,id=9,status="CURRENT"}}
    menu.update(snapshot)
    menu.page="AniList"
    find("AniList","List entry").run()
    -- With MyAnimeList alone the same page uses its name, its statuses and 1 to 10.
    local before={account=snapshot.account,service=snapshot.service,updates=snapshot.anilist_updates,mal=snapshot.mal}
    snapshot.account={id="mal:9",name="MalViewer",generation="m1",site="myanimelist"}
    snapshot.mal={account={name="MalViewer"}}
    snapshot.anilist,snapshot.anilist_updates={},nil
    snapshot.service={entry={media=42,viewer="mal:9",session=8,progress=3,id=7,status="PAUSED",["repeat"]=0},
        details={media=42,score=8,raw=80,startedAt="",completedAt="",notes="",priority=0,tags=""}}
    menu.update(snapshot)
    assert(job.op=="read" and job.account=="m1","The MyAnimeList entry was not read")
    assert(model.page_name("AniList")=="Anime lists" and model.page_name("Appearance")=="Appearance")
    assert(find("AniList","List entry").label:find("On hold",1,true) and edit("Score").label=="Score   8 / 10")
    edit("More fields").run()
    assert(not edit("Private") and not find("AniList","Score format") and edit("Priority"))
    assert(find("Pending updates","If already on AniList").label:find("If already on MyAnimeList",1,true))
    assert(find("Accounts","Connect account").tip and find("Accounts","Account").label=="Account   Not signed in")
    assert(edit("Remove from MyAnimeList") and find("AniList","Tracking list").label=="Tracking list   MyAnimeList")
    for _,item in ipairs(model.rows("AniList")) do
        assert(item.fixed or not item.label:find("AniList",1,true),"A MyAnimeList page named AniList: "..item.label)
    end
    find("Accounts","Disconnect MyAnimeList").run()
    assert(menu.page=="Disconnect MyAnimeList")
    find("Disconnect MyAnimeList","Forget local watch history").run(); find("Confirm","Confirm").run()
    assert(job.op=="mal-disconnect" and job.forget_queue and job.forget_history)
    snapshot.account,snapshot.service,snapshot.anilist_updates,snapshot.mal=before.account,before.service,before.updates,before.mal
    snapshot.anilist_updates,snapshot.anilist,snapshot.mal=nil,nil,nil
    snapshot.service.entry.id,snapshot.service.details,snapshot.service.other=9,nil,nil
    menu.update(snapshot)
    typed="https://myanimelist.net/anime/52991/Sousou_no_Frieren"
    find("Recognition & folders","Enter ID or link").run()
    assert(job.op=="search" and job.provider=="myanimelist" and job.identifier==52991)
    typed=nil
    snapshot.recognition_options={confirm_fingerprint=true}
    menu.update(snapshot)
    assert(find("Recognition & folders","AcoustID fingerprinting").label=="AcoustID fingerprinting   Ask","Old switch did not carry over")
    find("Recognition & folders","AcoustID fingerprinting").run()
    select_choice("off")
    assert(applied.category=="recognition-options" and applied.values.fingerprint=="off" and applied.values.confirm_fingerprint==false)
    snapshot.recognition_options=nil
    for _,key in ipairs({"Stream channel","Stream title","Stream link"}) do
        assert(find("Card text",key),"Card text lacks "..key)
    end
    snapshot.hosted={["tmdb-relay"]={state="Rate limited",retry_after=60,time=1700000000}}
    menu.update(snapshot)
    assert(find("Diagnostics","TMDB relay").label:find("Rate limited · retry in 60 s",1,true),"Diagnostics lacks the relay state")
    assert(find("Diagnostics","AniList sign-in service").label=="AniList sign-in service   Not used yet")
    snapshot.hosted=nil
    snapshot.metadata_origin={tmdb="tvshow.nfo",episode="Episode 4.nfo"}
    menu.update(snapshot)
    assert(find("Match evidence","Metadata tmdb").label=="TMDB ID   from tvshow.nfo")
    assert(find("Match evidence","Metadata episode").label=="Episode   from Episode 4.nfo")
    snapshot.metadata_origin=nil

    -- Why this match: the titles that were compared, and the points of the marked one.
    snapshot.why={reason="matched",doubt=2,candidates={
        {name="First",year="2023",kind="anime",match=98,behind=0,points={{name="title",points=74},{name="length",points=-6}}},
        {name="Second",year="",kind="movie",match=80,behind=12.4,points={{name="year",points=-20}}}}}
    menu.update(snapshot)
    assert(find("Match evidence","How sure").label=="How sure   Some doubt")
    assert(find("Match evidence","Title 1").media.title=="First (2023)")
    assert(find("Match evidence","Point length").label=="The length does not fit   -6")
    assert(find("Match evidence","Together").label=="Together   68")
    find("Match evidence","Title 2").run()
    assert(find("Match evidence","Point year").label=="The year is different   -20" and not find("Match evidence","Point length",true))
    snapshot.why={reason="you picked it",chosen=true,candidates={}}
    menu.update(snapshot)
    assert(find("Match evidence","Match set by").label=="Match set by   Your saved choice")
    snapshot.why=nil

    -- Saved choices: open one, leave it unrecognized, give it another title, forget it.
    local kept="series:Z:/lib/Show|show|2"
    snapshot.records={{category="choice",scope=kept,label="Show",choice={provider="anilist",name="Picked",year="2020",saved=1700000000}},
        {category="choice",scope="title:86|",label="86",choice={provider="none"}}}
    snapshot.record_counts={choice=2}
    snapshot.has_file,snapshot.allowed=true,true
    menu.update(snapshot)
    assert(find("Saved choices","choice:"..kept).media.detail=="Show · Season 2")
    assert(find("Saved choices","choice:title:86|").media.detail=="Not recognized · This title in any folder")
    find("Saved choices","choice:"..kept).run()
    menu.update(snapshot)
    assert(find("Saved choice","Where").label=="Where   Z:/lib/Show")
    find("Saved choice","Leave it unrecognized").run()
    assert(last_request.op=="none" and last_request.scope==kept)
    typed="other"
    find("Saved choice","Choose another title").run()
    typed=nil
    assert(job.op=="search" and job.query=="other" and job.provider=="anilist")
    snapshot.service.search={id=job.request,state="ready",results={{id=7,provider="anilist",title="Other (2001)"}}}
    menu.update(snapshot)
    find("Search results","Other (2001)").run()
    assert(last_request.op=="use" and last_request.candidate.id==7 and last_request.request==job.request)
    find("Saved choice","Forget this choice").run()
    assert(last_request.op=="forget")
    snapshot.records,snapshot.record_counts,snapshot.service.search={},nil,nil
    menu.update(snapshot)
    assert(find("Saved choice","Forgotten") and find("Saved choices","No choices"))

    -- Personal videos: the mode and the list of folders.
    snapshot.personal_options={folders={"C:/Home"}}
    snapshot.folder_filter={mode="disabled",passes=true,current="C:/Phone",folders={}}
    menu.update(snapshot)
    find("Personal videos","Add the current folder").run()
    assert(applied.category=="personal-videos" and #applied.values.folders==2 and applied.values.folders[2]=="C:/Phone")
    find("Personal videos","Folder 1").run()
    assert(#applied.values.folders==0)
    find("Personal videos","Personal videos").run()
    select_choice("ask")
    assert(applied.values.mode=="ask")
    snapshot.personal_options=nil
    snapshot.save_scopes={["Recognition & folders"]="folder"}
    snapshot.has_local_folder=true
    snapshot.folder_filter={mode="disabled",passes=true,current=modules,folders={}}
    menu.update(snapshot)
    find("Recognition & folders","Save for").run()
    select_choice("folder")
    assert(find("Recognition & folders","Folder rule covers").label=="Folder rule covers   0 media files","Folder preview did not count")
    -- A huge folder tree stops early and shows a lower bound instead of freezing the player.
    local mp_utils=require("mp.utils")
    local real_readdir,reads=mp_utils.readdir,0
    mp_utils.readdir=function(_,kind)
        reads=reads+1
        local names={}
        for i=1,40 do names[i]=kind=="files" and ("clip"..i..".txt") or ("dir"..i) end
        if kind=="files" then names[1]="episode.mkv" end
        return names
    end
    snapshot.folder_filter={mode="disabled",passes=true,current="D:/huge",folders={}}
    menu.update(snapshot)
    local covers=find("Recognition & folders","Folder rule covers").label
    mp_utils.readdir=real_readdir
    assert(reads<=1000,"Folder counting read "..reads.." folders")
    assert(covers:match("^Folder rule covers   %d+%+ media files$"),covers)
    snapshot.folder_filter={mode="disabled",passes=true,current="D:/many",folders={}}
    mp_utils.readdir=function(_,kind)
        local names={}
        if kind=="files" then for i=1,1500 do names[i]="e"..i..".mkv" end end
        return names
    end
    menu.update(snapshot)
    covers=find("Recognition & folders","Folder rule covers").label
    mp_utils.readdir=real_readdir
    assert(covers=="Folder rule covers   1,000+ media files",covers)
    snapshot.save_scopes=nil
    snapshot.folder_filter={mode="whitelist",passes=false,current="D:/clips",folders={"D:/anime"}}
    snapshot.record_counts={cache=8,watch=2,match=1}
    snapshot.records={{category="cache",scope="v3:auto:wikidata/abcdef",label="v3:auto:wikidata",expires=1}}
    menu.update(snapshot)
    assert(find("Folder filters","Current folder access").label=="Current folder access   Blocked by filter")
    assert(find("Folder filters","Allow this file until it closes"))
    assert(find("Saved data","Saved caches").label=="Saved caches   8")
    assert(not find("Saved data","cache:v3:auto:wikidata/abcdef"))
    assert(find("Saved caches","Metadata cache"))
    assert(find("Saved: Metadata cache","cache:v3:auto:wikidata/abcdef").label:find("Expired",1,true))
    snapshot.record_counts={["lastfm-queue"]=2,["lastfm-history"]=1}
    snapshot.records={{category="lastfm-queue",scope="gen/1/w",artist="Evanescence",track="Going Under",timestamp=1700000000}}
    menu.update(snapshot)
    assert(find("Saved data","Saved Last.fm data").label=="Saved Last.fm data   3")
    assert(find("Saved Last.fm data","Queued scrobbles").label=="Queued scrobbles   2")
    local queued=find("Saved: Queued scrobbles","lastfm-queue:gen/1/w")
    assert(queued.label:find("Evanescence – Going Under",1,true),"Queued scrobble lacks its track")
    assert(find("Saved: Queued scrobbles","Clear all"),"Queued scrobbles cannot be cleared together")

    local popup_model,popup_request
    local popup_theme
    local popup_ui
    local stage=dofile(modules.."/pill.lua")(function(value)
        if value.name~="ask" then return {} end
        popup_model=value
        popup_ui={show=function() popup_ui.open=true end,draw=function() end,close=function() popup_ui.open=false; value.closed() end}
        return popup_ui
    end,{menu_animations=false,panel_theme=function(saved) popup_theme=saved; return {text="FFFFFF"} end})
    local ask=dofile(modules.."/ask.lua")(stage,function(req) popup_request=req end)
    local function popup_row(id)
        for _,item in ipairs(popup_model.rows()) do if item.id==id then return item end end
    end
    proposal.status="CURRENT"
    proposal.repeat_count=nil
    proposal.base={id=9,status="PAUSED"}
    proposal.account="test"
    ask.offer({id="first",session=8,position="bottom-left",seconds=10,timing="threshold",proposal=proposal,theme={preset="contrast"},options={prompts="corners"}})
    assert(popup_model.compact and popup_model.position()=="bottom-left","The prompt left its own corner")
    stage.update(nil,{pill_place="bottom-center"})
    assert(popup_model.position()=="bottom-center","The shared pill ignored its place")
    stage.update(nil,{})
    assert(popup_model.position()=="top-center","The shared pill is not at the top center")
    assert(popup_model.footer()=="Later · 10 s")
    assert(popup_model.theme().text=="FFFFFF" and popup_theme.preset=="contrast","The prompt ignored the panel look")
    assert(popup_row("status").label=="Status   Paused → Watching")
    assert(popup_row("status").change and popup_row("progress").change and not popup_row("update").change)
    popup_row("keep").run()
    assert(popup_request.ask_prompt=="first" and popup_request.job.op=="accept" and popup_request.job.keep_status)
    assert(not popup_row("update") and popup_model.footer():find("Saving",1,true))
    ask.notice("AniList is offline")
    assert(popup_row("notice").label=="AniList is offline" and popup_row("update"))
    popup_model.closed()
    assert(popup_request.action=="ask_dismiss" and popup_request.id=="first")

    ask.offer({id="film",session=8,position="center",seconds=0,timing="threshold",proposal={key="1/9/1/0",
        title="Fixture film",episode=1,before=0,total=1,status="COMPLETED",base={id=9,status="PLANNING"}}})
    assert(popup_row("episode").label=="Fixture film   Film" and popup_row("update").label=="Mark as completed")
    assert(popup_row("status").label=="Status   Planning → Completed" and popup_row("skip").label=="Skip this film")
    popup_model.closed()

    ask.offer({id="extra",session=8,position="center",seconds=0,timing="threshold",
        proposal={title="Fixture anime",review_only="Fractional episode 4.5"}})
    assert(popup_row("reason").label=="Fractional episode 4.5" and not popup_row("update"))
    assert(popup_model.footer()=="Continue")
    popup_model.closed()
    assert(popup_request.action=="ask_dismiss" and popup_request.id=="extra")
    local timer_count=#timers
    ask.offer({id="second",session=8,position="top-right",seconds=0,timing="threshold",proposal=proposal})
    assert(popup_model.footer()=="Later" and #timers==timer_count)
    popup_model.closed()

    -- A prompt comes out of the edge it is closest to and goes back into it.
    width,height=1280,720
    for place,side in pairs({["top-center"]=2,["bottom-right"]=3}) do
        local box,seen
        local moving=dofile(modules.."/pill.lua")(sheet,{backdrop=function(bounds,_,_,_,_,shadow) box,seen=bounds,shadow end})
        moving.update({},{pill_place=place})
        moving.message("Saved")
        local first=box
        if side==2 then assert(first[4]<=0,"The pill did not start inside the top edge")
        else assert(first[1]>=width,"The pill did not start inside the right edge") end
        settle()
        local grown=box
        assert(grown[1]>0 and grown[2]>0 and grown[3]<width and grown[4]<height and grown[3]-grown[1]>40,"The pill did not grow out of the edge")
        moving.message_ui.close()
        assert(box and seen==1,"The pill was gone at once")
        clock=clock+1/60; animation().fn()
        -- The text gets smaller together with it.
        local full=height
        for _=1,3 do clock=clock+1/60; animation().fn() end
        assert(paint:find("Saved",1,true) and paint_height>full*1.02,"The text did not shrink with the pill")
        -- Called back on its way out, it turns around instead of starting over.
        moving.message("Again")
        assert(box[4]>0 and box[1]<width,"The pill jumped back into the edge")
        settle()
        assert(math.abs(box[2]-grown[2])<1,"The pill did not come back")
        moving.message_ui.close()
        settle()
        assert(box==nil and moving.message_ui.bounds()==nil,"The pill did not leave")
    end

    -- The home page is arranged with the mouse or the keyboard, and every change is saved at once.
    do  -- The whole menu next to mpv-aura-osd and a prompt: every page with the card on it opens and shows its picture.
        width,height=1280,720
        local cover,prompt
        local panel=dofile(modules.."/menu.lua")(sheet,function() end,{tmdb_key="",acoustid_key="",open_url=function() end,
            link={layer=function() return 2000 end,look=function() end,moved=function() end,present=function() return true end},
            prompt_bounds=function() return prompt end,menu_animations=false,motion_of=function() return {} end,
            card_images={show=function(large) cover=large end}},help)
        local snapshot={session=1,has_file=true,allowed=true,title="Fixture",card={name="mpv",details="Fixture",state="1",large_image="https://s4.anilist.co/a.jpg",buttons={}}}
        for _,page in ipairs({"Now playing","Appearance","Card text","Artwork & badge","Card buttons"}) do
            cover,prompt=nil,nil
            panel.show(page)
            clock=clock+2; panel.update(snapshot); panel.draw()
            assert(cover=="https://s4.anilist.co/a.jpg",page.." did not show the picture of the card")
            prompt={left=0,top=0,right=5000,bottom=5000}
            clock=clock+2; panel.update(snapshot)
            panel.draw()
            assert(not cover,page.." drew the picture over a prompt")
            panel.close()
        end
    end
    do
        local values,cleared={},nil
        local panel=dofile(modules.."/menu.lua")(sheet,function(req)
            if req.action=="apply" and req.category=="panel-options" then for key,value in pairs(req.values) do values[key]=value end end
            if req.action=="clear" then cleared=req end
        end,{tmdb_key="",acoustid_key="",open_url=function() end,menu_animations=false,motion_of=function() return {} end},help)
        panel.show()
        panel.update({session=1,has_file=true,panel_options={home_order={"Diagnostics","Something newer","AniList"}}})
        panel.draw()
        local function item(key) for _,hit in ipairs(panel.hits) do if hit.key==key then return hit end end end
        local size=height/paint_height
        local function mouse(name) for _,bind in ipairs(mouse_bindings) do if bind[1]==name then return bind end end end
        local function to(hit) x,y=(hit.x+hit.r)/2*size,(hit.y+hit.b)/2*size; panel.mouse_moved(nil,{hover=true}) end
        local function drag(from,over)
            to(item(from)); mouse("mbtn_left")[3]()
            to(item(over)); mouse("mbtn_left")[4]()
            clock=clock+2; panel.draw()
        end
        assert(item("row:Diagnostics").y<item("row:AniList").y,"The saved order was not used")
        item("header").fn()
        assert(panel.page=="Edit home")
        local first=item("row:Sharing")
        drag("row:Scrobbling","row:Sharing")
        assert(math.abs(item("row:Scrobbling").x-first.x)<1 and item("row:Sharing").x>first.x,"The tile did not take the place it was dropped on")
        assert(#values.home_order==18,"The whole order was not saved")
        drag("row:Block Quick switches","row:Block Now playing")
        assert(item("row:Block Quick switches").y<item("row:Block Now playing").y,"The block did not move")
        -- What was dragged stays selected, and the keys and buttons work on it.
        bindings["Shift+DOWN"]()
        assert(item("row:Block Quick switches").y>item("row:Block Now playing").y,"Shift and an arrow key did not move it back")
        to(item("row:Sharing")); mouse("mbtn_left")[3](); mouse("mbtn_left")[4]()
        local width=item("row:Sharing").r-item("row:Sharing").x
        bindings["+"]()
        assert(values.home_sizes.Sharing=="large" and item("row:Sharing").r-item("row:Sharing").x>width*1.4)
        bindings.DEL()
        assert(values.home_hidden[1]=="Sharing" and item("row:Sharing"),"A hidden tile has to stay on this page")
        item("arrange:5").fn()
        assert(panel.page=="Menu" and not item("row:Sharing") and item("row:Scrobbling"),"The hidden tile is still on the home page")
        item("header").fn()
        item("arrange:3").fn()
        assert(cleared.category=="panel-options" and #cleared.fields==3)
        -- A locked page stays as it is until it is unlocked.
        item("arrange:4").fn()
        assert(values.lock_layout==true and item("arrange:1").title=="Unlock")
        local locked=item("row:Tracking").x
        values.home_order=nil
        drag("row:Tracking","row:This window"); bindings.DEL(); bindings["+"]()
        assert(math.abs(item("row:Tracking").x-locked)<1 and not values.home_order,"A locked home page changed")
        item("arrange:1").fn()
        assert(values.lock_layout==false)
        -- Letting go outside of anything puts it back.
        local before=item("row:Tracking").x
        to(item("row:Tracking")); mouse("mbtn_left")[3]()
        x,y=0,0; panel.mouse_moved(nil,{hover=true}); mouse("mbtn_left")[4]()
        clock=clock+2; panel.draw()
        assert(math.abs(item("row:Tracking").x-before)<1)
        panel.close()
    end

    -- Colours: the cover by default, a saved theme keeps its own accent, and everything stays readable.
    do
        local cover,redraws="DC1E14",0
        local options={cover_colour=function(url) return url and cover end,blur_works=function() return true end,redraw=function() redraws=redraws+1 end}
        local themes=dofile(modules.."/theme.lua")(options)
        local function rgb(color) return color:sub(5,6)..color:sub(3,4)..color:sub(1,2) end
        local playing={cover="https://image.example/a.jpg",system={light=true,accent="1A1A60"}}
        local plain=themes.colors({}, {}, {})
        assert(rgb(plain.accent)=="9CCBFF" and plain.wash==0,"Without a cover the accent changed")
        for _,color in ipairs({"DC1E14","101060","F8F840","30A030","702070","FFFFFF","080808"}) do
            for _,preset in ipairs({"frosted","light","graphite"}) do
                for _,source in ipairs({"cover","card","windows"}) do
                    cover=color
                    themes.colors({preset=preset},{accent=source},{system={accent=color},cover="https://image.example/"..color},color..preset..source)
                    clock=clock+1
                    local c=themes.colors({preset=preset},{accent=source},{system={accent=color},cover="https://image.example/"..color},color..preset..source)
                    local least=preset=="light" and 4 or 6
                    assert(themes.contrast(rgb(c.accent),rgb(c.black))>=least and themes.contrast(rgb(c.card),rgb(c.black))>=least,
                        source.." "..color.." cannot be read on "..preset)
                    assert(themes.contrast(rgb(c.text),rgb(c.black))>=7 and themes.contrast(rgb(c.muted),rgb(c.black))>=4.5)
                    assert(themes.contrast(rgb(c.ink),rgb(c.accent))>=4,"The text on the accent cannot be read: "..source.." "..color.." "..preset)
                end
            end
        end
        assert(rgb(themes.colors({preset="glass"},{},playing).accent)=="AFD9FF","A theme from an older version lost its accent")
        assert(rgb(themes.colors({preset="contrast"},{accent="cover"},playing).accent)=="FFE14D","High contrast took the cover's color")
        local follow={scheme="windows"}
        assert(themes.colors({preset="glass"},follow,playing).text=="100D09")
        assert(rgb(themes.colors({preset="glass"},follow,{system={light=false}}).black)=="030405","A dark theme was replaced on dark Windows")
        assert(themes.colors({preset="light"},follow,{system={light=false}}).text=="F7F3EF")
        assert(themes.colors({preset="contrast"},follow,playing).text=="FFFFFF","High contrast followed Windows")
        -- Nothing new gives the same table, so a panel knows when it has to change.
        cover="3060F0"
        local before=themes.colors({}, {}, playing)
        assert(themes.colors({}, {}, playing)==before)
        cover="30C040"
        assert(themes.colors({}, {}, playing)~=before)
        cover=nil
        assert(themes.colors({}, {}, playing).wash==0)
    end

    -- A tooltip is made of the same glass as the panel, grows out of its row and glides to the next one.
    do
        local tip,owner
        local helped=sheet({sections={},closed=function() end,refresh=function() end,theme=function() return {accent="FFFFFF",text="FFFFFF",muted="CCCCCC",
                black="101010",row="202020",hint="101010",ink="000000",rim="FFFFFF",opacity=.6,blur=true,method="frosted",strength=20} end,
            backdrop=function(area,_,_,_,_,_,slot,who) if slot=="tip" then tip,owner=area,who end end,
            rows=function() return {{label="One",tip="Short help.",run=function() end},{label="Two",tip="Help for the second row.",run=function() end}} end})
        helped.show("Test")
        settle()
        local function hover(i)
            local row=helped.hits[i]
            x,y=(row.x+20)*height/paint_height,(row.y+row.b)/2*height/paint_height
            helped.mouse_moved(nil,{hover=true})
            for _,timer in ipairs(timers) do if not timer.killed and (timer.seconds==.33 or timer.seconds==.1) then timer.killed=true; timer.fn() end end
        end
        hover(1)
        assert(tip and owner==helped and paint:find("Short help.",1,true),"The tooltip has no glass of its own")
        local first={tip[1],tip[2],tip[3],tip[4]}
        settle()
        local full={tip[1],tip[2],tip[3],tip[4]}
        assert(full[3]-full[1]>1.5*(first[3]-first[1]) and full[3]-full[1]<300,"The tooltip did not grow to the size of its text")
        hover(2)
        assert(paint:find("second row",1,true) and tip[2]<full[2]+5,"The tooltip jumped to the next row")
        settle()
        assert(tip[2]>full[2]+5,"The tooltip did not follow")
        helped.close(); settle()
        assert(tip==nil,"The tooltip's glass stayed behind")
    end

    -- A new look morphs in, whatever changes and however many at once, and the panel rests afterwards.
    do
        local function look(values)
            local all={accent="FFFFFF",text="FFFFFF",muted="CCCCCC",black="101010",row="202020",hint="101010",ink="000000",rim="FFFFFF",
                opacity=.6,blur=false,font="Arial",strength=20}
            for key,value in pairs(values or {}) do all[key]=value end
            return all
        end
        local theme,density,card,asked=look(),"comfortable",1,0
        local worn=sheet({sections={},closed=function() end,refresh=function() end,theme=function() return theme end,density=function() return density end,
            card_scale=function() return card end,
            rows=function() asked=asked+1; return {{label="One",run=function() end},{label="Two",run=function() end}} end})
        worn.show("Test"); settle()
        local function frame()
            clock=clock+1/60
            local active=animation()
            if active then active.fn() end
        end
        local function top() return worn.hits[1].b-worn.hits[1].y end
        local tall,calls=top(),asked
        theme,density=look({text="00FF00",black="F0F0F0",font="Courier"}),"compact"
        worn.draw(); calls=asked
        assert(top()==tall and paint:find("FFFFFF",1,true),"A new look was there at once")
        for _=1,5 do frame() end
        local between=top()
        assert(between<tall and not paint:find("&H00FF00&",1,true),"The size did not move")
        -- Back before it arrived: it goes on from where it is.
        density="comfortable"; worn.draw()
        assert(math.abs(top()-between)<.01,"A change on the way jumped")
        calls=asked
        for _=1,120 do frame() end
        assert(math.abs(top()-tall)<.01 and paint:find("00FF00",1,true) and paint:find("fnCourier",1,true),"The new look did not arrive")
        assert(asked-calls<=1,"The rows were asked for again on each step")
        settle()
        local before=updates
        for _=1,10 do frame() end
        assert(updates==before,"The panel kept drawing after the change")
        -- A linked look has its own size. Only a new window size is there at once, also with another change on the way.
        local whole
        local themes=dofile(modules.."/theme.lua")({blur_works=function() return true end,link={look=function() return whole and {whole=whole,font="Arial"} end}})
        local function linked(scale,option,ink)
            whole={colors={top="1A1B22",bottom="0E0F14",solid="17181E",ink=ink or "F2F3F7",wash="FFFFFF",accent="8F7BFF",on_accent="0B0B10",good="6FD08C",warn="F2C14E",bad="FF6B6B"},
                alphas={dim=.68,faint=.42,track=.16,hover=.12,press=.18,menu=.28},
                glass={mode="live",body_top=.3,body_bottom=.4,rim_top=.16,rim_bottom=.048,saturation=1.4,fit=.2,shadow=1,blur=1,bend=0,fringe=.3},
                sizes={panel_radius=12,row_radius=10,row=36,heading=30,head=46,pad=6,text=14,small=12.5,note=12,title=15},
                scale=scale,pointer="full",options={scale=option}}
            return themes.colors({},{},{})
        end
        theme=linked(1,"1"); worn.draw(); settle()
        local function wide() return paint_height end
        local small=wide()
        theme=linked(1.4,"1.4"); worn.draw()
        assert(wide()==small,"A new size jumped")
        for _=1,4 do frame() end
        local moving=wide()
        theme=linked(1.4,"1.4","00FF00"); worn.draw()
        assert(math.abs(wide()-moving)<.01,"Another change on the way made the size jump")
        settle()
        assert(math.abs(wide()-small/1.4)<1)
        theme=linked(1,"1.4","00FF00"); worn.draw()
        assert(math.abs(wide()-small)<1,"The size did not follow the window")
        -- From a linked look to one of our own and back, which are made in different ways.
        for _,other in ipairs({look(),linked(1.2,"1.2"),look({blur=true,method="frosted"}),linked(1,"1")}) do
            theme=other; worn.draw()
            settle()
            assert(paint:find("One",1,true))
        end
        worn.close(); settle()
    end

    -- Resizing, moving and zooming the panel, with the mouse.
    do
        local place,saves,resets={},0,{}
        local framed=sheet({sections={},sizable=true,animate=false,closed=function() end,rows=function() return {{label="One",run=function() end}} end,refresh=function() end,
            place=function() return place end,save_place=function(values) saves=saves+1; for key,value in pairs(values) do place[key]=value end end,
            reset_place=function(what) resets[#resets+1]=what; place={} end})
        framed.show("Test")
        local function mouse(name) for _,bind in ipairs(mouse_bindings) do if bind[1]==name then return bind end end end
        local size=height/paint_height
        local function drag(from_x,from_y,to_x,to_y)
            x,y=from_x*size,from_y*size
            framed.mouse_moved(nil,{hover=true}); mouse("mbtn_left")[3]()
            x,y=to_x*size,to_y*size
            framed.mouse_moved(nil,{hover=true}); mouse("mbtn_left")[4]()
            clock=clock+2
            return framed.bounds()
        end
        local function same(one,two) return math.abs(one-two)<=1.5 end
        local before=framed.bounds()
        local after=drag(before.right,before.bottom,before.right+100,before.bottom+120)
        assert(same(after.left,before.left) and same(after.right,before.right+100) and same(after.bottom,before.bottom+120),"The corner did not resize the panel")
        assert(saves==1 and place.width and place.height,"The new size was not saved once")
        local moved=drag(after.left+60,after.top+12,after.left+260,after.top+92)
        assert(same(moved.left,after.left+200) and same(moved.top,after.top+80) and same(moved.right-moved.left,after.right-after.left),"The title did not move the panel")
        moved=drag(moved.left+60,moved.top+12,moved.left+60+moved.left*-1+20,moved.top+12)
        assert(place.x==0 and same(moved.left,12),"The panel did not snap to the edge")
        place.lock_place,place.lock_size=true,true
        framed.draw()
        local locked=drag(moved.left+60,moved.top+12,moved.left+200,moved.top+80)
        locked=drag(locked.right,locked.bottom,locked.right+90,locked.bottom+90)
        assert(same(locked.left,moved.left) and same(locked.right,moved.right) and saves==3,"A locked panel moved")
        place.lock_place,place.lock_size=nil,nil
        mouse("ctrl+wheel_up")[2]()
        assert(place.zoom==105 and framed.bounds().right*1.05>moved.right,"Ctrl and the wheel did not zoom")
        place.zoom=nil; clock=clock+2; framed.draw()
        local box=framed.bounds()
        x,y=box.right*size,(box.top+box.bottom)/2*size
        for _=1,2 do mouse("mbtn_left")[3](); mouse("mbtn_left")[4](); clock=clock+.1 end
        assert(resets[1]=="size","A double click on an edge did not reset the size")
        framed.close()
        -- A place that is not remembered lasts until the panel closes. The size is kept.
        place={remember=false,x=1000,y=1000}
        framed.show("Test"); clock=clock+2; framed.draw()
        local home=framed.bounds()
        assert(same(home.left,12),"A saved place was used although it should not be remembered")
        local away=drag(home.left+60,home.top+12,home.left+360,home.top+92)
        assert(same(away.left,home.left+300) and place.x==1000,"The panel did not stay where it was dragged")
        clock=clock+5; framed.draw()
        assert(same(framed.bounds().left,home.left+300))
        framed.close(); clock=clock+2; framed.show("Test"); clock=clock+2; framed.draw()
        assert(same(framed.bounds().left,home.left),"The panel did not open in its usual place")
        framed.close()
        -- A hand-made place and size keep their share of the window, whatever its size.
        place={x=700,y=300,width=500,height=400}
        local old_width,old_height=width,height
        local shares={}
        for i,window in ipairs({{1280,720},{2560,1440},{3840,2160},{960,540}}) do
            width,height=window[1],window[2]
            framed.show("Test"); clock=clock+2; framed.draw()
            local at=framed.bounds()
            local unit=height/paint_height/height
            shares[i]={at.left*unit,at.top*unit,at.right*unit,at.bottom*unit}
            assert(at.right*unit*height<=width and at.bottom*unit<=1)
            for n=1,4 do assert(math.abs(shares[i][n]-shares[1][n])<.03,"The panel changed its share of a "..width.." window: "..shares[i][n].." instead of "..shares[1][n]) end
            framed.close(); clock=clock+2
        end
        width,height=old_width,old_height
    end

    -- The not-sure prompt and the shared pill, with the real sheet.
    local sent={}
    local shared=dofile(modules.."/pill.lua")(sheet,{menu_animations=false})
    local picker=dofile(modules.."/pick.lua")(shared,function(req) sent[#sent+1]=req end)
    local list_prompt=dofile(modules.."/ask.lua")(shared,function(req) sent[#sent+1]=req end)
    local pick_ui=picker.view.ui
    local function press(label)
        for _,item in ipairs(pick_ui.hits) do if item.title==label then return (item.action or item.fn)() end end
        error("No button "..label)
    end
    local titles={{provider="anilist",kind="anime",id=1,name="Gintama",year="2006",format="TV",episodes=201,match=92,rating=85,popularity=300000,cover="https://s4.anilist.co/a.jpg"},
        {provider="tmdb-movie",kind="movie",id=2,name="Gintama",year="2017",match=90,votes=500,rating=70,cover=""}}
    local function unsure(id,extra)
        local value={id=id,session=8,file="Gintama - 03.mkv",label="Gintama",episodes=true,series=true,one=true,video=true,doubt=1,candidates=titles,options={}}
        for key,item in pairs(extra or {}) do value[key]=item end
        return value
    end
    picker.offer(unsure("8-1"))
    assert(pick_ui.open and paint:find("Gintama - 03.mkv",1,true) and paint:find("201 episodes",1,true) and paint:find("92%",1,true),"The prompt does not show its titles")
    assert(paint:find("Ignore · 30 s",1,true),"The prompt does not count down")
    assert(not bindings.DOWN and not bindings.ESC and not bindings.TAB,"The prompt took the keyboard")
    assert(bounds[5]=="rich-presence-pick" and math.abs(bounds[1]+bounds[3]-width)<=2 and bounds[2]<height*.1,"The pill is not at the top center")
    -- An update prompt needs an answer first. The other one comes back after it.
    list_prompt.offer({id="over",session=8,seconds=0,timing="threshold",proposal=proposal})
    assert(pick_ui.hidden and paint:find("Update",1,true),"Two prompts share one place")
    list_prompt.offer({})
    assert(pick_ui.open,"Closing the update prompt lost the other one")
    list_prompt.reset()
    assert(pick_ui.open and not pick_ui.hidden,"The waiting prompt did not come back")
    -- Changing between corners and the pill moves what is open, and a message still leaves it alone.
    shared.update(nil,{prompts="corners"})
    assert(pick_ui.open and bounds[2]>height*.1 and shared.message("Saved") and not pick_ui.hidden,"The prompt did not move to its corner")
    list_prompt.offer({id="side",session=8,seconds=0,timing="threshold",proposal=proposal,position="top-right"})
    assert(pick_ui.hidden,"Two prompts on one side cover each other")
    list_prompt.offer({}); list_prompt.reset()
    assert(not pick_ui.hidden,"The prompt did not come back to its corner")
    shared.update(nil,{prompts="pill"})
    assert(not pick_ui.hidden and bounds[5]=="rich-presence-pick" and not shared.message("Saved"),"The pill holds two things at once")
    -- A title that was picked before has no list yet. It arrives while the picker is open.
    picker.offer({})
    picker.offer(unsure("8-0",{manual=true,chosen=true,looking=true,candidates={}}))
    assert(paint:find("Looking for titles",1,true),"The picker did not say that it is looking")
    picker.offer(unsure("8-0b",{manual=true,chosen=true}))
    assert(paint:find("This one",1,true) and paint:find("Automatic",1,true),"The titles did not arrive in the open picker")
    picker.offer({})
    -- The number of titles follows their scores. The rest is one click away.
    local many={}
    for i=1,8 do many[i]={provider="tmdb-tv",kind="tv",id=i,name="Same "..i,year="201"..i,match=100,behind=i<=5 and i or 40} end
    local function shown() local n=0; for _,item in ipairs(pick_ui.hits) do if item.lines then n=n+1 end end; return n end
    local function flat() for _,item in ipairs(pick_ui.hits) do if item.lines then return item.flat==true end end end
    picker.offer(unsure("8-1",{candidates=many}))
    assert(shown()==5 and flat(),"Titles that came close are missing from the list")
    press("More")
    assert(shown()>5,"More did not show the other titles")
    picker.offer({})
    for i=1,8 do many[i].behind=i==1 and 0 or 50 end
    picker.offer(unsure("8-1",{candidates=many,options={view="grid"}}))
    assert(shown()==3 and not flat(),"The grid view did not show three titles")
    picker.offer({})
    picker.offer(unsure("8-1",{candidates=many,options={titles=5}}))
    assert(shown()==5,"The chosen number of titles was ignored")
    picker.offer({})
    picker.offer(unsure("8-1"))
    press("This one")
    local last=sent[#sent]
    assert(last.action=="pick_choose" and last.id=="8-1" and last.candidate.id==1 and last.reach=="series" and not pick_ui.open,"The picked title was not saved for the series")
    assert(picker.notice("Choice saved.") and paint:find("Saved: Gintama (2006)",1,true) and paint:find("Undo",1,true),"The saved choice cannot be undone")
    assert(not picker.notice("Choice saved."),"An older choice was announced twice")
    picker.offer(unsure("8-2"))
    press("Never this file"); last=sent[#sent]
    assert(last.candidate=="none" and last.reach=="file")
    picker.offer(unsure("8-3"))
    press("Never this series"); last=sent[#sent]
    assert(last.candidate=="none" and last.reach=="series")
    picker.offer(unsure("8-4"))
    press("Close"); last=sent[#sent]
    assert(last.action=="pick_dismiss" and not last.quiet and last.id=="8-4")
    picker.offer(unsure("8-5"))
    for _,item in ipairs(pick_ui.hits) do if item.key=="later" then item.fn(); break end end
    last=sent[#sent]
    assert(last.action=="pick_dismiss" and last.quiet and not pick_ui.open,"Ignore did not keep the series quiet")
    -- Searching: a new kind asks again, answers to an older search are dropped.
    picker.offer(unsure("8-6",{manual=true}))
    assert(bindings.DOWN and bindings.ESC and not paint:find("Ignore",1,true),"The picker opened by hand did not take the keys")
    press("None of these")
    assert(pick_ui.page=="Search")
    bindings.ENTER()
    last=sent[#sent]
    assert(last.action=="pick_search" and last.provider=="anilist" and last.query=="Gintama")
    local old=last.request
    press("Film"); last=sent[#sent]
    assert(last.provider=="tmdb-movie" and last.request~=old)
    picker.results({id=old,state="ready",results={titles[1]}})
    assert(paint:find("Searching",1,true),"An old answer replaced the current search")
    picker.results({id=last.request,state="ready",results={titles[2]}})
    press("This file"); press("This one"); last=sent[#sent]
    assert(last.action=="pick_choose" and last.candidate.provider=="tmdb-movie" and last.reach=="file")
    -- Small first, and gone with the file.
    picker.offer(unsure("8-7",{options={start="small",seconds=0}}))
    assert(paint:find("Is this Gintama (2006)?",1,true) and not paint:find("201 episodes",1,true),"The small prompt is not small")
    picker.offer(unsure("8-8",{manual=true}))
    assert(bindings.DOWN and paint:find("201 episodes",1,true),"The shortcut did not open the small prompt")
    picker.offer({})
    picker.offer(unsure("8-7",{options={start="small",seconds=0}}))
    press("Other")
    assert(paint:find("201 episodes",1,true) and not paint:find("Ignore ·",1,true),"The small prompt did not grow")
    local answers=#sent
    picker.offer({})
    assert(not pick_ui.open and #sent==answers,"A prompt that was withdrawn still answered")

    width,height=1280,720
    local closed_popup=false
    local popup_position="top-right"
    local compact=sheet({compact=true,sections={},animate=false,position=function() return popup_position end,
        rows=function() return {{id="update",label="Update AniList",run=function() end}} end,
        footer=function() return "Later · 30 s" end,refresh=function() end,
        closed=function() closed_popup=true end})
    compact.show("AniList update")
    assert(bounds[1]>width*.65 and bounds[3]<width and bounds[2]<height*.15)
    assert(bounds[5]=="rich-presence-ask" and not bindings.DOWN and not bindings.ENTER)
    popup_position="center"
    compact.draw()
    assert(math.abs(bounds[1]+bounds[3]-width)<=2 and math.abs(bounds[2]+bounds[4]-height)<=2)
    local close
    for _,item in ipairs(compact.hits) do if item.key=="close" then close=item end end
    assert(close and paint:find("Later · 30 s",1,true))
    x,y=(close.x+4)*height/paint_height,(close.y+4)*height/paint_height
    mouse_bindings[3][3]()
    mouse_bindings[3][4]()
    assert(closed_popup and not compact.open and not mouse_enabled)
    -- Keyboard: read-only rows and labels are skipped, and help follows focus.
    width,height=1280,720
    local kinds={{heading=true,label="Status",disabled=true},{id="state",label="Discord   Connected",status="ok",disabled=true},
        {id="go",label="Open a page",run=function() end,opens=true,tip="Opens another page."},
        {id="info",label="Value   Fixed",disabled=true},
        {id="act",label="Do it now",run=function() end,tip="Runs at once."}}
    local keyboard_closed=0
    local nav=sheet({sections={"Alpha","Beta"},animate=false,rows=function() return kinds end,refresh=function() end,
        closed=function() keyboard_closed=keyboard_closed+1 end})
    nav.show("Alpha")
    assert(nav.memory.Alpha.focus==3,"The page did not open on its first usable row")
    local found={}
    for _,hit in ipairs(nav.hits) do found[hit.key]=hit end
    assert(found["row:go"].icon=="right" and not found["row:go"].action,"A page row lost its chevron")
    assert(found["row:act"].action and not found["row:act"].icon,"An action row looked like navigation")
    assert(found["row:state"].status=="ok" and found["row:state"].disabled,"A status row lost its state")
    bindings.DOWN()
    assert(nav.memory.Alpha.focus==5,"Focus stopped on a read-only row")
    timers[#timers].fn()
    assert(paint:find("Runs at once.",1,true),"Keyboard focus did not show the row's help")
    bindings.LEFT()
    assert(nav.page=="Menu" and nav.open,"Left did not go back to the first page")
    bindings.ESC()
    assert(not nav.open and keyboard_closed==1,"Esc on the first page did not close the panel")
    -- Below the last usable row, Down scrolls so long read-only lists can still be read.
    for i=6,60 do kinds[i]={id="ro"..i,label="Value "..i.."   "..i,disabled=true} end
    nav.show("Alpha")
    bindings.END()
    local top=nav.memory.Alpha.offset or 0
    bindings.DOWN()
    assert((nav.memory.Alpha.offset or 0)>top and nav.memory.Alpha.focus==5,"Down did not scroll past the last usable row")
    nav.close()
    for i=60,6,-1 do kinds[i]=nil end
    -- The ask prompt keeps the arrow keys for mpv until Tab.
    local ask_closed=0
    local prompt=sheet({sections={},animate=false,compact=true,rows=function() return kinds end,refresh=function() end,
        closed=function() ask_closed=ask_closed+1 end,footer=function() return "Later" end,position=function() return "top-right" end})
    prompt.show("Results")
    assert(not bindings.DOWN and bindings.TAB and paint:find("Tab for keys",1,true),"The ask prompt took the arrow keys")
    bindings.TAB()
    assert(bindings.DOWN and bindings.ENTER and not paint:find("Tab for keys",1,true),"Tab did not give the prompt the keys")
    prompt.close()
    -- Outside Windows the panel images go to private files made by os.tmpname, not guessable /tmp names.
    local made,real_config,real_tmpname=0,package.config,os.tmpname
    package.config="/"..real_config:sub(2)
    os.tmpname=function() made=made+1; return "/tmp/lua_private"..made end
    mp.register_event=function() end
    mp.add_hook=function() end
    local image_ready
    mp.get_script_name=function() return "tests" end
    mp.msg={verbose=function() end}
    mp.register_script_message=function(name,fn) if name=="panel-image" then image_ready=fn end end
    local loaded,failure=pcall(function()
        dofile(modules.."/panel_media.lua")({},modules,{join_path=function(a,b) return a.."/"..b end})
    end)
    package.config,os.tmpname=real_config,real_tmpname
    assert(loaded,failure)
    assert(made==3,"Panel images on Linux used a guessable temp file name")
    -- Covers in My list: only from the two list sites, once each, the top one first, and gone with the panel.
    local jobs,placed,real_commandv={},{},mp.commandv
    mp.commandv=function(name,id,...)
        if name=="script-message-to" then
            local _,_,mode,file,url=...
            jobs[#jobs+1]={mode=mode,file=file,url=url}
        else placed[id]=name=="overlay-add" and {...} or nil end
        return true
    end
    os.tmpname=function() return real_tmpname() end
    local media={}
    package.config="/"..real_config:sub(2)
    dofile(modules.."/panel_media.lua")(media,modules,{join_path=function(a,b) return a.."/"..b end})
    package.config=real_config
    do  -- A saved screenshot has no glass in it, and its key still does what it did before.
        local film,space={dw=1920,dh=800},{w=960,h=540,ml=0,mr=0,mt=70,mb=70}
        local keys={{key="s",cmd="screenshot",priority=0},{key="S",cmd="screenshot video",priority=0},
            {key="S",cmd="script-message-to aura screenshot video",priority=3},{key="Ctrl+s",cmd="screenshot window",priority=0},
            {key="Alt+s",cmd="screenshot each-frame",priority=0},{key="x",cmd="screenshot",priority=-1},{key="q",cmd="quit",priority=0}}
        local answers={["osd-dimensions"]=space,["video-out-params"]=film,["current-vo"]="gpu-next",["current-tracks/video"]={},["input-bindings"]=keys}
        local sent,later={},{}
        local old={get=mp.get_property_native,set=mp.set_property_native,command=mp.command,commandv=mp.commandv,after=mp.add_timeout}
        mp.get_property_native=function(name) return answers[name] end
        mp.set_property_native=function() end
        mp.command=function(text) sent[#sent+1]=text end
        mp.commandv=function(...) sent[#sent+1]=table.concat({...}," "); return true end
        mp.add_timeout=function(_,fn) later[#later+1]=fn; return {kill=function() end} end
        local shown,kept_ready,told={},image_ready,nil
        local changed,observe={},mp.observe_property
        mp.observe_property=function(name,_,fn) changed[name]=fn end
        mp.register_event=function(_,fn) told=fn end
        mp.unregister_event=function(fn) if told==fn then told=nil end end
        mp.enable_messages=function() end
        package.config="/"..real_config:sub(2)
        dofile(modules.."/panel_media.lua")(shown,modules,{join_path=function(a,b) return a.."/"..b end})
        package.config,image_ready=real_config,kept_ready
        mp.observe_property=observe
        local function glass() sent={}; shown.backdrop({20,90,300,400},18,true,24,"frosted",1); shown.glass(); return table.concat(sent," ") end
        local function size(text) return text:match("rp_film_w=(%d+)"),text:match("rp_film_h=(%d+)") end
        local w,h=size(glass())
        assert(w=="1920" and h=="800","The glass does not know the size of a screenshot")
        space.w,space.h,space.mt,space.mb=1920,1080,140,140
        w,h=size(glass())
        assert(w=="0" and h=="0","The glass is off while the window shows the film at its own size")
        local found=shown.screenshot_keys()
        assert(found.s and found.S and not found["Ctrl+s"] and not found["Alt+s"] and not found.x and not found.q,"The wrong keys count as screenshots")
        sent,later={},{}
        found.S()
        w=size(sent[1])
        assert(w=="1920" and #sent==1,"The glass stayed for the screenshot, or it was taken too early")
        table.remove(later)()
        assert(sent[2]=="script-message-to aura screenshot video","The key lost what it did before")
        told({text="Something else"})
        assert(#sent==2,"The glass came back before the screenshot was taken")
        told({text="Screenshot: 'a.png'"})
        assert(size(sent[3])=="0" and not told,"The glass did not come back")
        -- Without a word from mpv it comes back by itself.
        later={}
        found.s(); table.remove(later)(); table.remove(later)()
        assert(#sent==6 and size(sent[6])=="0" and not told,"The glass stayed away")
        -- A profile for the next film sets the shaders without the glass: it comes back. Between two films it waits.
        answers["glsl-shaders"]={"/a.glsl"}; sent,later={},{}
        changed["glsl-shaders"](nil,answers["glsl-shaders"])
        table.remove(later)()
        assert(#sent==1 and sent[1]:find("glsl%-shaders append .*panel%-frost%.glsl"),"The glass did not come back after a profile took it")
        answers["glsl-shaders"]={"/a.glsl",sent[1]:match("append (.+)$")}
        changed["glsl-shaders"](nil,answers["glsl-shaders"])
        assert(#sent==1 and #later==0,"The glass was added twice")
        changed["current-tracks/video"](nil,{}); changed["current-tracks/video"](nil,nil)
        assert(shown.blur_works(),"The glass went away between two films")
        table.remove(later)()
        assert(not shown.blur_works(),"The glass stayed without a picture")
        mp.get_property_native,mp.set_property_native,mp.command,mp.commandv,mp.add_timeout=old.get,old.set,old.command,old.commandv,old.after
    end
    local function cover(url,x,y,more)
        local item={url=url,x=x,y=y,w=40,h=60,scale=1,zoom=3,move_x=0,move_y=0}
        for key,value in pairs(more or {}) do item[key]=value end
        return item
    end
    local list={cover("https://evil.example/a.jpg",0,0)}
    for i=1,5 do list[#list+1]=cover("https://s4.anilist.co/"..i..".jpg",i%2*50,math.floor(i/2)*70) end
    media.covers.show(list)
    assert(#jobs==5 and jobs[1].mode=="poster" and jobs[1].url=="https://s4.anilist.co/5.jpg" and jobs[5].url=="https://s4.anilist.co/1.jpg",
        "Covers loaded from another site or in the wrong order")
    local queued,plain_timeout={},mp.add_timeout
    mp.add_timeout=function(_,fn) queued[#queued+1]=fn; return {kill=function() end} end
    for i,job in ipairs(jobs) do
        local number=tonumber(job.url:match("(%d)%.jpg"))
        local file=assert(io.open(job.file,"wb")); file:write(string.char(number):rep(160*240*4)); file:close()
        image_ready(job.url,job.file,i==2 and "no" or "yes")
    end
    image_ready("https://s4.anilist.co/4.jpg",jobs[2].file,"yes")
    clock=clock+1
    while #queued>0 do table.remove(queued)() end
    -- All five are one picture, which is cut when a part of the page is out of view.
    local function picture()
        local id,command=next(placed)
        assert(id and not next(placed,id),"Covers of one size were not joined")
        local result={x=tonumber(command[1]),y=tonumber(command[2]),offset=tonumber(command[4]),wide=tonumber(command[6]),
            lines=tonumber(command[7]),w=tonumber(command[9]),h=tonumber(command[10])}
        local file=assert(io.open(command[3],"rb")); result.pixels=file:read("*a"); file:close()
        return result
    end
    local page=picture()
    -- Pages are 4 source pixels for every pixel: covers start at 0 and 50, and every 70 below each other.
    assert(page.x==0 and page.y==0 and page.wide==384 and page.lines==800 and page.w==96 and page.h==200,"The joined covers had the wrong size")
    local function pixel(x,y) return page.pixels:byte((y*page.wide+x)*4+1) end
    assert(pixel(0,0)==0 and pixel(200,0)==1 and pixel(0,280)==2 and pixel(359,519)==3 and pixel(10,799)==0 and pixel(200,560)==5
        and pixel(180,300)==0 and pixel(10,530)==0,"One failed cover changed the others")
    -- Scrolled by 35: the same picture, 35 lines further down, and nothing new is made.
    for _,item in ipairs(list) do item.move_y=-25; item.clip={top=10,bottom=110} end
    media.covers.show(list)
    page=picture()
    assert(page.y==10 and page.h==100 and page.offset==35*4*384*4 and page.lines==400,"Scrolling did not show the right part of the covers")
    for _,item in ipairs(list) do item.move_y=0; item.clip=nil end
    mp.add_timeout=plain_timeout
    media.covers.show(list)
    assert(#jobs==5,"A cover was loaded twice")
    -- The accent takes the color of a cover that was loaded anyway, and loads another one only for its color.
    local later={}
    local real_timeout,redrawn=mp.add_timeout,0
    mp.add_timeout=function(_,fn) later[#later+1]=fn; return {kill=function() end} end
    media.redraw=function() redrawn=redrawn+1 end
    image_ready("https://s4.anilist.co/1.jpg",jobs[5].file,"yes")
    assert(media.cover_colour("https://evil.example:80x/a")==nil and media.cover_colour("file.jpg")==nil)
    local art="https://image.example/art.jpg"
    assert(media.cover_colour(art)==nil and #later==1)
    media.cover_colour(art); later[1]()
    assert(#jobs==6 and #later==1 and jobs[6].url==art,"The color of a cover was asked for more than once")
    image_ready(art,jobs[6].file,"yes","3060F0")
    assert(media.cover_colour(art)=="3060F0" and redrawn==1)
    assert(media.cover_colour("https://image.example/next.jpg")=="3060F0","The last color was dropped before the next one was known")
    later[2]()
    image_ready("https://image.example/next.jpg",jobs[7].file,"yes","")
    assert(media.cover_colour("https://image.example/next.jpg")==nil,"A gray cover kept the color of the one before")
    os.remove(jobs[7].file)
    mp.add_timeout=real_timeout
    media.covers.show({})
    assert(not next(placed),"Covers stayed after the panel closed")
    mp.commandv,os.tmpname=real_commandv,real_tmpname
end
local ok,err=pcall(verify)
mp=original
if not ok then mp.msg.error(err) end
mp.add_timeout(.15,function() quit("quit",ok and "0" or "1") end)
