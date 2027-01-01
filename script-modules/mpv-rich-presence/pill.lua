-- SPDX-License-Identifier: AGPL-3.0-or-later
-- Decides which prompt is on screen. By default all of them share one pill that grows into whatever has
-- something to ask. With corners chosen, prompts on the same side of the window take turns.
return function(make_sheet, options)
    local M={}
    local theme,look,around={},{},{}
    local places={}
    local layer=0
    local regroup

    -- The saved look of the panel. It comes with each offer and snapshot, since the panel may never have been open.
    function M.update(new_theme,new_look,new_around)
        local shared=M.shared()
        if type(new_theme)=="table" then theme=new_theme end
        if type(new_look)=="table" then look=new_look end
        if type(new_around)=="table" then around=new_around end
        if shared~=M.shared() then regroup() end
    end
    -- For a colour that changes while something is on screen.
    function M.repaint()
        for _,list in pairs(places) do
            local top=list[#list]
            if top then top.ui.repaint() end
        end
    end
    function M.redraw()
        for _,list in pairs(places) do
            local top=list[#list]
            if top and top.ui.open then top.ui.draw() end
        end
    end
    function M.look() return look end
    function M.shared() return look.prompts~="corners" end
    local message
    -- Two tall prompts on one side would cover each other in a small window. A short message fits beside a prompt in the other corner.
    local function place_of(view)
        if M.shared() then return "pill" end
        local corner=view.position()
        local side=corner:match("left$") or corner:match("right$") or "center"
        local top=places[side] and places[side][#places[side]]
        if view==message and top~=message and not (top and top.position()==corner) then return "message" end
        return side
    end

    -- Level says who wins when two want the same place. Position is the corner this prompt has of its own.
    function M.sheet(model,level,position)
        local view={level=level,small=model.small,page="Menu"}
        layer=layer+10
        local closed=model.closed
        for key,value in pairs({over=options.link and options.link.over,compact=true,sections={},layer=layer,scale=options.menu_scale,
            animate=options.menu_animations,covers=options.covers and {show=function(list) options.covers.show(list,model.name) end},
            blur_works=options.blur_works,glass=options.glass,screenshot_keys=options.screenshot_keys,pace=options.pace,moved=function() if options.link then options.link.moved() end end,
        raised=function() return options.link and options.link.layer() or 0 end,
            theme=function() return options.panel_theme and options.panel_theme(theme,look,around) end,
            motion=function() return options.motion_of and options.motion_of(look) end,
            avoid=function() return options.panel_bounds and options.panel_bounds() end,
            place=function() return M.shared() and {x=look.pill_x,y=look.pill_y,remember=look.remember,lock_place=look.lock_place or look.lock_all} or {lock_place=true} end,
            save_place=function(values)
                look.pill_x,look.pill_y=values.x,values.y
                if options.save_look then options.save_look({pill_x=values.x,pill_y=values.y}) end
            end,
            backdrop=options.backdrop and function(bounds,radius,enabled,strength,method,shadow,slot,owner,depth)
                options.backdrop(bounds,radius,enabled,strength,method,shadow,slot or model.name=="pick" and "pick" or "pill",owner or view,depth)
            end,
            refresh=function() view.ui.draw() end}) do
            if model[key]==nil then model[key]=value end
        end
        model.position=function() return M.shared() and (look.pill_place or "top-center") or position() end
        model.closed=function(place)
            local list=places[view.key] or {}
            local on_top=list[#list]==view
            for i=#list,1,-1 do if list[i]==view then table.remove(list,i) end end
            if closed then closed() end
            -- Whoever waited comes back out of the place this one had.
            local waiting=list[#list]
            if not on_top or not waiting then return false end
            waiting.ui.show(not waiting.ui.open and waiting.page or nil,place)
            return true
        end
        view.ui=make_sheet(model)
        view.position=position
        -- Gives the glass back once whoever took the place has theirs.
        view.release=function() if model.backdrop then model.backdrop() end end
        return view
    end

    function M.show(view,page)
        if view~=message and message.key=="message" and message.ui.open and message.position()==view.position() then message.ui.close() end
        view.key,view.page=place_of(view),page
        local list=places[view.key] or {}
        places[view.key]=list
        for i=#list,1,-1 do if list[i]==view then table.remove(list,i) end end
        local top=list[#list]
        if top and view.level<top.level then
            local i=1
            while list[i].level<=view.level do i=i+1 end
            table.insert(list,i,view)
            return
        end
        list[#list+1]=view
        view.ui.show(page,top and top.ui.vanish())
        if top then top.release() end
    end
    -- Switching between the pill and corners while prompts are open puts each into its new place.
    regroup=function()
        local views={}
        for _,list in pairs(places) do for _,view in ipairs(list) do views[#views+1]=view end end
        table.sort(views,function(a,b) return a.level<b.level end)
        places={}
        for _,view in ipairs(views) do
            view.key=place_of(view)
            local list=places[view.key] or {}
            places[view.key]=list
            local under=list[#list]
            if under and under.ui.open then under.ui.vanish(); under.release() end
            list[#list+1]=view
        end
        for _,list in pairs(places) do
            local top=list[#list]
            if not top.ui.open then top.ui.show(top.page) elseif top.ui.hidden then top.ui.show() else top.ui.draw() end
        end
    end
    function M.close(view)
        if view.ui.open then view.ui.close(); return end
        local list=places[view.key] or {}
        for i=#list,1,-1 do if list[i]==view then table.remove(list,i) end end
    end
    -- Covers of the panel are drawn above everything, so it has to know what lies over it.
    function M.bounds()
        for _,list in pairs(places) do
            local bounds=list[#list] and list[#list].ui.bounds()
            if bounds then return bounds end
        end
    end

    -- Every one of them, in window pixels.
    function M.boxes()
        local all={}
        for _,list in pairs(places) do all[#all+1]=list[#list] and list[#list].ui.box() end
        return all
    end

    -- Short messages. They step in for a prompt that is still small, and leave a grown one alone.
    local timer
    local said={}
    local function stay()
        if timer then timer:kill() end
        timer=mp.add_timeout(said.actions and 8 or 4,function() timer=nil; M.close(message) end)
    end
    message=M.sheet({name="message",quiet=true,
        rows=function() return {} end,
        small=function()
            return {text=said.text or "",glyph=said.glyph or "share",run=function() M.close(message) end,
                actions=said.actions}
        end,
        entered=function() if timer then stay() end end,
        closed=function() if timer then timer:kill(); timer=nil end end},1,function() return "top-right" end)
    -- With an action, or a few of them in a list. The first is the main one.
    function M.message(text,action,glyph)
        local w,h=mp.get_osd_size()
        if not w or w<=0 or h<=0 then return false end
        local list=places[place_of(message)] or {}
        local top=list[#list]
        if top and top~=message and not (top.small and top.small()) then return false end
        local actions={}
        for i,one in ipairs(action and (action[1] and action or {action}) or {}) do
            actions[i]={label=one.label,tip=one.tip,primary=i==1,run=function() M.close(message); one.run() end}
        end
        said={text=text,actions=actions[1] and actions or nil,glyph=glyph}
        if top==message and message.ui.open then message.ui.draw()
        else
            message.level=top and top.level or 1
            M.show(message,"Message")
        end
        stay()
        return true
    end
    M.message_ui=message.ui
    return M
end
