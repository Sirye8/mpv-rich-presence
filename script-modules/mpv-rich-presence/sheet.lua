-- SPDX-License-Identifier: AGPL-3.0-or-later
local assdraw = require("mp.assdraw")
local ok_input, input = pcall(require, "mp.input")
local here = debug.getinfo(1,"S").source:match("^@(.*[/\\])") or ""
local D = dofile(here.."draw.lua")
local make_motion = dofile(here.."motion.lua")
local make_morph = dofile(here.."morph.lua")
local make_frame = dofile(here.."frame.lua")
local make_typing = dofile(here.."typing.lua")
local default_theme,utf8_char,escape,advance,measure,display,fit=D.theme,D.char,D.escape,D.advance,D.measure,D.display,D.fit
local box,badge,icons,glyphs,label,middle=D.box,D.badge,D.icons,D.glyphs,D.label,D.middle
local bold_scale=D.bold_scale

-- The panel is drawn in five layers. Those of the same size are shown as one picture.
local layers={"shell","body","glow","popup","hint"}
-- mpv loads every font in the user's folder again for each new picture, which takes up to a tenth of a second.
-- So a picture is never thrown away: it is emptied, and whoever needs one next takes it from here.
local spare,warm={}

return function(model)
    local theme=default_theme
    -- Prompts share the screen with the panel, so each has its own keys, mouse area and layers.
    local name = model.name or model.compact and "ask" or "sheet"
    local mouse_section = "rich-presence-"..(model.compact and name or "panel")
    local ui = {open=false, page="Menu", memory={}, stack={}, hits={}}
    local overlays, frames, layout, refresh_timer, toast_timer, hover_timer, animation_timer = {},{}
    local dropdown_timer, pointer_action, focus_timer
    local slider_drag -- the score slider that is being dragged
    local last_terminal
    local keys, editing, pressed, hovered, tooltip, drag, dropdown = {}
    local carry -- something being dragged to another place on the page
    local seats={} -- the springs of things that can be dragged
    local stop_edit,controls
    local scale = 1
    local last_tick, starting, marquee, leaning
    local stale, body_state, fixed_state, fixed_text = true
    -- Every row keeps its drawing until something in it changes. Scrolling only moves these.
    local generation = 0
    local touched = {}  -- things the pointer has been on, whose springs may still be moving
    local pointer_x,pointer_y = 0,0
    local motion = make_motion(function()
        if model.animate==false then return {style="off"} end
        return model.motion and model.motion() or {}
    end)

    local typing = make_typing(D,motion)
    local shots_timer

    local frame = make_frame(model)
    local function ask(name,default)
        if not model.pace then return mp.get_property_native(name,default) end
        local value=model.pace.get(name)
        if value==nil then return default end
        return value
    end
    function ui.size()
        local d=model.pace and model.pace.get("osd-dimensions")
        if d and d.w then return d.w,d.h end
        return mp.get_osd_size()
    end
    function ui.resized(name,value)
        if model.pace and value~=nil then model.pace.set(name,value) end
        ui.draw()
    end

    local function dimensions()
        local w,h = ui.size()
        if not w or w<=0 or not h or h<=0 then return end
        -- Follow mpv's own OSD: scale with the window, or with the display's DPI scale when
        -- osd-scale-by-window is off.
        local base = ask("osd-scale-by-window",true)==false
            and (tonumber(ask("display-hidpi-scale",1)) or 1) or h/740
        -- With the look of mpv-aura-osd everything is as large as there.
        ui.dress()
        base = theme.twin and theme.scale or math.max(.76, math.min(base, 2.4))
        if ui.turned then
            -- The other look can have another size in this window.
            ui.turned=nil
            motion.set("grow",(ui.base or base)/base); motion.to("grow",1,"morph",.001)
        end
        ui.base=base
        local factor = base * motion.get("grow",1) * (model.scale or 1) * frame.zoom()
        factor = math.min(factor, w/300, h/380)
        return w/factor,h/factor,factor
    end

    -- Sizes of one density. The prompt is always small.
    local function plain_metrics()
        if model.compact then return {step=29,gap=7,head=20,chip=27,tile=42,card=112,line=58,top=42,radius=12,edge=model.width and 12 or 8,shell=18} end
        if model.density and model.density()=="compact" then
            return {step=31,gap=7,head=22,chip=26,tile=42,top=44,radius=12,edge=9,shell=18}
        end
        return {step=38,gap=9,head=25,chip=31,tile=50,top=52,radius=15,edge=12,shell=22}
    end

    -- Another look can bring its own corners. What is inside gets smaller ones.
    local function metrics(theme)
        local m=plain_metrics()
        if theme.twin then
            local s,small=theme.sizes,model.compact or model.density and model.density()=="compact"
            m.step,m.head=small and math.min(m.step,s.row) or s.row,small and math.min(m.head,s.heading) or s.heading
            m.top,m.edge,m.gap=model.compact and m.top or s.head+s.pad,s.pad,9
            m.shell,m.radius,m.indent=s.panel_radius,s.row_radius,12
            return m
        end
        if theme.radius then m.shell,m.radius=theme.radius,math.min(m.radius,theme.radius*.7) end
        return m
    end

    -- The look on the screen. A change of it, and of the density, the zoom or the size of the card, moves there from
    -- what is shown at that moment. What has no way in between changes while it can't be seen: the font and the whole
    -- kind of look while the words are faded out, and another blur while the panel is dense.
    local look,worn=make_morph(motion.advance),{}
    function ui.undress() look.forget(); worn={} end
    function ui.dress()
        local goal=model.theme and model.theme() or default_theme
        local pull=motion.spring("morph")
        local density,zoom=model.density and model.density() or "",frame.wanted_zoom()
        local card=model.card_scale and model.card_scale() or 1
        local seed
        local function wear() worn.font,worn.method,worn.blur,worn.strength=goal.font,goal.method,goal.blur,goal.strength end
        local function bring(key,to,from) if not motion.has(key) then motion.set(key,from) end; motion.to(key,to,"fade",.01) end
        local function gone()
            if motion.target("words",1)~=0 then bring("words",0,1) end
            return motion.get("words",1)<=.12
        end
        if not worn.goal or not layout or not pull then
            if worn.goal and worn.goal~=goal then ui.again=true end
            wear(); pull=nil
            motion.clear("words"); motion.clear("veil"); motion.clear("grow")
        elseif (worn.goal.twin or false)~=(goal.twin or false) then
            if gone() then
                local was=look.value().theme
                if goal.twin then
                    local color=was.black
                    local parts={tonumber(color:sub(1,2),16),tonumber(color:sub(3,4),16),tonumber(color:sub(5,6),16)}
                    seed={theme={glass={top_parts=parts,bottom_parts=parts,flat_parts=parts,flat=color,
                        body_top=was.opacity,body_bottom=was.opacity,dense=was.opacity,menu=0},strength={soft=was.blur and 1 or 0}}}
                else
                    local glass=was.glass
                    seed={theme={black=glass.flat,opacity=1-(1-(glass.body_top+glass.body_bottom)/2)*(1-glass.menu)}}
                end
                wear(); ui.turned,ui.again=true,true
                bring("words",1,0)
            else goal=worn.goal end
        else
            if goal.font~=worn.font then
                if gone() then worn.font,ui.again=goal.font,true end
            elseif motion.target("words",1)~=1 then bring("words",1,0) end
            if goal.twin then worn.method,worn.blur=goal.method,goal.blur
            elseif goal.method~=worn.method or goal.blur~=worn.blur then
                if motion.target("veil")~=1 then bring("veil",1,0) end
                if motion.get("veil")>=.9 then worn.method,worn.blur,ui.again=goal.method,goal.blur,true end
            elseif motion.target("veil")~=0 then bring("veil",0,0) end
            if goal.method==worn.method then worn.strength=goal.strength end
        end
        if goal~=worn.goal or density~=worn.density or zoom~=worn.zoom or card~=worn.card or not pull then
            -- Another window size is followed at once, and only that.
            local sized=worn.goal and worn.goal.sized==goal.sized and worn.goal.scale~=goal.scale
            look.aim({theme=goal,m=metrics(goal),zoom=zoom,card=card},pull,seed,
                function(name) return sized and (name=="theme.scale" or name=="theme.strength.scale") end)
            worn.goal,worn.density,worn.zoom,worn.card=goal,density,zoom,card
        end
        local now=look.value()
        theme,ui.card_scale,frame.shown=now.theme,now.card,now.zoom
        local veil=motion.get("veil")
        if look.moving() or veil>0 or worn.font~=goal.font or worn.method~=goal.method or worn.blur~=goal.blur then
            local own={}
            for key,value in pairs(theme) do own[key]=value end
            theme=own
            theme.font,theme.method,theme.blur=worn.font,worn.method,worn.blur
            if theme.twin then theme.blur=theme.strength.soft>.002
            else
                if worn.method~=goal.method then theme.strength=worn.strength end
                theme.opacity=theme.opacity+(math.max(theme.opacity,.97)-theme.opacity)*veil
            end
            if theme.blur~=ui.blurred then ui.again=true end
        elseif theme.blur~=ui.blurred then ui.again=true end
        D.update_font(theme.font,theme.twin and theme.sizes or nil)
        if motion.any() or look.moving() then ui.wake() end
    end
    -- Moves the look by the time that passed, and lays everything out again when a size moved.
    local function morph(dt)
        if motion.active("grow") then ui.again=true end
        if not look.moving() then return end
        local pull,damping=motion.spring("morph")
        if not pull then worn.goal=nil; ui.again=true; return end
        local _,sizes=look.step(dt,pull,damping,function(name)
            return name:find("^m%.") or name:find("^theme%.sizes") or name=="theme.scale" or name=="zoom" or name=="card"
        end)
        stale=true
        if sizes then ui.again=true end
        -- What is under the pointer can be something else now.
        if not look.moving() then ui.settling,ui.again=true,true end
    end

    local function columns(w,h)
        local margins = ask("user-data/osc/margins",{})
        local min_left,max_right = 12+w*(margins.l or 0),w-12-w*(margins.r or 0)
        local min_top = math.max(model.compact and model.name and (theme.twin and 18 or 14) or 48,12+h*(margins.t or 0))
        local max_bottom = math.min(h*.86,h-12-h*(margins.b or 0))
        local place=frame.place()
        local width = math.min(max_right-min_left,model.width and model.width() or model.sizable and frame.width(place,h) or model.compact and 360 or 430)
        local position = model.position and model.position() or "top-left"
        local left = min_left
        if place.x or place.y then
            local room=frame.room(w,h,margins,min_top)
            local moved=frame.across(place,room,width)
            if moved then
                local side=place.x<=0 and "left" or place.x>=1000 and "right" or "center"
                return moved,moved+width,(place.y or 0)>=1000 and "bottom-"..side or "top-"..side,min_top,room.bottom,place,room
            end
        end
        if position:match("%-right$") then left=max_right-width
        elseif position=="center" or position:match("%-center$") then left=(min_left+max_right-width)/2 end
        -- A prompt steps aside for the open panel when there is room next to it.
        local other=model.avoid and model.avoid()
        if other and left<other.right+12 and left+width>other.left-12 then
            if other.right+12+width<=max_right then left=other.right+12
            elseif other.left-12-width>=min_left then left=other.left-12-width end
        end
        return left,left+width,position,min_top,max_bottom,place,frame.room(w,h,margins,min_top)
    end

    -- A page can be shown under another name while its key stays the same.
    local function named(page) return model.page_name and model.page_name(page) or page end
    -- How many covers fit side by side in the cover grid, or nil without a window.
    function ui.tile_columns()
        local w,h = dimensions()
        if not w then return end
        local left,right = columns(w,h)
        return math.max(3,math.min(8,math.floor((right-left-2*metrics(theme).edge+8)/88)))
    end
    function ui.text_columns(size)
        local w,h = dimensions()
        if not w then return 72 end
        local left,right = columns(w,h)
        return math.max(3,math.floor((right-left-2*metrics(theme).edge-16)/((size or 15)*.44)))
    end

    -- Where the parts of a row with several controls go, and how tall they are together.
    local function cell_layout(row,width,available,m)
        local places={}
        if row.tiles then
            local w=math.floor(math.min((width-8*(row.tiles-1))/row.tiles,(available-38)/1.5))
            for i=1,#row.cells do places[i]={x=(i-1)*(w+8),y=0,w=w,h=w*1.5+34} end
            return w*1.5+40,places
        end
        if row.cards then
            local across=(row.list or width<430) and 1 or 2
            local tall,gap=row.list and m.line or m.card,row.list and 6 or 8
            local w=(width-8*(across-1))/across
            for i=1,#row.cells do
                places[i]={x=((i-1)%across)*(w+8),y=math.floor((i-1)/across)*(tall+gap),w=w,h=tall}
            end
            return math.ceil(#row.cells/across)*(tall+gap)-gap,places
        end
        if row.quick then
            -- Small tiles take one part of the width, medium ones two, large ones half of it.
            local all=width<330 and 4 or 6
            local used,y,line=0,0,{}
            local function finish(full)
                -- A line that is not full stretches, so there are no holes. The last one stays as it is.
                local x,part=0,(width+8)/(full and used or all)
                for _,entry in ipairs(line) do
                    places[entry[1]]={x=x,y=y,w=entry[2]*part-8,h=m.tile}
                    x=x+entry[2]*part
                end
            end
            for i,cell in ipairs(row.cells) do
                local span=cell.size=="small" and 1 or cell.size=="large" and all/2 or 2
                if used+span>all then finish(true); used,y,line=0,y+m.tile+8,{} end
                line[#line+1]={i,span}
                used=used+span
            end
            finish(false)
            return y+m.tile,places
        end
        local lines={{used=0}}
        for i,cell in ipairs(row.cells) do
            local w=math.min(width,measure(cell.label,13,true)+(cell.dropdown and 38 or 24))
            local line=lines[#lines]
            if #line>0 and line.used+6+w>width then line={used=0}; lines[#lines+1]=line end
            line.used=line.used+w+(#line>0 and 6 or 0)
            line[#line+1]={i,w}
        end
        for n,line in ipairs(lines) do
            local x,extra=0,math.max(0,(width-line.used)/#line)
            for _,part in ipairs(line) do
                places[part[1]]={x=x,y=(n-1)*(m.chip+6),w=part[2]+extra,h=m.chip}
                x=x+part[2]+extra+6
            end
        end
        return #lines*(m.chip+6)-6,places
    end

    -- A few short choices are shown side by side. Returns their widths, and whether they need their own line.
    local function segments(row,width)
        local options=row.options
        if not options or #options<2 or #options>5 or row.disabled then return end
        local list,total={},6
        for i,option in ipairs(options) do
            list[i]=measure(option.label,13,true)+20
            total=total+list[i]
        end
        local caption=measure(row.label:match("^(.-)   ") or row.label,15)+34
        if caption+total<=width then return list,total,false end
        if total<=width-20 then return list,width-20,true end
    end

    -- Images are separate overlays, so they have to go by themselves when the panel does.
    local function hide_images()
        if model.avatar then model.avatar() end
        if model.card_images then model.card_images.show() end
        if model.covers then model.covers.show({}) end
    end

    -- Hands a picture to mpv without waiting for it. Waiting costs a whole video frame.
    local sending,newest,late=0,0
    local function taken()
        sending=sending-1
        if sending<=newest and late then local go_on=late; late=nil; go_on() end
    end
    local function update(overlay)
        if not overlay.id or not mp.command_native_async then overlay:update(); return end
        sending=sending+1
        mp.command_native_async({name="osd-overlay",id=overlay.id,format=overlay.format,data=overlay.data,
            res_x=math.floor(overlay.res_x),res_y=math.floor(overlay.res_y),z=overlay.z or 0},taken)
        return true
    end
    local function show_layers()
        local groups,sent={},false
        for i,name in ipairs(layers) do
            local frame,last=frames[name],groups[#groups]
            if frame and frame.text~="" then
                if last and last.w==frame.w and last.h==frame.h then last[#last+1]=frame.text
                else groups[#groups+1]={w=frame.w,h=frame.h,z=i+(model.compact and (model.layer or 10) or 0)+(model.raised and model.raised() or 0),frame.text} end
            end
        end
        if model.glass and mp.command_native_async then
            sending=sending+1
            if model.glass(taken) then sent=true else sending=sending-1 end
        end
        -- From the top down, so that a layer that moves to another picture is never missing in between.
        for i=#groups,1,-1 do
            local group,overlay=groups[i],overlays[i]
            if not overlay then
                overlay=table.remove(spare) or mp.create_osd_overlay("ass-events")
                overlays[i]=overlay
            end
            local text=table.concat(group,"\n")
            if overlay.data~=text or overlay.res_x~=group.w or overlay.res_y~=group.h or overlay.z~=group.z then
                overlay.res_x,overlay.res_y,overlay.data,overlay.z=group.w,group.h,text,group.z
                sent=update(overlay) or sent
            end
        end
        for i=#overlays,#groups+1,-1 do
            local overlay=overlays[i]
            overlay.data,overlays[i]="",nil
            sent=update(overlay) or sent
            spare[#spare+1]=overlay
        end
        -- mpv is asked once to show all of it.
        if sent and model.pace and model.pace.nudge then model.pace.nudge() end
    end

    local function remove_overlay()
        if ui.tip_glass then ui.tip_glass=nil; model.backdrop(nil,nil,nil,nil,nil,nil,"tip",ui) end
        frames={}
        show_layers()
        body_state=nil
        if model.pace and (not ui.open or ui.hidden) then model.pace.show(ui,false) end
    end

    -- While a prompt comes out of the edge or goes back, everything inside it grows and shrinks with it.
    -- Returns how large that is right now, and what has to be added to a place before it is scaled.
    local flight
    local function measure_flight()
        flight=nil
        if theme.twin and not (ui.flying or ui.leaving) and (motion.active("shell") or motion.get("shell")<1) then
            local pose=ui.entrance()
            local h=math.floor(layout.h/pose.size+.5)
            local size=layout.h/h
            flight={size=size,w=math.floor(layout.w/size+.5),h=h,x=pose.x/size-pose.x,y=(pose.y+pose.shift)/size-pose.y}
            return
        end
        if not model.compact or not (ui.flying or ui.leaving) then return end
        local left,top,right,bottom=motion.get("left"),motion.get("top"),motion.get("right"),motion.get("bottom")
        local size=math.max(.04,math.min((right-left)/(layout.right-layout.left),(bottom-top)/(layout.bottom-layout.top),1.04))
        -- Overlays have whole sizes, so the scale is rounded to one of them.
        local h=math.floor(layout.h/size+.5)
        size=layout.h/h
        flight={size=size,w=math.floor(layout.w/size+.5),h=h,
            x=(left+right)/2/size-(layout.left+layout.right)/2,y=(top+bottom)/2/size-(layout.top+layout.bottom)/2}
    end

    -- How mpv-aura-osd opens the same kind of thing. A panel grows out of the middle of its edge, a prompt comes from
    -- behind the edge of the window.
    function ui.entrance()
        local open=motion.get("shell")
        local low=layout.position:match("^bottom%-")
        local x=(layout.left+layout.right)/2
        if model.compact then
            local away=low and layout.h-layout.top or layout.bottom
            return {size=math.max(.04,open<1 and .4+.6*open or 1+.5*(open-1)),x=x,y=(layout.top+layout.bottom)/2,
                shift=(1-open)*(away+14)*(low and 1 or -1),seen=1}
        end
        return {size=open<1 and .35+.65*open or 1+.25*(open-1),x=x,y=low and layout.bottom or layout.top,shift=0,seen=math.min(1,open*1.7)}
    end

    -- Something small that grows out of the place it belongs to.
    local function grown(size,x,y)
        if math.abs(size-1)<.001 then return end
        local h=math.floor(layout.h/size+.5)
        size=layout.h/h
        return {size=size,w=math.floor(layout.w/size+.5),h=h,x=x/size-x,y=y/size-y}
    end

    local function paint(name,text,view)
        local w,h=layout.w,layout.h
        local flight=view or flight
        if flight and name~="shell" and text~="" then
            w,h=flight.w,flight.h
            local function move(tag,x,y) return string.format("\\%s(%.2f,%.2f)",tag,x+flight.x,y+flight.y) end
            text=text:gsub("\\(pos)%((%-?[%d%.]+),(%-?[%d%.]+)%)",move):gsub("\\(org)%((%-?[%d%.]+),(%-?[%d%.]+)%)",move):gsub("\\clip%((%-?%d+),(%-?%d+),(%-?%d+),(%-?%d+)%)",function(x,y,r,b)
                return string.format("\\clip(%d,%d,%d,%d)",math.floor(x+flight.x),math.floor(y+flight.y),math.ceil(r+flight.x),math.ceil(b+flight.y))
            end):gsub("\\clip%( (%-?%d+),(%-?%d+),(%-?%d+),(%-?%d+)%)",function(x,y,r,b)
                return string.format("\\clip( %d,%d,%d,%d)",math.floor(x+flight.x),math.floor(y+flight.y),math.ceil(r+flight.x),math.floor(b+flight.y))
            end)
        end
        frames[name]={w=w,h=h,text=text}
    end

    -- The first pictures are made while mpv starts, so that the first opening doesn't wait for the fonts. mpv reads
    -- them again for every layer, and holds the film meanwhile: the panel, a tooltip, a message and a prompt.
    if model.pace and model.animate~=false and not warm then
        warm=true
        for i=1,4 do
            local first=mp.create_osd_overlay("ass-events")
            for _,text in ipairs({"{\\alpha&HFF&}.",""}) do
                first.res_x,first.res_y,first.data=1280,720,text
                update(first)
            end
            spare[i]=first
        end
    end

    -- Things that lift under the pointer. A little of the pointer's own position is added, so they
    -- lean towards it, and a click pushes them down.
    local function pose(item)
        local hover,press=motion.get("hover:"..item.key),motion.get("press:"..item.key)
        if hover==0 and press==0 then return item.x,item.y,item.r,item.b,0,0 end
        local lean_x,lean_y=0,0
        local moves=model.motion and model.motion() or {}
        if hovered==item.key and moves.magnetic~=false and moves.lean~=false then
            lean_x=math.max(-1,math.min(1,(pointer_x-(item.x+item.r)/2)/((item.r-item.x)/2)))
            lean_y=math.max(-1,math.min(1,(pointer_y-(item.y+item.b)/2)/((item.b-item.y)/2)))
        end
        local rises=moves.lift~=false and 1 or 0
        local grow=(1.6*hover-2.4*press)*rises
        lean_x,lean_y=lean_x*rises,lean_y*rises
        local dx,dy=1.6*lean_x*hover,(1.1*lean_y-1.4)*hover+.6*press
        dy=dy*rises
        return item.x-grow+dx,item.y-grow*.8+dy,item.r+grow+dx,item.b+grow*.8+dy,hover,press
    end
    local function lifted(item)
        local h,p="hover:"..item.key,"press:"..item.key
        return motion.get(h)~=0 or motion.get(p)~=0 or motion.active(h) or motion.active(p)
    end

    local function draw_cell(ass,item,cell,x,y,r,size,color,opacity,right,bold)
        -- The clip follows the actual cell. A font-width estimate only decides
        -- alignment and travel, so text that fits is never shortened here.
        local align_right=right and cell.overflow==0
        local shift=marquee and marquee.key==item.key and math.min(cell.overflow,math.floor(marquee.at)) or 0
        local clip=string.format("\\clip(%d,%d,%d,%d)",math.ceil(x),math.floor(y),math.floor(r),math.ceil(y+size+8))
        label(ass,align_right and r or x-shift,y,cell.full,size,color,opacity,align_right and 9 or nil,bold,clip)
    end

    -- "4 → 5" with the last new value in a pill at the edge of the row.
    local function draw_change(ass,item,mid,fill,ink,quiet,opacity)
        local before,new=item.value_text:match("^(.+) → (.-)$")
        local r=item.value_right
        local x=r-math.max(22,measure(new,14,true)+16)
        box(ass,x,mid-9,r,mid+9,fill,opacity,9)
        label(ass,(x+r)/2,middle(mid,14),escape(new),14,ink,opacity,8,true)
        label(ass,x-6,middle(mid,14),escape(before).." →",14,quiet,opacity,9)
    end

    -- Accent for what is watched. Without a known total there is nothing to measure against.
    local function progress_bar(ass,x,y,r,progress,total,opacity,tall,color)
        if not total or total<=0 then return end
        tall=tall or 3
        box(ass,x,y,r,y+tall,(theme.veil or theme.text),.17*opacity,tall/2)
        local done=math.min(1,(progress or 0)/total)
        if done>0 then box(ass,x,y,x+math.max(tall,(r-x)*done),y+tall,color or theme.accent,opacity,tall/2) end
    end
    local function cover_box(ass,cover,opacity)
        -- The image has the same corners and lies above this, which stays visible while a tooltip hides the image.
        box(ass,cover.x,cover.y,cover.x+cover.w,cover.y+cover.h,theme.switch,.55*opacity,cover.w*.1)
    end

    -- Buttons, chips and tiles share one look: a soft fill, accent when they are on or the main action.
    local function draw_button(ass,item,opacity)
        local x,y,r,b,hover,press=pose(item)
        local mid=(y+b)/2
        local strong=item.primary or item.selected and not item.quick
        local color=strong and theme.ink or item.disabled and theme.muted or theme.text
        if theme.twin and item.round and not strong then
            -- A plain sign, with a circle only under the pointer.
            if hover>0 then badge(ass,(x+r)/2,mid,(item.round-press)*(.8+.2*hover),theme.line,theme.alphas.press*hover*opacity) end
            if glyphs[item.glyph] or icons[item.glyph] then (glyphs[item.glyph] or icons[item.glyph])(ass,(x+r)/2,mid,theme.text,(.9+.1*hover)*opacity) end
            return
        end
        if hover>0 then box(ass,x+1,y+4*hover,r-1,b+4*hover,"000000",.34*hover*opacity,item.round or 11,nil,nil,"\\blur5") end
        if item.quick then
            local on=motion.get("on:"..item.key,item.on and 1 or 0)
            box(ass,x,y,r,b,(theme.veil or theme.text),(.08+.05*hover)*opacity,14)
            if on>0 then box(ass,x,y,r,b,theme.accent,math.min(1,on)*(.27+.08*hover)*opacity,14) end
            if hover>0 then box(ass,x,y,r,b,(theme.veil or theme.text),0,14,.22*hover*opacity,(theme.veil or theme.text)) end
            local size=math.min(theme.twin and 13 or 15,(b-y)*.3)
            local name,line=theme.twin and 12 or 13,theme.twin and 11 or 12
            local alone=r-x<80
            local cx=alone and (x+r)/2 or x+size+(theme.twin and 7 or 8)
            badge(ass,cx,mid,size,(theme.veil or theme.text),.12*opacity)
            if on>0 then badge(ass,cx,mid,size*math.min(1.08,.5+.5*on),theme.accent,math.min(1,on)*opacity) end
            if glyphs[item.glyph] then glyphs[item.glyph](ass,cx,mid,on>.5 and theme.ink or theme.text,.95*opacity) end
            if alone then return end
            local tx=cx+size+7
            if theme.twin then tx,r=tx-1,r+3 end
            if not item.sub then
                label(ass,tx,middle(mid,name),fit(item.title,name,r-tx-5,true),name,theme.text,opacity,nil,true)
                return
            end
            label(ass,tx,middle(mid-7,name),fit(item.title,name,r-tx-5,true),name,theme.text,opacity,nil,true)
            label(ass,tx,middle(mid+8,line),fit(item.sub or "",line,r-tx-5),line,theme.muted,opacity)
            return
        end
        if strong then box(ass,x,y,r,b,theme.accent,(.95-.12*press)*opacity,item.round or 11)
        else
            box(ass,x,y,r,b,(theme.veil or theme.text),(item.disabled and .04 or .11+.07*hover+.05*press)*opacity,item.round or 11)
            if hover>0 then box(ass,x,y,r,b,(theme.veil or theme.text),0,item.round or 11,.18*hover*opacity,(theme.veil or theme.text)) end
        end
        if item.glyph then
            (glyphs[item.glyph] or icons[item.glyph])(ass,(x+r)/2,mid,strong and theme.ink or theme.text,.9*opacity)
            return
        end
        local space=r-x-(item.dropdown and 34 or 12)
        label(ass,(x+r-(item.dropdown and 14 or 0))/2,middle(mid,item.size or 13),fit(item.title,item.size or 13,space,strong),item.size or 13,color,opacity,8,strong)
        if item.dropdown then glyphs.down(ass,r-14,mid+.5,strong and theme.ink or theme.accent,opacity) end
    end

    local function draw_switch(ass,item,opacity)
        local on=motion.get("on:"..item.key,item.toggle and 1 or 0)
        local lit=math.max(0,math.min(1,on))
        local r,mid=item.r-12,(item.y+item.b)/2
        if theme.twin then
            local x,at=r-36,math.max(-.1,math.min(1.1,on))
            box(ass,x,mid-10,r,mid+10,theme.track,opacity,10)
            if lit>0 then box(ass,x,mid-10,r,mid+10,theme.accent,lit*opacity,10) end
            badge(ass,x+10+16*at,mid,7.5,theme.knob,opacity)
            return
        end
        local x=r-34
        box(ass,x,mid-9.5,r,mid+9.5,(theme.veil or theme.text),(theme.knob and .36 or .18)*(1-lit)*opacity,9.5)
        if lit>0 then box(ass,x,mid-9.5,r,mid+9.5,theme.accent,lit*opacity,9.5) end
        -- The knob stretches in the middle of its way, like a drop being pulled across.
        local cx,stretch=x+9.5+15*on,2.2*4*lit*(1-lit)
        box(ass,cx-6.3-stretch,mid-6.3+stretch*.3,cx+6.3+stretch,mid+6.3-stretch*.3,lit>.5 and theme.ink or theme.knob or theme.text,opacity,6.3)
    end

    local function draw_segments(ass,item,opacity)
        local s=item.segments
        box(ass,s.x,s.y,s.r,s.b,(theme.veil or theme.text),.10*opacity,(s.b-s.y)/2.6)
        local x,r=motion.get("seg:"..item.key..":x",s.at.x),motion.get("seg:"..item.key..":r",s.at.r)
        box(ass,x,s.y+3,r,s.b-3,theme.accent,.95*opacity,(s.b-s.y-6)/2.6)
        local mid=(s.y+s.b)/2
        for _,part in ipairs(s) do
            -- The word turns dark when the highlight is under its middle.
            local cx=(part.x+part.r)/2
            local lit=cx>x and cx<r
            local hot=motion.get("hover:"..part.key)
            if not lit and hot>0 then box(ass,part.x+2,s.y+3,part.r-2,s.b-3,(theme.veil or theme.text),.10*hot*opacity,(s.b-s.y-6)/2.6) end
            label(ass,cx,middle(mid,13),fit(part.title,13,part.r-part.x-6,lit),13,lit and theme.ink or theme.text,opacity,8,lit)
        end
    end
    local function segments_move(item)
        if motion.active("seg:"..item.key..":x") or motion.active("seg:"..item.key..":r") then return true end
        for _,part in ipairs(item.segments) do if lifted(part) then return true end end
    end

    -- Whether a row has something moving in it. It is then drawn in the layer that changes.
    local function row_moves(item)
        if marquee and marquee.key==item.key then return true end
        if item.editor and editing or typing.leaving(item.key) then return true end
        if item.toggle~=nil and motion.active("on:"..item.key) then return true end
        if item.segments and segments_move(item) then return true end
        if item.button and lifted(item) then return true end
        if item.media and item.media.step and lifted(item.media.step) then return true end
        if item.erase and lifted(item.erase) then return true end
        if item.stepper then return lifted(item.stepper[1]) or lifted(item.stepper[2]) end
    end

    local function draw_row(ass,item,content,offset)
        local x,y,r,b = item.x,item.y,item.r,item.b
        local mid=(y+b)/2
        if item.grab then box(ass,x,y,r,b,(theme.veil or theme.text),.065*content,layout.m.radius) end
        if item.heading then
            -- A group label sits low in its slot, so the space above it separates the groups.
            if theme.twin then label(ass,x+12+offset,middle(mid+3,12),item.display.full,12,theme.faint,content,nil,true)
            else label(ass,x+6+offset,b-17,item.display.full,12,theme.muted,.95*content,nil,true) end
            return
        elseif item.plain then
            draw_cell(ass,item,item.display,x+(layout.m.indent or 5)+offset,middle(mid,15),r-9,15,theme.text,content)
            return
        elseif item.button then
            draw_button(ass,item,content)
            if item.change and item.value then
                draw_change(ass,item,mid,theme.ink,theme.accent,theme.ink,content)
            end
            return
        end
        if item.search then
            box(ass,x,y+2,r,b-2,(theme.veil or theme.text),.10*content,(b-y-4)/2)
            glyphs.search(ass,x+21+offset,mid,item.empty and theme.muted or theme.accent,content)
            if item.erase and not item.editor then
                local hot=motion.get("hover:search:erase")
                if hot>0 then badge(ass,r-20,mid,12,theme.twin and theme.line or theme.veil or theme.text,(theme.twin and theme.alphas.press or .18)*hot*content) end
                glyphs.close(ass,r-20,mid,hot>.5 and theme.text or theme.muted,content)
            end
        end
        if typing.leaving(item.key) then typing.draw_leaving(ass,item,theme,content) end
        local left=x+((item.glyph or item.search) and (theme.twin and 42 or 40) or layout.m.indent or 14)+offset
        if item.glyph and glyphs[item.glyph] then glyphs[item.glyph](ass,x+(theme.twin and 21 or 22)+offset,mid,theme.icon or theme.accent,content) end
        local color=item.disabled and not item.value and theme.muted or item.accented and (theme.act or theme.accent) or item.search and item.empty and theme.muted or theme.text
        if item.editor and editing then
            editing.scale=scale
            typing.draw(ass,item,editing,theme,content,offset)
        elseif item.stepper then
            -- One small pill holds minus, the number and plus, at the edge where other rows have their value.
            local minus,plus=item.stepper[1],item.stepper[2]
            label(ass,left,middle(mid,15),escape(item.caption),15,theme.text,content)
            if item.note then label(ass,minus.x-10,middle(mid,13),escape(item.note),13,theme.muted,content,9) end
            box(ass,minus.x,mid-12,plus.r,mid+12,(theme.veil or theme.text),.10*content,12)
            for _,button in ipairs(item.stepper) do
                local hot,down=motion.get("hover:"..button.key),motion.get("press:"..button.key)
                local cx=(button.x+button.r)/2
                if hot>0 or down>0 then badge(ass,cx,mid,11+hot-down,theme.accent,math.min(1,.28*hot+.3*down)*content) end
                icons[button==plus and "plus" or "minus"](ass,cx,mid,theme.accent,content,theme.ink)
            end
            label(ass,(minus.r+plus.x)/2,middle(mid,15),escape(item.value_text),15,item.changed and theme.accent or theme.text,content,8,true)
        elseif item.slider then
            local s=item.slider
            local track=s.last-s.first
            local function at(value) return s.first+track*math.max(0,math.min(1,(value-s.min)/(s.max-s.min))) end
            label(ass,left,middle(mid,15),escape(item.caption),15,theme.text,content)
            local thick=theme.twin and 2 or 3
            box(ass,s.first,mid-thick,s.last,mid+thick,theme.twin and theme.line or theme.veil or theme.text,(theme.twin and theme.alphas.track+.04 or .16)*content,thick)
            if s.value>s.min then box(ass,s.first,mid-thick,at(s.value),mid+thick,theme.accent,content,thick) end
            -- A small mark stays where the saved score is.
            if s.was and s.was~=s.value then box(ass,at(s.was)-1,mid-7,at(s.was)+1,mid+7,theme.muted,.9*content,1) end
            local size=(slider_drag==item.key or hovered==item.key..":track") and 8.5 or 7.5
            if theme.twin then
                badge(ass,at(s.value),mid,7,theme.knob,content)
                label(ass,r-12,middle(mid,13),fit(s.text,13,r-s.last-14,true),13,item.changed and theme.accent or theme.muted,content,9,true)
            else
                badge(ass,at(s.value),mid,size,theme.accent,content)
                badge(ass,at(s.value),mid,size-4,theme.ink,.85*content)
                label(ass,r-14,middle(mid,14),fit(s.text,14,r-s.last-24),14,item.changed and theme.accent or theme.text,content,9)
            end
        elseif item.media then
            local m=item.media
            -- What is playing sits on a little of its own cover's colour.
            if item.id=="Now playing" and (theme.wash or 0)>0 then box(ass,x,y,r,b,theme.card,theme.wash*content,layout.m.radius) end
            cover_box(ass,m.cover,content)
            local first,edge=m.cover.x+m.cover.w+12,m.step and m.step.x-10 or r-12
            local top=y+(b-y)*(m.large and .16 or .14)
            local size=m.large and 18 or 15
            local clip=string.format("\\clip(%d,%d,%d,%d)",math.ceil(first),math.floor(y),math.floor(edge),math.ceil(b))
            local shift=marquee and marquee.key==item.key and math.min(item.display.overflow,math.floor(marquee.at)) or 0
            label(ass,first-shift,top,item.display.full,size,theme.text,content,nil,true,clip)
            label(ass,first,top+size+5,fit(m.detail,13,edge-first),13,theme.muted,content)
            if m.extra then
                label(ass,first,top+size+23,fit(m.extra,13,edge-first),13,theme[m.extra_state or "muted"] or default_theme[m.extra_state],content)
            end
            progress_bar(ass,first,b-(m.large and 16 or 12),edge,m.progress,m.total,content,4,item.id=="Now playing" and theme.card)
            if m.step then draw_button(ass,m.step,content) end
        else
            draw_cell(ass,item,item.display,left,item.segments and item.segments.below and y+9 or middle(mid,15),item.label_right,15,color,content)
        end
        if item.segments then draw_segments(ass,item,content) end
        if item.value then
            -- Accent marks what can be changed. Read-only values use body text, status its own color.
            local status = item.status and (theme[item.status] or default_theme[item.status])
            local tone = status or theme.twin and (item.disabled and theme.muted or theme.value)
                or (item.disabled and theme.text or item.opens and theme.muted or theme.accent)
            local size=theme.twin and 13 or 14
            if item.change and item.value.overflow==0 then
                draw_change(ass,item,mid,theme.accent,theme.ink,theme.muted,content)
            else
                if not theme.twin and (item.icon=="down" or item.icon=="up") then
                    local width=math.min(item.value_right-item.label_right-12,measure(item.value_text,14)+4)
                    box(ass,item.value_right-width-9,mid-12,r-9,mid+12,(theme.veil or theme.text),.09*content,9)
                end
                draw_cell(ass,item,item.value,item.label_right+12,middle(mid,size),item.value_right,size,tone,content,true)
            end
            if status then
                local start=item.value.overflow>0 and item.label_right+12 or item.value_right-measure(item.value_text,size)
                icons.dot(ass,start-10,mid,status,content)
            end
        end
        if item.icon then (theme.twin and glyphs.thin[item.icon] or glyphs[item.icon])(ass,r-(theme.twin and 18 or 20),mid,theme.faint or item.icon=="right" and theme.muted or theme.accent,content) end
        if item.toggle~=nil then draw_switch(ass,item,content) end
    end

    -- What is scrolled ends at the edges of its view, which has the same width as the panel or dropdown.
    local function in_view(item,area)
        return area.limit<=0 or (item.b or item.y)>area.view_top-14 and item.y<area.view_bottom+14
    end
    -- Whether something the pointer can use is on screen, and not scrolled out.
    function ui.seen(item)
        local area=item.key:match("^choice:") and layout.dropdown or item.paged and layout
        return not area or area.limit<=0 or item.b>area.view_top+2 and item.y<area.view_bottom-2
    end
    -- Moves a drawing down by a distance and cuts off what is outside of the view.
    local function moved(text,distance)
        if math.abs(distance)<.001 then return text end
        local function place(tag,x,y) return string.format("\\%s(%s,%.3f)",tag,x,y+distance) end
        return (text:gsub("\\(pos)%((%-?[%d%.]+),(%-?[%d%.]+)%)",place):gsub("\\(org)%((%-?[%d%.]+),(%-?[%d%.]+)%)",place)
            :gsub("\\clip%((%-?%d+),(%-?%d+),(%-?%d+),(%-?%d+)%)",function(x,y,r,b)
                return string.format("\\clip(%s,%d,%s,%d)",x,math.floor(y+distance),r,math.ceil(b+distance))
            end))
    end
    local function cut(text,area)
        if text=="" or area.limit<=0 then return text end
        local top,bottom=math.floor(area.view_top),math.ceil(area.view_bottom)
        text=text:gsub("\\clip%((%-?%d+),(%-?%d+),(%-?%d+),(%-?%d+)%)",function(x,y,r,b)
            y=math.max(top,tonumber(y))
            return string.format("\\clip(%s,%d,%s,%d)",x,y,r,math.max(y,math.min(bottom,tonumber(b))))
        end)
        local whole=string.format("\n{\\clip(%d,%d,%d,%d)}",math.floor(area.x or area.left)-3,top,math.ceil(area.r or area.right)+3,bottom)
        return (("\n"..text):gsub("\n+",(whole:gsub("%%","%%%%")))):sub(2)
    end
    local function draw_bar(ass,bar,x,strength,opacity)
        if theme.twin then box(ass,x-1,bar.first,x+1.5,bar.last,theme.line,.3*opacity,1.25); return end
        box(ass,x-3,bar.start,x,bar.finish,(theme.veil or theme.text),strength*opacity,2)
        box(ass,x-3,bar.first,x,bar.last,theme.accent,opacity,2)
    end

    local function draw_popup(ass,shell)
        if layout.dropdown then
            local popup=layout.dropdown
            local open=motion.get("dropdown")
            local opacity=math.max(0,math.min(1,open*1.3))*shell
            local rise,t,l,r,b=0,popup.y,popup.x,popup.r,popup.b
            if theme.twin then D.glass(ass,l,t,r,b,math.min(14,theme.sizes.panel_radius),theme.glass,opacity,0,false,.985) else
            box(ass,l,t+6,r,b+6,"000000",.40*opacity,14,nil,nil,"\\blur8")
            box(ass,l,t,r,b,theme.hint,.985*opacity,14,.26*opacity,theme.text) end
            -- The highlight slides to the option under the pointer or the keyboard.
            local at=motion.get("option:y")
            local list=assdraw.ass_new()
            if motion.get("option")>0 then
                box(list,popup.x+5,at+rise,popup.r-(popup.scroll and 11 or 5),at+29+rise,theme.line or theme.text,(theme.twin and theme.alphas.hover+.03 or .12)*opacity,theme.twin and theme.sizes.row_radius or 10)
            end
            for _,item in ipairs(popup.rows) do if in_view(item,popup) then
                local color=item.disabled and theme.muted or item.selected and (theme.act or theme.accent) or theme.text
                local shown=(item.disabled and .58 or 1)*opacity
                draw_cell(list,item,item.display,item.x+12,middle(item.y+14.5,15)+rise,item.r-(item.selected and 28 or 8),15,color,shown,false,item.selected)
                if item.selected and theme.twin then
                    badge(list,item.r-15,item.y+14.5+rise,9,theme.accent,shown)
                    glyphs.track(list,item.r-15,item.y+14.5+rise,theme.ink,shown)
                elseif item.selected then glyphs.track(list,item.r-15,item.y+14.5+rise,theme.accent,shown) end
            end end
            if list.text~="" then ass:new_event(); ass.text=ass.text..cut(list.text,popup) end
            if popup.scroll then
                draw_bar(ass,popup.scroll,popup.r-4,.15,.9*opacity)
            end
        end
    end

    local function on_card(x,y,r,b)
        local card=layout.card
        return card and x<card.x+card.w and r>card.x and y<card.y+card.h and b>card.y
    end
    -- How far a tooltip has grown, and the corner it grows from.
    local function tip_size() return theme.twin and .6+.4*motion.get("hint") or .55+.45*motion.get("hint") end
    local function draw_tip(ass,shell)
        local hint=motion.get("hint")
        local glass=false
        if tooltip and hint>0 then
            local tip = tooltip
            local opacity = shell*math.max(0,math.min(1,hint*(theme.twin and 1.4 or 1.7)))
            local x,y,r,b=motion.get("tip:x",tip.x),motion.get("tip:y",tip.y),motion.get("tip:r",tip.x+tip.width),motion.get("tip:b",tip.y+tip.height)
            -- Next to the panel it is the same glass. Over the panel it has to hide what is below it.
            local bare=tip.beside and not on_card(x,y,r,b)
            glass=layout.glass and bare and model.backdrop
            local size=tip_size()
            local function out(value,from) return (from+(value-from)*size)*scale end
            -- Words of a menu of mpv-aura-osd would show through as well.
            local over=not bare or theme.twin and model.over and model.over(x*scale,y*scale,r*scale,b*scale)
            local rounding=theme.twin and math.min(14*theme.sizes.panel_radius/18,(b-y)/2) or 15
            if glass then
                model.backdrop({out(x,tip.from_x),out(y,tip.from_y),out(r,tip.from_x),out(b,tip.from_y)},rounding*size*scale,theme.blur,theme.strength,theme.method,opacity,"tip",ui)
                ui.tip_glass=true
            elseif not theme.twin then
                box(ass,x,y+5,r,b+5,"000000",.34*opacity,15,nil,nil,"\\blur7")
            end
            if theme.twin then D.glass(ass,x,y,r,b,rounding,theme.glass,opacity,0,glass,over and .985 or nil)
            else box(ass,x,y,r,b,bare and theme.black or theme.hint,(glass and theme.opacity or .975)*opacity,15,
                (theme.contrast and .9 or .20)*opacity,theme.contrast and theme.text or theme.rim) end
            opacity=opacity*motion.get("tip:text",1)
            local area={limit=tip.max_scroll,view_top=y+8,view_bottom=y+tip.height-25,x=x,r=r}
            local text=assdraw.ass_new()
            for _,line in ipairs(tip.lines) do
                local line_y=y+line.y-(tip.max_scroll>0 and motion.get("tip:scroll") or 0)
                if tip.max_scroll<=0 or line_y+line.size+3>area.view_top and line_y<area.view_bottom then
                    label(text,tip.x+line.x,line_y,line.text,line.size,line.color,opacity,nil,line.bold)
                    if line.current then icons.current(text,tip.x+17,line_y+7,line.color,opacity) end
                end
            end
            if text.text~="" then ass:new_event(); ass.text=ass.text..cut(text.text,area) end
            if tip.max_scroll>0 then
                label(ass,tip.x+12,y+tip.height-21,"Scroll to read the full tooltip",12,theme.accent,opacity)
            end
        end
        if ui.tip_glass and not glass then ui.tip_glass=nil; model.backdrop(nil,nil,nil,nil,nil,nil,"tip",ui) end
    end

    local function place_images(shell)
        if not (model.card_images or model.covers or model.avatar) then return end
        -- Images are drawn above the panel, so each one is hidden only while a tooltip or dropdown overlaps it.
        -- The margin covers the slide-in animation of both popups.
        local popup,place=layout.dropdown,layout.card
        local function covered(x,y,size,tall)
            if shell<1 then return true end
            local r,b=x+size,y+(tall or size)
            local other=model.above and model.above()
            if other and other.left<r and other.right>x and other.top<b and other.bottom>y then return true end
            return (tooltip and tooltip.x<r and tooltip.x+tooltip.width>x
                    and tooltip.y<b and tooltip.y+tooltip.height+5>y)
                or (popup and popup.x<r and popup.r>x and popup.y-8<b and popup.b+8>y)
        end
        local function at(value) return math.floor(value*scale) end
        if model.covers then
            local list={}
            local clip=layout.limit>0 and {top=at(layout.view_top),bottom=at(layout.view_bottom)} or nil
            for _,cover in ipairs(layout.covers) do
                -- A cover that is partly scrolled out is cut off there. One further away is only loaded.
                local above,below=0,0
                if clip then above,below=math.max(0,layout.view_top-cover.y),math.max(0,cover.y+cover.h-layout.view_bottom) end
                local away=above+below>=cover.h-2
                if cover.url and shell>=1 and (away or not covered(cover.x,cover.y+above,cover.w,cover.h-above-below)) then
                    local size,move_x,move_y=1,0,0
                    if flight then size,move_x,move_y=flight.size,flight.x,flight.y end
                    -- Where it is on the page, and how the page is placed in the window.
                    list[#list+1]={url=cover.url,kind=cover.kind,away=away and math.max(above,below) or nil,clip=clip,
                        x=cover.x,y=cover.y+layout.at,w=cover.w,h=cover.h,scale=size*scale,zoom=scale,move_x=move_x,move_y=move_y-layout.at}
                end
            end
            model.covers.show(list)
        end
        if model.avatar then
            local avatar=layout.avatar
            if avatar and (covered(avatar.x,avatar.y,avatar.size) or layout.limit>0
                and (avatar.y<layout.view_top or avatar.y+avatar.size>layout.view_bottom)) then avatar=nil end
            model.avatar(avatar and avatar.url,avatar and at(avatar.x),avatar and at(avatar.y),avatar and math.max(16,at(avatar.size)))
        end
        if model.card_images then model.card_images.show(place and not covered(place.image_x,place.image_y,place.art) and place.card.large_image,
            place and at(place.image_x),place and at(place.image_y),place and at(place.art),
            place and not covered(place.badge_x,place.badge_y,place.badge) and place.card.small_image,
            place and at(place.badge_x),place and at(place.badge_y),place and at(place.badge)) end
    end

    -- One line: what it is about, what can be done, and a way to dismiss it.
    local function draw_small(ass,small,opacity)
        local mid=(small.y+small.b)/2
        local tone=theme[small.tone or "accent"] or default_theme[small.tone] or theme.accent
        if glyphs[small.glyph] then
            badge(ass,small.x+21,mid,13,tone,.20*opacity)
            glyphs[small.glyph](ass,small.x+21,mid,tone,opacity)
        end
        label(ass,small.text_x,middle(mid,layout.words),small.text,layout.words,theme.text,opacity,nil,true)
    end

    -- A title to pick: its cover, what it is, and how well the name fits.
    local function draw_card(ass,item,opacity)
        local x,y,r,b=item.x,item.y,item.r,item.b
        box(ass,x,y,r,b,item.selected and theme.accent or theme.veil or theme.text,(item.selected and .15 or .065)*opacity,item.flat and (b-y)/2 or 12,
            item.selected and .95*opacity or nil,theme.accent)
        cover_box(ass,item.cover,opacity)
        local left=item.cover.x+item.cover.w+11
        if item.flat then
            local mid=(y+b)/2
            label(ass,left,middle(mid-9,14),item.lines[1].text,14,theme.text,opacity,nil,true)
            label(ass,left,middle(mid+10,12),item.lines[2].text,12,theme.muted,opacity)
            if item.badge then
                local width=measure(item.badge,12,true)+16
                box(ass,r-16-width,mid-10,r-16,mid+10,item.selected and theme.accent or theme.veil or theme.text,(item.selected and .95 or .13)*opacity,10)
                label(ass,r-16-width/2,middle(mid,12),escape(item.badge),12,item.selected and theme.ink or theme.text,opacity,8,true)
            end
            return
        end
        local at=y+9
        for _,line in ipairs(item.lines) do
            label(ass,left,at,line.text,line.size,line.bold and theme.text or theme.muted,opacity,nil,line.bold)
            at=at+line.size+4
        end
        if item.badge then
            local width=measure(item.badge,12,true)+16
            box(ass,left,b-28,left+width,b-9,item.selected and theme.accent or theme.veil or theme.text,(item.selected and .95 or .13)*opacity,9)
            label(ass,left+width/2,middle(b-18.5,12),escape(item.badge),12,item.selected and theme.ink or theme.text,opacity,8,true)
            if item.aside then label(ass,left+width+8,middle(b-18.5,12),fit(item.aside,12,r-left-width-16),12,theme.muted,opacity) end
        end
    end

    -- Prompts live inside the window edge they are closest to: a small drop just behind it.
    -- Returns that drop, and how each side of the prompt moves on its way out of it.
    local function edge_seed(place,w,h)
        local near={top=place.top,bottom=h-place.bottom,left=place.left,right=w-place.right}
        local edge="top"
        for _,side in ipairs({"bottom","left","right"}) do if near[side]<near[edge] then edge=side end end
        local x,y=(place.left+place.right)/2,(place.top+place.bottom)/2
        local seed={round=9}
        local kinds={left="spread",right="spread",top="spread",bottom="spread"}
        if edge=="top" or edge=="bottom" then
            local half=math.min(38,(place.right-place.left)*.2)
            seed.left,seed.right=x-half,x+half
            if edge=="top" then seed.top,seed.bottom=-22,-3 else seed.top,seed.bottom=h+3,h+22 end
        else
            local half=math.min(26,(place.bottom-place.top)*.3)
            seed.top,seed.bottom=y-half,y+half
            if edge=="left" then seed.left,seed.right=-22,-3 else seed.left,seed.right=w+3,w+22 end
        end
        local opposite={top="bottom",bottom="top",left="right",right="left"}
        kinds[edge],kinds[opposite[edge]]="trail","pop"
        return seed,kinds
    end

    function ui.draw_grip(ass,left,top,right,bottom)
        local held=motion.get("grip")
        if held<=0 or not ui.grip then return end
        local x,y=(left+right)/2,(top+bottom)/2
        local function bar(l,t,r,b) box(ass,l,t,r,b,theme.accent,.95*held,2) end
        if ui.grip:find("l") then bar(left-2,y-26,left+2,y+26) elseif ui.grip:find("r") then bar(right-2,y-26,right+2,y+26) end
        if ui.grip:find("t") then bar(x-26,top-2,x+26,top+2) elseif ui.grip:find("b") then bar(x-26,bottom-2,x+26,bottom+2) end
    end

    -- The inside of the panel while it grows or shrinks. What is in it ends there as well.
    local edges
    local function draw_shell(open)
        local ass=assdraw.ass_new()
        if theme.twin and not (ui.flying or ui.leaving) then
            local pose=ui.entrance()
            local k=pose.size
            local function x(at) return pose.x+(at-pose.x)*k end
            local function y(at) return pose.y+(at-pose.y)*k+pose.shift end
            local swell=(model.motion and model.motion() or {}).lift==false and 0 or motion.get("near")-1.6*motion.get("push")
            if not model.compact then swell=0 end
            local left,top,right,bottom=motion.get("left"),motion.get("top"),motion.get("right"),motion.get("bottom")
            local smaller=right-left<layout.right-layout.left-1 or bottom-top<layout.bottom-layout.top-1
            edges=smaller and not model.compact and {limit=1,left=left+4,right=right-4,view_top=top+1,view_bottom=bottom-1} or nil
            left,top,right,bottom=x(left)-swell,y(top)-swell,x(right)+swell,y(bottom)+swell
            local rounding=math.max(0,math.min(motion.get("round",layout.m.shell)*k,(right-left)/2,(bottom-top)/2))
            D.glass(ass,left,top,right,bottom,rounding,theme.glass,pose.seen,layout.small and 0 or theme.glass.menu,layout.glass)
            ui.draw_grip(ass,left,top,right,bottom)
            paint("shell",ass.text)
            if model.backdrop then
                model.backdrop({left*scale,top*scale,right*scale,bottom*scale},rounding*scale,theme.blur,theme.strength,theme.method,pose.seen)
            end
            return
        end
        local glow=motion.get("near")-1.6*motion.get("push")
        local rounding=motion.get("round",layout.m.shell)
        local seen=math.max(0,math.min(1,open*1.5))
        local left,top=motion.get("left"),motion.get("top")
        local right,bottom=motion.get("right"),motion.get("bottom")
        -- The panel grows out of its own top edge, or its bottom edge at the bottom of the window.
        local side,tall=(right-left)*.05*(1-open),(bottom-top)*.32*(1-open)
        local up=layout.position:match("^bottom%-") and 1 or 0
        left,right=left+side-glow,right-side+glow
        top,bottom=top+tall*up-glow,bottom-tall*(1-up)+glow
        rounding=math.max(0,math.min(rounding,(right-left)/2,(bottom-top)/2))
        -- An open panel that changes its size, such as after a search, shows its page right away up to its edge.
        local smaller=right-left<layout.right-layout.left-1 or bottom-top<layout.bottom-layout.top-1
        edges=(open<1 or smaller) and not model.compact and {limit=1,left=left+4,right=right-4,view_top=top+1,view_bottom=bottom-1} or nil
        if not layout.glass then
            for i=1,3 do box(ass,left-i*2,top+5-i*2,right+i*2,bottom+5+i*2,"000000",.10*seen*(theme.shadow or 1),rounding+i*2) end
        end
        box(ass,left,top,right,bottom,theme.black,(layout.glass and theme.opacity or math.max(theme.opacity or .87,model.compact and .9 or 0))*seen,rounding,(theme.contrast and .9 or .20+.12*glow)*seen,theme.contrast and theme.text or theme.rim)
        ui.draw_grip(ass,left,top,right,bottom)
        paint("shell",ass.text)
        if model.backdrop then
            model.backdrop({left*scale,top*scale,right*scale,bottom*scale},rounding*scale,theme.blur,theme.strength,theme.method,seen,nil,nil,theme.shadow)
        end
    end

    -- Moves an item and everything in it to where it is drawn at the moment.
    local function shift(item,x,y)
        local dx,dy=x-item.x,y-item.y
        if dx==0 and dy==0 then return end
        item.x,item.r,item.y,item.b=item.x+dx,item.r+dx,item.y+dy,item.b+dy
        if item.label_right then item.label_right=item.label_right+dx end
        if item.value_right then item.value_right=item.value_right+dx end
        local cover=item.media and item.media.cover
        if cover then cover.x,cover.y=cover.x+dx,cover.y+dy end
    end
    local function carried(item) return carry and carry.moving and carry.key==item.key end
    -- Everything that can be dragged glides to its place when the order changes.
    local function seat_all()
        if not (model.arrange and model.arrange.active(layout.page)) then return end
        for _,group in ipairs({layout.rows,layout.cells}) do
            for _,item in ipairs(group) do
                if item.grab and not carried(item) then
                    local x,y="seat:x:"..item.key,"seat:y:"..item.key
                    if motion.active(x) or motion.active(y) then stale=true end
                    local to_x,to_y=motion.get(x,item.to_x),motion.get(y,item.to_y)
                    if to_x~=item.x or to_y~=item.y then stale=true end
                    shift(item,to_x,to_y)
                end
            end
        end
    end

    -- Where a page or a dropdown is scrolled to. It is rounded to whole pixels of the window, so the
    -- text keeps its shape while it moves.
    local function scrolled(key,area)
        local unit=layout.unit
        return math.floor(math.max(-26,math.min(area.limit+26,motion.get(key)))/unit+.5)*unit
    end
    local function place_bar(area)
        local bar=area.scroll
        if not bar then return end
        local room=bar.finish-bar.start
        local size=math.max(18,room*(area.view_bottom-area.view_top)/area.total)
        bar.travel=room-size
        bar.first=bar.start+bar.travel*math.max(0,math.min(1,area.at/area.limit))
        bar.last=bar.first+size
    end
    local function slide(area,key,items)
        local at=scrolled(key,area)
        local distance=area.at-at
        if distance==0 then return end
        area.at=at
        for _,item in ipairs(items) do
            item.y=item.y+distance
            if item.b then item.b=item.b+distance end
            if item.to_y then item.to_y=item.to_y+distance end
        end
        place_bar(area)
        return distance
    end
    -- Brings the page to where its spring is. Returns true when rows are needed that are not laid out yet.
    local function follow()
        local popup=layout.dropdown
        if popup and popup.limit>0 then
            local distance=slide(popup,"choices",popup.rows)
            if distance then motion.shift("option:y",distance) end
        end
        if layout.limit<=0 then return end
        local distance=slide(layout,"scroll",layout.paged)
        if not distance then return end
        if layout.focus_paged then motion.shift("focus:y",distance); motion.shift("focus:b",distance) end
        for seat in pairs(seats) do if seat:find("^seat:y:") then motion.shift(seat,distance) end end
        local top=math.max(0,math.min(layout.limit,layout.at))
        return top<layout.from or top+layout.view_bottom-layout.view_top>layout.to
    end

    -- With the look of mpv-aura-osd one highlight slides to the row under the pointer, or the one the keyboard is on.
    function ui.draw_mark(ass,content)
        local target
        for _,item in ipairs(layout.rows) do
            if item.fn and not item.button and not item.cells and (hovered==item.key
                or not hovered and item.focused and layout.focus_row and motion.target("focus")>0) then target=item end
        end
        if target then
            -- Measured from the top of the page, so that scrolling doesn't move it.
            local y,b=target.y+layout.at,target.b+layout.at
            if motion.get("mark")<.05 or not motion.has("mark:y") then motion.set("mark:y",y); motion.set("mark:b",b)
            else motion.to("mark:y",y,"glide",.2); motion.to("mark:b",b,"glide",.2) end
            if not motion.has("mark") then motion.set("mark",0) end
        end
        if motion.has("mark") then motion.to("mark",target and 1 or 0,"fade") end
        local lit=motion.get("mark")
        if lit>0 then
            local press=math.max(0,target and motion.get("press:"..target.key) or 0)
            local i=1.6*press
            box(ass,layout.left+layout.m.edge+i,motion.get("mark:y")-layout.at+i,layout.right-layout.m.edge-i,motion.get("mark:b")-layout.at-i,
                theme.line,(theme.alphas.hover+.03+.05*press)*lit*content,layout.m.radius)
        end
        if motion.any() then ui.wake() end
    end

    local function render()
        if (editing and editing.dialog) or not layout then return end
        local open=motion.get("shell")
        if open<=0 and not motion.active("shell") then return end
        ui.dress()
        if (follow() or ui.again) and ui.open and not ui.hidden then ui.draw(ui.again); return end
        draw_shell(open)
        measure_flight()
        local shell=math.max(0,math.min(1,(open-.45)/.5))
        -- While it grows, what is inside waits until there is room for it.
        local filled=math.min((motion.get("right")-motion.get("left"))/(layout.right-layout.left),
            (motion.get("bottom")-motion.get("top"))/(layout.bottom-layout.top))
        local images
        if theme.twin and not (ui.flying or ui.leaving) then
            -- Pictures can't grow with the rest, so they wait.
            shell=ui.entrance().seen
            images=motion.active("shell") and 0 or filled>.96 and 1 or 0
        elseif flight then shell=shell*math.max(0,math.min(1,(filled-.06)/.22))
        else
            images=shell*math.max(0,math.min(1,(filled-.70)/.26))
            if open<1 or model.compact then shell=images end
        end
        shell=shell*math.max(0,math.min(1,motion.get("words",1)))
        local content=shell*math.max(0,math.min(1,motion.get("page",1)))
        local offset=layout.direction*(1-motion.get("page",1))*(theme.twin and 46 or 14)
        seat_all()

        -- What moves right now is left out of the still picture and drawn above it.
        local moving,names={},{}
        for _,group in ipairs({layout.rows,layout.cells,layout.header,layout.footer}) do
            local paged=group==layout.rows or group==layout.cells
            for _,item in ipairs(group) do
                local moves
                if item.cover or paged and not in_view(item,layout) then moves=false
                elseif group==layout.rows then moves=not item.cells and row_moves(item)
                else moves=lifted(item) or item.quick and motion.active("on:"..item.key) end
                if moves then
                    moving[item]=true
                    item.drawn=nil
                    if not paged then names[#names+1]=item.key end
                end
            end
        end
        local function draw_item(ass,group,item)
            local seen=item.dim and .45 or 1
            if carried(item) then
                -- The place it will take is left open.
                box(ass,item.to_x,item.to_y,item.to_x+item.r-item.x,item.to_y+item.b-item.y,theme.accent,.10*content,layout.m.radius,.55*content,theme.accent)
            elseif group==layout.rows then draw_row(ass,item,content*seen,offset)
            else draw_button(ass,item,(group==layout.cells and content or shell)*seen) end
        end
        local state=string.format("%.3f:%.3f:%.2f",shell,content,offset)
        if stale or state~=body_state then
            generation=generation+1
            body_state,fixed_state,stale=state,nil,false
        end
        local m=layout.m
        -- Title, buttons and everything else that stays where it is when the page scrolls.
        names=table.concat(names,"\1")
        if names~=fixed_state then
            local ass=assdraw.ass_new()
            if layout.small then draw_small(ass,layout.small,shell) end
            local title=assdraw.ass_new()
            label(title,layout.title_x+offset,theme.twin and middle(layout.top+m.top/2,20) or layout.top+m.top/2-12,layout.title,20,theme.text,content,nil,true)
            if title.text~="" then ass:new_event(); ass.text=ass.text..title.text end
            ui.title_text=title.text
            for _,group in ipairs({layout.header,layout.footer}) do
                for _,item in ipairs(group) do if not moving[item] then draw_item(ass,group,item) end end
            end
            if layout.hints then
                local x=layout.left+m.edge+4
                for _,hint in ipairs(layout.hints) do
                    local width=measure(hint[1],11,true)+12
                    box(ass,x,layout.hint_y,x+width,layout.hint_y+18,(theme.veil or theme.text),.12*shell,6)
                    label(ass,x+width/2,middle(layout.hint_y+9,11),escape(hint[1]),11,theme.text,.9*shell,8,true)
                    label(ass,x+width+6,middle(layout.hint_y+9,12),escape(hint[2]),12,theme.muted,shell)
                    x=x+width+16+measure(hint[2],12)
                end
            end
            local place=layout.card
            if place then
                place.large_loaded=model.card_images and model.card_images.large_ready and model.card_images.large_ready(place.card.large_image)
                place.small_loaded=model.card_images and model.card_images.small_ready and model.card_images.small_ready(place.card.small_image)
                D.draw_card(ass,place,shell)
            end
            fixed_text,fixed_state=ass.text,names
        end
        -- The rows. Each is drawn the first time it is seen and then only moved.
        local parts={}
        local function part(item,draw)
            if not in_view(item,layout) then return end
            if item.made~=generation or not item.drawn then
                local ass=assdraw.ass_new()
                draw(ass)
                item.drawn,item.made,item.drawn_y=ass.text,generation,item.y
            end
            if item.drawn~="" then parts[#parts+1]=moved(item.drawn,item.y-item.drawn_y) end
        end
        for n,card in ipairs(layout.cards) do
            part(card,function(ass)
                if theme.twin then
                    -- No boxes, as in a menu of mpv-aura-osd. A thin line keeps the groups apart.
                    if n>1 and not card.headed then box(ass,card.x+10,card.y-5,card.r-10,card.y-4,theme.line,.12*content,0) end
                    return
                end
                box(ass,card.x,card.y,card.r,card.b,theme.contrast and theme.row or theme.text,(theme.contrast and .95 or .065)*content,m.radius,
                    theme.contrast and .5*content or nil,theme.contrast and theme.text)
            end)
        end
        for _,group in ipairs({layout.rows,layout.cells}) do
            for _,item in ipairs(group) do
                if not moving[item] and not item.cells then
                    part(item,function(ass)
                        if item.lines then draw_card(ass,item,content)
                        elseif item.cover then
                            cover_box(ass,item.cover,content)
                            label(ass,item.x,item.cover.y+item.cover.h+3,fit(item.title,12,item.r-item.x),12,theme.text,content)
                            progress_bar(ass,item.x,item.cover.y+item.cover.h+22,item.r,item.progress,item.total,content)
                        else draw_item(ass,group,item) end
                    end)
                end
            end
        end
        local text={fixed_text}
        if #parts>0 then text[#text+1]=cut(table.concat(parts,"\n"),layout) end
        ui.page_text=theme.twin and (ui.title_text or "").."\n"..(text[2] or "") or nil
        -- The page before this one moves on while it fades.
        local gone=1-math.max(0,math.min(1,motion.get("page",1)))
        if ui.old_page and gone>.02 then
            local by=-layout.direction*(1-gone)*46
            local function place(tag,x,y) return string.format("\\%s(%.2f,%s)",tag,x+by,y) end
            text[#text+1]=(ui.old_page:gsub("\\(pos)%((%-?[%d%.]+),(%-?[%d%.]+)%)",place):gsub("\\(org)%((%-?[%d%.]+),(%-?[%d%.]+)%)",place)
                :gsub("a&H(%x%x)&",function(a) return string.format("a&H%02X&",math.floor(255-(255-tonumber(a,16))*gone*gone+.5)) end))
        else ui.old_page=nil end
        if layout.scroll then
            local ass=assdraw.ass_new()
            draw_bar(ass,layout.scroll,layout.right-4,.13,(drag and 1 or .8)*shell)
            text[#text+1]=ass.text
        end
        text=table.concat(text,"\n")
        paint("body",edges and cut(text,edges) or text)

        local ass=assdraw.ass_new()
        for _,item in ipairs(layout.rows) do
            local hot=theme.twin and 0 or motion.get("hover:"..item.key)
            if hot>0 and not item.button and not item.cells and item.fn and in_view(item,layout) then
                box(ass,item.x+3,item.y+2,item.r-3,item.b-2,(theme.veil or theme.text),.075*hot*content,layout.m.radius-3)
            end
        end
        if theme.twin then ui.draw_mark(ass,content) end
        for _,item in ipairs(layout.cells) do
            local hot=item.cover and motion.get("hover:"..item.key) or 0
            if hot>0 and in_view(item,layout) then local out=item.lines and 1 or 4
                box(ass,item.x-out,item.y-out,item.r+out,item.b+(item.lines and 1 or 2),(theme.veil or theme.text),.07*hot*content,item.flat and (item.b-item.y)/2+1 or item.lines and 13 or 9,.35*hot*content,(theme.veil or theme.text)) end
        end
        local still=assdraw.ass_new()
        local ringed=motion.get("focus")
        if ringed>0 and not (theme.twin and layout.focus_row) then
            local x,y,r,b=motion.get("focus:x"),motion.get("focus:y"),motion.get("focus:r"),motion.get("focus:b")
            box(layout.focus_paged and ass or still,x,y,r,b,theme.accent,.10*ringed*content,layout.focus_round,.95*ringed*content,theme.accent)
        end
        for _,group in ipairs({layout.rows,layout.cells,layout.header,layout.footer}) do
            local on=(group==layout.rows or group==layout.cells) and ass or still
            for _,item in ipairs(group) do if moving[item] then draw_item(on,group,item) end end
        end
        local inside=cut(ass.text,layout)
        inside=inside..(inside~="" and still.text~="" and "\n" or "")..still.text
        paint("glow",edges and cut(inside,edges) or inside)
        ass=assdraw.ass_new()
        for _,group in ipairs(carry and carry.moving and {layout.rows,layout.cells} or {}) do
            for _,item in ipairs(group) do
                if carried(item) then
                    shift(item,carry.x,carry.y)
                    box(ass,item.x,item.y+7,item.r,item.b+7,"000000",.45*content,layout.m.radius,nil,nil,"\\blur9")
                    box(ass,item.x-2,item.y-2,item.r+2,item.b+2,theme.hint,.96*content,layout.m.radius+2,.7*content,theme.accent)
                    if group==layout.rows then draw_row(ass,item,content,0) else draw_button(ass,item,content) end
                end
            end
        end
        draw_popup(ass,shell)
        local popup=layout.dropdown
        paint("popup",ass.text,popup and grown(theme.twin and .35+.65*motion.get("dropdown") or .72+.28*motion.get("dropdown"),popup.r-24,popup.above and popup.b or popup.y))
        ass=assdraw.ass_new()
        draw_tip(ass,shell)
        paint("hint",ass.text,tooltip and grown(tip_size(),tooltip.from_x,tooltip.from_y))
        show_layers()
        place_images(images or shell)
    end

    -- Everything below the moving parts is drawn again as well.
    local function redraw() stale=true; render() end

    -- Rows the keyboard can land on: not group labels, read-only values or disabled actions.
    local function selectable(row)
        return not row.heading and not row.disabled and (row.run or row.adjust or row.editor or row.cells) ~= nil
    end

    local function stop_animation()
        if animation_timer then animation_timer:kill(); animation_timer=nil end
        late=nil
    end

    local animate
    local function tick()
        local now = mp.get_time()
        -- After a wait, things go on from where they were instead of jumping ahead.
        local dt=math.max(0,math.min(now-(last_tick or now),starting and 1/60 or .05))
        morph(dt)
        motion.step(dt)
        starting=false
        leaning=false
        last_tick=now
        if marquee then
            marquee.at=math.min(marquee.distance,(now-marquee.start)*marquee.speed)
            if marquee.at>=marquee.distance then marquee.done=true end
        end
        for key in pairs(touched) do
            if not motion.active(key) and motion.get(key)==0 then motion.clear(key); touched[key]=nil end
        end
        if not motion.active("hint") and motion.get("hint")==0 and tooltip then
            tooltip=nil
            for _,key in ipairs({"x","y","r","b","text"}) do motion.clear("tip:"..key) end
        end
        if not (motion.active("left") or motion.active("top") or motion.active("right") or motion.active("bottom")) then
            ui.flying=nil
            -- Back inside the edge, a prompt is gone.
            if ui.leaving then motion.set("shell",0) end
        end
        if not ui.open and not motion.active("shell") and not (ui.leaving and motion.get("shell")>0) then
            if ui.leaving then hide_images() end
            ui.leaving=nil
            -- The blur faded out with the panel. It goes first, so that it is never there alone.
            if model.backdrop then model.backdrop() end
            remove_overlay()
            layout=nil
            motion.finish()
        else
            render()
        end
        -- The row that stopped under the pointer lights up.
        if ui.settling and not motion.active("scroll") and not motion.active("choices") then
            ui.settling=nil
            if layout and ui.open and not ui.hidden and not hovered then ui.mouse_moved(nil,{}) end
        end
    end

    local beat
    function animate(going)
        if animation_timer or not (leaning or motion.any() or look.moving() or marquee and not marquee.done) then return end
        -- One picture for every refresh of the display. After a late one the next comes that much sooner.
        local now=mp.get_time()
        local period=1/(model.pace and model.pace.rate() or 60)
        if not going then last_tick,starting=now,true; beat=math.max(beat or 0,now-period) end
        beat=beat+period
        if beat<now-period then beat=now end
        local function frame_due()
            animation_timer,ui.ticking=nil,true
            local before=sending
            tick()
            ui.ticking=nil
            newest=sending-before
            animate(true)
        end
        animation_timer=mp.add_timeout(math.max(0,beat-now),function()
            -- mpv answers once the screen has shown something, so the next picture is made while the last one is on its
            -- way. A third one waits.
            if sending>newest then late=frame_due else frame_due() end
        end)
    end
    -- For what starts to move while it is drawn.
    function ui.wake() if not ui.ticking then animate() end end
    -- Sends one value somewhere. The first time it starts from the given place.
    local function go(key,to,kind,from,precision)
        if from~=nil and not motion.has(key) then motion.set(key,from) end
        motion.to(key,to,kind,precision)
        animate()
    end
    local function touch(key,to,kind)
        touched[key]=true
        go(key,to,kind,0)
    end

    local function clear_hover(immediate)
        if hover_timer then hover_timer:kill(); hover_timer=nil end
        if focus_timer then focus_timer:kill(); focus_timer=nil end
        if hovered then touch("hover:"..hovered,0,"leave") end
        hovered=nil
        if marquee then marquee=nil; stale=true end
        if immediate or motion.get("hint")==0 then
            motion.set("hint",0); tooltip=nil
        else
            go("hint",0,"sink")
            if motion.get("hint")==0 then tooltip=nil end
        end
    end
    -- A page change forgets what the pointer was on, since the same place now holds something else.
    local function forget_pointer()
        clear_hover(true)
        for key in pairs(touched) do motion.clear(key) end
        touched={}
    end

    local function wrap(text, width, size, bold)
        if bold then width=width/bold_scale end
        local space=advance(" ")*size*D.font_scale()
        local lines,line,used = {},"",0
        for word in text:gmatch("%S+") do
            local length=measure(word,size)
            if line~="" and used+length+space>width then
                lines[#lines+1]=line
                line,used="",0
            end
            if length>width then
                for ch in word:gmatch(utf8_char) do
                    local pixels=advance(ch)*size*D.font_scale()
                    if used+pixels>width and line~="" then
                        lines[#lines+1]=line
                        line,used="",0
                    end
                    line,used=line..ch,used+pixels
                end
            else
                if line~="" then line,used=line.." ",used+space end
                line,used=line..word,used+length
            end
        end
        if line~="" then lines[#lines+1]=line end
        return lines
    end

    local function make_tip(target)
        local options = type(target.tip)=="table" and target.tip.options
        local width = math.min(options and 378 or 318,layout.w-24)
        local lines, height = {}, 8
        local widest=0
        local function line(text,x,y,size,color,bold)
            widest=math.max(widest,x+measure(text,size,bold))
            lines[#lines+1]={text=escape(text),x=x,y=y,size=size,color=color,bold=bold}
        end
        for _,value in ipairs(wrap(target.tip_title or target.caption or target.title,width-28,15,true)) do
            line(value,12,height,15,theme.accent,true)
            height=height+19
        end
        if target.value_text then
            for _,value in ipairs(wrap(target.value_text,width-28,14)) do
                line(value,12,height,14,theme.text)
                height=height+18
            end
            height=height+4
        end
        if options then
            line("Options",12,height,12,theme.muted,true)
            height=height+19
            local column = math.min(122,math.floor(width*.39))
            local description_width = width-column-12
            for _,option in ipairs(options) do
                local color = option.selected and theme.accent or theme.text
                local name = option.label:sub(1,1):upper()..option.label:sub(2):gsub("-", " ")
                local indent = option.selected and 15 or 0
                local option_label=wrap(name,column-16-indent,13,true)
                for i,value in ipairs(option_label) do
                    line(value,12+indent,height+(i-1)*16,13,color,true)
                    lines[#lines].current=option.selected and i==1
                end
                local detail = wrap(option.detail,description_width,13)
                for i,value in ipairs(detail) do
                    line(value,column,height+(i-1)*16,13,theme.text)
                end
                height=height+math.max(20,16*math.max(#detail,#option_label)+3)
            end
        elseif target.tip then
            for _,value in ipairs(wrap(target.tip,width-24,14)) do
                line(value,12,height,14,theme.text)
                height=height+18
            end
        end
        height=height+8
        local full=height
        -- Short help gets a small tooltip.
        if not options then width=math.min(width,math.max(120,widest+16)) end
        local max_scroll=0
        local max_height=math.max(80,layout.max_bottom-layout.min_top-4)
        if height>max_height then
            max_scroll=height-max_height+25
            height=max_height
        end
        local space_right = layout.w-layout.right>=width+20
        local space_left = layout.left>=width+20
        local beside = space_right or space_left
        local x = space_right and layout.right+8 or space_left and layout.left-width-8 or
            math.min(layout.left,layout.w-width-12)
        local ceiling = math.max(layout.min_top,layout.max_bottom-height-4)
        local y = target.y
        local from_x,from_y=space_right and layout.right+8 or layout.left-8,(target.y+target.b)/2
        if not beside then
            if layout.bottom+8<=ceiling then y=layout.bottom+8
            elseif layout.top-height-8>=layout.min_top then y=layout.top-height-8
            else y=target.y-height-8 end
        end
        y=math.max(layout.min_top,math.min(y,ceiling))
        -- Next to the card preview there is room below it, or above.
        if beside and on_card(x,y,x+width,y+height) then
            local card=layout.card
            local below,above=card.y+card.h+12,card.y-height-12
            if below<=ceiling then y=below
            elseif above>=layout.min_top then y=above
            elseif layout.max_bottom-below-4>=80 then
                height=layout.max_bottom-below-4
                y,max_scroll=below,math.max(max_scroll,full-height+25)
            end
        end
        if not beside then
            from_x=math.max(x+16,math.min((target.x+target.r)/2,x+width-16))
            from_y=y>=target.y and y or y+height
        end
        return {x=x,y=y,width=width,height=height,beside=beside,from_x=from_x,from_y=from_y,
            key=target.key,lines=lines,max_scroll=max_scroll}
    end

    -- The first tooltip grows out of its row. While one is still there, it glides over to the next row instead.
    local function show_tip(target)
        local there=tooltip and motion.get("hint")>.08
        tooltip=make_tip(target)
        motion.set("tip:scroll",0)
        for key,value in pairs({x=tooltip.x,y=tooltip.y,r=tooltip.x+tooltip.width,b=tooltip.y+tooltip.height}) do
            if there then go("tip:"..key,value,"glide",value,.1) else motion.set("tip:"..key,value) end
        end
        if there then motion.set("tip:text",0); go("tip:text",1,"fade") else motion.set("tip:text",1); motion.set("hint",.1) end
        go("hint",1,"tip")
    end

    local function unbind()
        for _,id in ipairs(keys) do mp.remove_key_binding(id) end
        keys = {}
        mp.disable_key_bindings(mouse_section)
    end

    local function bind(key, fn, opts)
        local id = "rich_presence_"..name.."_"..key
        local run=fn
        if not key:match("^any") then fn=function(event)
            if not ui.keyed then ui.keyed=true; stale=true end
            run(event)
        end end
        mp.add_forced_key_binding(key,id,fn,opts)
        keys[#keys+1] = id
    end

    local function cancel_dropdown_timer()
        if dropdown_timer then dropdown_timer:kill(); dropdown_timer=nil end
    end

    function ui.close()
        if not ui.open then return end
        ui.open,ui.hidden,ui.caller=false,nil,nil
        if model.moved then model.moved() end
        ui.keyboard,ui.shots=nil,nil
        if shots_timer then shots_timer:kill(); shots_timer=nil end
        frame.drop()
        ui.dismiss_choices(false)
        if editing and editing.dialog and input.terminate then input.terminate() end
        forget_pointer()
        if refresh_timer then refresh_timer:kill(); refresh_timer=nil end
        mp.unobserve_property(ui.resized)
        mp.unobserve_property(ui.mouse_moved)
        unbind()
        -- The panel opens on its first page again, or on the last section if that is what was chosen.
        ui.resume=nil
        local sections={}
        for _,name in ipairs(model.sections or {}) do sections[name]=true end
        for i=#ui.stack+1,1,-1 do
            local name=i>#ui.stack and ui.page or ui.stack[i]
            if sections[name] then ui.resume=name; break end
        end
        if editing and editing.cursor then typing.finish(editing) end
        ui.stack,ui.hits,pressed,editing,drag,dropdown,slider_drag = {},{},nil,nil,nil,nil,nil
        local place=layout and {left=motion.get("left"),top=motion.get("top"),right=motion.get("right"),bottom=motion.get("bottom"),round=motion.get("round",18)}
        if model.closed(place) then
            -- Another prompt grows out of this place, so this one goes at once.
            remove_overlay()
            layout=nil
            motion.reset()
        end
        if layout and next(overlays) then
            motion.set("page",1)
            local seed=model.compact and not theme.twin and motion.has("left") and edge_seed(layout,layout.w,layout.h)
            if seed then
                -- The way it came: it shrinks towards the edge and slips back inside.
                ui.leaving=true
                for key,value in pairs(seed) do go(key,value,"sink",nil,.4) end
                if motion.active("left") or motion.active("top") then render() else ui.leaving=nil; motion.set("shell",0) end
            else
                go("shell",0,model.compact and "sink" or "away")
                if motion.active("shell") then render() end
            end
        end
        if not ui.leaving then hide_images() end
        if not motion.active("shell") and not ui.leaving then
            stop_animation()
            -- The blur faded out with the panel. It goes first, so that it is never there alone.
            if model.backdrop then model.backdrop() end
            remove_overlay()
            layout=nil
            motion.reset()
        end
    end

    -- Leaves the screen at once and says where it was, so another prompt can take its place and grow from there.
    -- It keeps its page, and comes back with ui.show(nil, place).
    function ui.vanish()
        if not ui.open or ui.hidden then return end
        local place=layout and {left=motion.get("left"),top=motion.get("top"),right=motion.get("right"),bottom=motion.get("bottom"),round=motion.get("round",18)}
        ui.dismiss_choices(false)
        if editing and stop_edit then stop_edit(false) end
        ui.hidden=true
        if model.moved then model.moved() end
        forget_pointer()
        if refresh_timer then refresh_timer:kill(); refresh_timer=nil end
        mp.unobserve_property(ui.resized)
        mp.unobserve_property(ui.mouse_moved)
        unbind()
        stop_animation()
        hide_images()
        remove_overlay()
        layout=nil
        motion.reset()
        return place or {}
    end
    -- Where it is right now, for the panel and the prompts to keep out of each other's way.
    function ui.bounds()
        if ui.open and not ui.hidden and layout then return {left=layout.left,top=layout.top,right=layout.right,bottom=layout.bottom} end
    end

    -- The same in window pixels.
    function ui.box()
        local at=ui.bounds()
        return at and {at.left*scale,at.top*scale,at.right*scale,at.bottom*scale}
    end

    local function show_page(page, direction)
        ui.dismiss_choices(false)
        if editing and stop_edit then stop_edit(false) end
        if model.changed then model.changed() end
        if layout then layout.direction=direction end
        ui.page=page
        pressed,drag,slider_drag=nil,nil,nil
        forget_pointer()
        ui.old_page=theme.twin and not motion.still() and ui.page_text or nil
        motion.set("page",theme.twin and 0 or .15)
        motion.set("mark",0)
        go("page",1,"turn")
        model.refresh()
        ui.draw()
    end

    function ui.push(page)
        ui.stack[#ui.stack+1] = ui.page
        show_page(page,1)
    end

    function ui.back(force)
        if dropdown then ui.dismiss_choices(); return end
        -- The model can hold the page, for example to ask about unapplied edits.
        if not force and model.before_leave and model.before_leave(ui.page)==false then return end
        local page = table.remove(ui.stack)
        if page then show_page(page,-1); return end
        local caller=ui.caller
        ui.close()
        if caller then caller() end
    end

    function ui.dismiss_choices(redrawn)
        if not dropdown then return end
        cancel_dropdown_timer()
        dropdown=nil
        if layout then layout.dropdown=nil end
        motion.set("dropdown",0); motion.clear("option"); motion.clear("option:y")
        pressed,drag=nil,nil
        clear_hover(true)
        if redrawn~=false then ui.draw() end
    end

    function ui.choose(id, entries, on_select)
        if dropdown and dropdown.id==id then ui.dismiss_choices(); return end
        ui.dismiss_choices(false)
        local focus
        for i,entry in ipairs(entries) do
            if not entry.disabled and (not focus or entry.selected) then focus=i end
        end
        dropdown={id=id,entries=entries,on_select=on_select,focus=focus or 1,offset=0,reveal=true,mouse=pointer_action==true}
        pressed,drag=nil,nil
        clear_hover(true)
        -- The page stops where it is, so the list stays next to its row.
        local mem=ui.memory[ui.page]
        if layout and mem then
            if motion.active("scroll") then mem.offset=math.max(0,math.min(layout.limit,layout.at)) end
            if not pointer_action then mem.reveal=true end
        end
        motion.set("choices",0)
        motion.set("dropdown",.1)
        go("dropdown",1,"tip")
        ui.draw()
    end

    local function choose_entry(index)
        local open=dropdown
        local entry=open and open.entries[index]
        if not entry or entry.disabled then return end
        ui.dismiss_choices(false)
        open.on_select(entry.value)
        ui.draw()
    end

    -- Puts the selection highlight on its row. It glides there unless the page is new.
    local function place_focus(jump)
        local target
        for _,group in ipairs({layout.rows,layout.header,layout.footer}) do
            for _,item in ipairs(group) do
                if item.focused then
                    target=item.cells and item.cells[item.cell] or item
                    layout.focus_paged=group==layout.rows
                end
            end
        end
        -- Where things are arranged, the buttons at the bottom work on the selected one, so it always shows.
        local arranging=model.arrange and model.arrange.active(ui.page) and not (carry and carry.moving)
        local shown=target and (ui.keyed or arranging) and not editing and 1 or 0
        if target then
            local row=not (target.button or target.cell or target.round)
            local out=row and -2 or 3
            layout.focus_row=row
            layout.focus_round=row and layout.m.radius-2 or target.quick and 16 or target.cover and 10 or (target.round or 11)+3
            for axis,value in pairs({x=target.x-out,y=target.y-out,r=target.r+out,b=target.b+out}) do
                if jump or motion.get("focus")==0 or not motion.has("focus:"..axis) then motion.set("focus:"..axis,value)
                else go("focus:"..axis,value,"glide",value,.1) end
            end
        end
        go("focus",shown,"fade",shown)
    end

    -- Again is for the same rows in another size.
    function ui.draw(again)
        if not ui.open or ui.hidden or (editing and editing.dialog) then return end
        local small=model.small and model.small(ui.page)
        local rows=small and {} or again and layout and layout.page==ui.page and ui.laid_rows or model.rows(ui.page)
        ui.laid_rows=rows
        -- Rows can share an id, such as search results with the same title. Number the repeats
        -- so focus returns to the row that was picked after the page is rebuilt.
        local seen={}
        for _,row in ipairs(rows) do
            if row.id~=nil then
                local id,n=row.id,1
                while seen[id] do n=n+1; id=tostring(row.id).." #"..n end
                row.id=id
                seen[id]=true
            end
        end
        if editing then
            local found=false
            for i,row in ipairs(rows) do
                if row.id==editing.id then
                    rows[i]={id=row.id,label=editing.prompt,editor=true,search=row.search}
                    found=true
                    break
                end
            end
            if not found then rows[#rows+1]={id=editing.id,label=editing.prompt,editor=true} end
        end
        local mem = ui.memory[ui.page] or {focus=1}
        ui.memory[ui.page]=mem
        if mem.id then
            for i,row in ipairs(rows) do
                if row.id==mem.id then
                    -- Rows added or removed above keep the focused row in view.
                    if i~=mem.focus then mem.reveal=true end
                    mem.focus=i; break
                end
            end
        end
        mem.focus=math.max(1,math.min(#rows,mem.focus))
        if rows[mem.focus] and not selectable(rows[mem.focus]) then
            -- A page opens on its first row the keyboard can use, such as Confirm on a confirmation.
            local i=mem.focus
            while rows[i] and not selectable(rows[i]) do i=i+1 end
            if not rows[i] then i=mem.focus; while rows[i] and not selectable(rows[i]) do i=i-1 end end
            if rows[i] then mem.focus=i end
        end
        mem.id=rows[mem.focus] and rows[mem.focus].id
        local save_row
        for _,row in ipairs(rows) do if row.footer then save_row=row end end
        local w,h,factor = dimensions()
        if not w then
            hide_images()
            if model.backdrop then model.backdrop() end
            if layout then
                forget_pointer()
                mp.set_mouse_area(0,0,0,0,mouse_section)
                ui.hits,layout={},nil
                remove_overlay()
            end
            local lines={named(ui.page)}
            for i,row in ipairs(rows) do lines[#lines+1]=(i==mem.focus and "> " or "  ")..row.label
                if row.cells then
                    local names={}
                    for n,cell in ipairs(row.cells) do names[n]=n==ui.cell(row) and "["..cell.label.."]" or cell.label end
                    lines[#lines]=(i==mem.focus and "> " or "  ")..table.concat(names,"  ")
                end
            end
            if dropdown then
                lines[#lines+1]=dropdown.id
                for i,entry in ipairs(dropdown.entries) do
                    lines[#lines+1]=(i==dropdown.focus and "> " or "  ")..
                        (entry.selected and "✓ " or "")..entry.label..(entry.disabled and " (unavailable)" or "")
                end
            end
            if small then lines[1]=small.text end
            if model.compact and model.footer and model.footer() then lines[#lines+1]=model.footer().." · Esc" end
            local frame=table.concat(lines,"\n")
            if not ui.terminal then ui.old_term=mp.get_property("term-status-msg","") end
            if frame~=last_terminal then mp.set_property("term-status-msg",frame); last_terminal=frame end
            ui.terminal=true
            return
        end
        if ui.terminal then
            mp.set_property("term-status-msg",ui.old_term)
            ui.terminal,last_terminal=false,nil
        end
        scale=factor
        stale,ui.again,ui.blurred=true,nil,theme.blur
        local m={}
        for key,value in pairs(look.value().m) do m[key]=value end
        local left,right,position,min_top,max_bottom,place_now,room = columns(w,h)
        local text
        -- A line in a prompt has the size of the text in those of mpv-aura-osd.
        local words=theme.twin and 15 or 14
        if small then
            -- As wide as its words, within the window.
            local actions=0
            for _,action in ipairs(small.actions or {}) do actions=actions+measure(action.label,13,true)+30 end
            local around=(small.glyph and 42 or 18)+actions+(small.close and 40 or 16)
            local width=math.min(w-24,math.max(120,measure(small.text,words,true)+8+around))
            text=fit(small.text,words,width-around,true)
            local middle_x=place_now.x and room.left+(room.right-room.left)*place_now.x/1000 or (left+right)/2
            if position:match("%-right$") then left=right-width
            elseif position:match("%-left$") then right=left+width
            else left=math.max(12,math.min(middle_x-width/2,w-12-width)); right=left+width end
            m.top,m.shell=0,theme.twin and m.shell*22/18 or theme.radius and theme.radius<8 and theme.radius or 21
        end
        local inner=right-left-2*m.edge
        local foot_text=not small and model.compact and model.footer and model.footer()
        local arrange=not small and not editing and model.arrange and model.arrange.active(ui.page) and model.arrange
        local buttons=not small and (editing and not editing.live or foot_text or save_row or arrange)
        local hints=not buttons and ui.keyed and model.hints and model.hints(ui.page)
        local foot=small and 0 or buttons and 44 or hints and 34 or m.edge
        local fixed=model.sizable and place_now.height and math.min(frame.height(place_now,h),room.bottom-min_top)
        local most=fixed or math.min(h*(model.compact and .76 or .82)-min_top,max_bottom-min_top)
        -- The drawn card goes beside the panel. Without room there it goes below the rows, as long as a few of them
        -- still fit. It gets a little smaller before it is left out.
        local preview
        local shown_card=not small and not model.compact and not editing and model.card_preview and model.card_preview(ui.page)
        if shown_card then
            local wanted=ui.card_scale or 1
            local function try(k,inside)
                local width,art=D.card_size(shown_card,k)
                local tall_card=D.card_height(shown_card,k)
                local space_right=w-right>=width+24
                if inside then
                    if width>inner or most-m.top-foot-tall_card-8<m.step*3 then return end
                    foot=foot+tall_card+8
                elseif not (space_right or left>=width+24) or tall_card>max_bottom-min_top then return end
                preview={card=shown_card,k=k,w=width,h=tall_card,art=art,inside=inside,right=space_right}
                return true
            end
            for _,inside in ipairs({false,true}) do
                for _,part in ipairs({1,.9,.8,.7}) do
                    if not preview and wanted*part>=.7 then try(wanted*part,inside) end
                end
            end
        end
        local available=math.max(m.step*2,most-m.top-foot)

        -- Every row has its own height, and a gap above it where a new card starts.
        local tall,gaps,places,parts={},{},{},{}
        local function in_card(row)
            return row.inside or not (row.grab or row.heading or row.cells or row.primary or row.button or row.plain or row.search)
        end
        for i,row in ipairs(rows) do
            local before=rows[i-1]
            if row.heading then tall[i],gaps[i]=m.head,before and 2 or 0
            else
                if row.cells then
                    -- Buttons of the row above share its card, with a margin around them.
                    -- The highlight of that row goes down to its edge, so they keep some distance from it.
                    local margin,above=row.inside and 10 or 0,row.inside and (theme.twin and 7 or 4) or 0
                    tall[i],places[i]=cell_layout(row,inner-margin*2,available,m)
                    for _,place in ipairs(places[i]) do place.x,place.y=place.x+margin,place.y+above end
                    tall[i]=tall[i]+margin+above
                elseif row.plain then tall[i]=21
                elseif row.button or row.primary then tall[i]=m.chip+4
                else
                    tall[i]=m.step*(row.span or 1)
                    if row.options then
                        local widths,total,below=segments(row,inner)
                        if widths then
                            parts[i]={widths=widths,total=total,below=below}
                            if below then tall[i]=m.step+m.chip+3 end
                        end
                    end
                end
                gaps[i]=not before and 0 or before.heading and 0
                    or in_card(row) and in_card(before) and 0 or row.plain and before.plain and 0 or m.gap
            end
        end
        -- Where each row starts when the page is not scrolled.
        local total,starts=0,{}
        for i=1,#rows do
            starts[i]=total+(i>1 and gaps[i] or 0)
            total=starts[i]+tall[i]
        end
        local limit=small and 0 or math.max(0,total-available)
        mem.offset=math.max(0,math.min(limit,mem.offset or 0))
        if mem.reveal then
            -- As little as needed to see the whole row, with the label above it.
            local first=mem.focus
            if rows[first-1] and rows[first-1].heading then first=first-1 end
            if starts[first] then
                mem.offset=math.min(starts[first],math.max(mem.offset,starts[mem.focus]+tall[mem.focus]-available))
            end
            mem.offset=math.max(0,math.min(limit,mem.offset))
            mem.reveal=nil
        end
        local unit=math.floor(h)/(h*factor)
        local same=layout and layout.page==ui.page
        if not same or limit<=0 or dropdown or not motion.has("scroll") then motion.set("scroll",mem.offset)
        elseif motion.target("scroll")~=mem.offset then
            -- Something far away is not passed in full. The page arrives from close by.
            local from,far=motion.get("scroll"),available*1.5
            if math.abs(mem.offset-from)>far then motion.set("scroll",mem.offset+(from<mem.offset and -far or far)) end
            go("scroll",mem.offset,"scroll",nil,.3)
        end
        local at=limit>0 and math.floor(math.max(-26,math.min(limit+26,motion.get("scroll")))/unit+.5)*unit or 0
        if same and layout.at and layout.at~=at then
            local distance=layout.at-at
            if layout.focus_paged then motion.shift("focus:y",distance); motion.shift("focus:b",distance) end
            for seat in pairs(seats) do if seat:find("^seat:y:") then motion.shift(seat,distance) end end
        end
        -- Rows outside of the view are laid out too, so there is something to scroll to.
        local from=limit>0 and math.max(0,math.min(at,mem.offset)-available) or 0
        local to=limit>0 and math.min(total,math.max(at,mem.offset)+available*2) or total
        local shown=small and (theme.twin and 44 or 42) or fixed and available or total>available and available or math.max(m.step,total)
        local height=m.top+shown+foot
        local top = position:match("^bottom%-") and math.max(min_top,max_bottom-height) or min_top
        if position=="center" then top=math.max(min_top,math.min((h-height)/2,max_bottom-height)) end
        if place_now.x then top=frame.down(place_now,room,height) or top end
        local bottom = top+height
        local bounds = {math.floor(left*scale),math.floor(top*scale),math.ceil(right*scale),math.ceil(bottom*scale)}
        local previous = layout
        local bounds_key = table.concat(bounds,":")
        if not previous or previous.bounds~=bounds_key or previous.page~=ui.page then
            -- The panel stretches to its new size instead of jumping, except when the window itself changed.
            local from=not previous and ui.from
            if from and from.left then
                for key,value in pairs(from) do motion.set(key,value) end
                previous={w=math.floor(w),h=math.floor(h),position=position,page=ui.page,direction=1}
            end
            ui.from=nil
            ui.flying=ui.flying or not layout
            local seed,kinds
            if not previous and model.compact and not theme.twin then
                seed,kinds=edge_seed({left=left,top=top,right=right,bottom=bottom},math.floor(w),math.floor(h))
                for key,value in pairs(seed) do motion.set(key,value) end
                previous={w=math.floor(w),h=math.floor(h),position=position,page=ui.page,direction=1}
            end
            local jump=not previous or frame.dragging() or previous.w~=math.floor(w) or previous.h~=math.floor(h)
            for key,value in pairs({left=left,top=top,right=right,bottom=bottom}) do
                if jump then motion.set(key,value) else go(key,value,kinds and kinds[key] or "panel",value,.1) end
            end
            if jump or look.moving() then motion.set("round",m.shell) else go("round",m.shell,"glide",m.shell,.1) end
            if not (motion.active("left") or motion.active("top") or motion.active("right") or motion.active("bottom")) then ui.flying=nil end
            -- While only the look changes, a button that is held stays held.
            if not look.moving() then clear_hover(true); pressed=nil end
        end
        local home=ui.page=="Menu"
        local back=not model.compact and (#ui.stack>0 or ui.caller~=nil)
        layout = {w=math.floor(w),h=math.floor(h),left=left,top=top,right=right,bottom=bottom,m=m,position=position,
            min_top=min_top,max_bottom=max_bottom,title_x=left+m.edge+(back and (theme.twin and 38 or 40) or m.indent or 5),words=words,
            page=ui.page,direction=previous and previous.direction or 1,focus_round=m.radius,
            -- The blur shader draws the shadow too, softer and for less.
            glass=model.backdrop and theme.blur and (theme.method=="frosted" or theme.method=="aura") and (not model.blur_works or model.blur_works()),
            bounds=bounds_key,focus=mem.id,rows={},header={},footer={},cells={},covers={},cards={},
            unit=unit,at=at,limit=limit,total=total,from=from,to=to,view_top=top+m.top,view_bottom=top+m.top+shown,paged={}}
        layout.title=small and "" or fit(editing and not editing.live and editing.prompt or (home and "Rich Presence" or named(ui.page)),20,right-layout.title_x-(model.compact and 42 or 50),true)
        if model.moved then model.moved() end
        ui.hits={}
        local paging
        -- Everything that scrolls with the page is in one list.
        local function paged(part) layout.paged[#layout.paged+1]=part; return part end
        local function hit(group,x,y,r,b,id,key,fn,title,tip)
            local item={x=x,y=y,r=r,b=b,id=id,key=key,fn=fn,title=title,tip=tip}
            group[#group+1]=item
            ui.hits[#ui.hits+1]=item
            if paging then item.paged=true; layout.paged[#layout.paged+1]=item end
            return item
        end
        local pane=left+m.edge
        local edge=right-m.edge
        local y
        local first,last=1,#rows
        while first<last and starts[first]+tall[first]<=from do first=first+1 end
        while last>first and starts[last]>=to do last=last-1 end
        local card
        if small then
            local x=right-(small.close and 40 or 12)
            for i=#(small.actions or {}),1,-1 do
                local action=small.actions[i]
                local width=measure(action.label,13,true)+22
                local button=hit(layout.cells,x-width,top+8,x,bottom-8,"small","small:"..i,action.run,action.label,action.tip)
                button.primary=action.primary
                x=x-width-8
            end
            layout.small={x=left,y=top,b=bottom,text=text,text_x=left+(small.glyph and 42 or 18),glyph=small.glyph,tone=small.tone}
            last=0
        end
        paging=true
        for i=first,last do
            local row=rows[i]
            y=top+m.top+starts[i]-at
            local base=y+tall[i]
            local mid=(y+base)/2
            if in_card(row) then
                if card and i>first and gaps[i]==0 and in_card(rows[i-1]) then card.b=base
                else card=paged({x=pane,y=y,r=edge,b=base,headed=i>1 and rows[i-1].heading}); layout.cards[#layout.cards+1]=card end
            end
            local key="row:"..(row.id or i)
            local item,step
            if row.stepper then
                local controls={}
                local number=math.max(40,measure(row.label:match("   (.+)$") or "",15)+12)
                for _,button in ipairs({{-1,"−","Decrease by one.",edge-68-number,edge-38-number},
                    {1,"+","Increase by one.",edge-38,edge-8}}) do
                    hit(controls,button[4],y,button[5],base,i,key..button[2],
                        function() row.adjust(button[1]) end,button[2],button[3].." Nothing is sent until you apply it.")
                end
                item=hit(layout.rows,pane,y,edge,base,i,key,row.run,row.label,row.tip)
                item.stepper,item.note,item.changed=controls,row.note,row.changed
            elseif row.slider and not row.editor then
                local s=row.slider
                local low=s.min or 0
                local first,finish=pane+(m.indent or 14)+8+math.max(56,measure(row.label:match("^(.-)   ") or "",15)+8),edge-98
                if theme.twin then finish=edge-60; first=math.max(first,finish-124) end
                -- The whole height of the row takes the pointer, not only the thin track.
                local track=hit({},first-8,y,finish+8,base,i,key..":track",function() end,row.label,row.tip)
                track.slide=function(at)
                    s.set(math.floor((low+math.max(0,math.min(1,(at-first)/(finish-first)))*(s.max-low))/s.step+.5)*s.step)
                end
                item=hit(layout.rows,pane,y,edge,base,i,key,row.run,row.label,row.tip)
                item.slider={first=first,last=finish,value=s.value,was=s.was,min=low,max=s.max,text=s.text}
                item.changed=row.changed
            elseif row.cells then
                local cells={}
                for n,cell in ipairs(row.cells) do
                    local place=places[i][n]
                    local x=pane+place.x
                    local part=hit(layout.cells,x,y+place.y,x+place.w,y+place.y+place.h,i,"row:"..(cell.id or key.."/"..n),
                        cell.run,cell.label,cell.tip or row.tip)
                    part.cell,part.row,part.selected,part.dropdown=n,row,cell.selected,cell.dropdown
                    part.disabled,part.primary,part.grab,part.dim=not cell.run,cell.primary,cell.grab,cell.dim
                    if row.cards then
                        local size=place.h-16
                        part.cover={url=cell.cover,kind=cell.kind,x=x+8,y=part.y+8,w=cell.kind=="square" and size*.8 or size/1.5,h=cell.kind=="square" and size*.8 or size}
                        part.badge,part.aside,part.lines=cell.badge,cell.aside,{}
                        local space=part.r-part.cover.x-part.cover.w-20
                        -- The name gets two lines, everything else one.
                        local lines=wrap(cell.label,space,14,true)
                        if #lines>2 then lines[2]=lines[2].." "..lines[3] end
                        for i=1,math.min(2,#lines) do part.lines[i]={text=fit(lines[i],14,space,true),size=14,bold=true} end
                        if row.list then
                            -- One pill per title: the name on top, everything else on the line below it.
                            part.flat=true
                            part.cover.x,part.cover.y=x+14,part.y+6
                            part.cover.h=place.h-12
                            part.cover.w=cell.kind=="square" and part.cover.h or part.cover.h/1.5
                            local room=part.r-part.cover.x-part.cover.w-(cell.badge and measure(cell.badge,12,true)+16 or 0)-38
                            part.lines={{text=fit(cell.label,14,room,true),size=14,bold=true},
                                {text=fit(table.concat(cell.details or {}," · "),12,room),size=12}}
                        else for _,detail in ipairs(cell.details or {}) do
                            if #part.lines<(cell.badge and 4 or 5) then part.lines[#part.lines+1]={text=fit(detail,12,space),size=12} end end end
                        layout.covers[#layout.covers+1]=paged(part.cover)
                    end
                    if row.quick then
                        part.quick,part.glyph,part.sub,part.on=true,cell.glyph,cell.sub,cell.on
                        go("on:"..part.key,cell.on and 1 or 0,"slide",cell.on and 1 or 0)
                    end
                    if row.tiles then
                        part.cover={url=cell.cover,x=x,y=part.y,w=place.w,h=place.w*1.5}
                        part.progress,part.total=cell.progress,cell.total
                        part.value_text=cell.detail
                        layout.covers[#layout.covers+1]=paged(part.cover)
                    end
                    cells[n]=part
                end
                item={x=pane,y=y,r=edge,b=base,id=i,key=key,title=row.label,tip=row.tip,cells=cells,cell=ui.cell(row)}
                paged(item)
                layout.rows[#layout.rows+1]=item
            else
                if row.media and row.media.step then
                    step=hit({},edge-56,mid-15,edge-10,mid+15,i,key..":step",row.media.step,"+1",row.media.step_tip)
                    step.size=14
                end
                local segment
                if parts[i] then
                    local part=parts[i]
                    segment={r=edge-(part.below and 10 or 8),below=part.below}
                    segment.x=segment.r-part.total
                    segment.y,segment.b=mid-m.chip/2+1,mid+m.chip/2-1
                    if part.below then segment.y,segment.b=base-m.chip-6,base-8 end
                    paged(segment)
                    local extra,x=0,segment.x+3
                    for _,width in ipairs(part.widths) do extra=extra+width end
                    extra=(part.total-6-extra)/#part.widths
                    for n,option in ipairs(row.options) do
                        local width=part.widths[n]+extra
                        hit(segment,x,segment.y,x+width,segment.b,i,key.."="..n,
                            not option.disabled and not option.selected and function() row.pick(option.value) end or nil,option.label,option.detail)
                        if option.selected then segment.at=segment[n] end
                        x=x+width
                    end
                    segment.at=segment.at or {x=segment.x+3,r=segment.x+3}
                    go("seg:"..key..":x",segment.at.x,"slide",segment.at.x,.1)
                    go("seg:"..key..":r",segment.at.r,"slide",segment.at.r,.1)
                    if segment.at.r==segment.at.x then motion.set("seg:"..key..":x",segment.x+3); motion.set("seg:"..key..":r",segment.x+3) end
                end
                item=hit(layout.rows,pane,y,edge,base,i,key,not row.disabled and row.run or nil,row.label,row.tip)
                item.segments=segment
            end
            item.focused,item.disabled,item.primary,item.toggle,item.adjust,item.plain = mem.focus==i and not row.heading,row.disabled,row.primary,row.toggle,row.adjust,row.plain
            item.button=(row.button or row.primary) and not row.cells or nil
            item.grab,item.dim,item.head=row.grab,row.dim,row.head
            item.editor,item.dropdown,item.heading,item.status=row.editor,row.dropdown,row.heading,row.status
            if row.search then
                item.search,item.empty=true,row.empty
                if editing and editing.value~="" or not editing and not row.empty then
                    item.erase=hit({},edge-34,mid-14,edge-6,mid+14,"erase","search:erase",function()
                        if editing and editing.live then editing.live(""); stop_edit(false) end
                        if model.erase then model.erase() end
                    end,"Clear","Clear the search.")
                end
            end
            item.change,item.opens=row.change,row.opens
            if item.toggle~=nil then go("on:"..key,item.toggle and 1 or 0,"slide",item.toggle and 1 or 0) end
            if row.media then
                local media=row.media
                local size=tall[i]-14
                item.media={cover={url=media.cover,kind=media.kind,x=item.x+8,y=y+7,w=media.kind=="square" and size or size/1.5,h=size},step=step,detail=media.detail,extra=media.extra,
                    extra_state=media.extra_state,progress=media.progress,total=media.total,large=media.large}
                layout.covers[#layout.covers+1]=paged(item.media.cover)
            end
            local title,value=row.label:match("^(.-)   (.+)$")
            if row.heading then title,value=nil,nil end
            item.caption,item.value_text,item.link=title or row.label,value,row.link
            if item.stepper or item.slider or item.media or item.cells or item.segments then value=nil end
            if not item.cells then item.glyph=row.glyph end
            -- An arrow only where a row opens a page; dropdowns and links get their own.
            item.icon=not row.disabled and not item.button and not item.segments and row.toggle==nil and not row.heading and not item.cells and
                row.search==nil and (row.link and "external" or row.expanded and "up" or row.dropdown and "down" or row.opens and "right") or nil
            item.action=item.fn~=nil and not item.grab and not item.icon and not row.adjust and not row.stepper and row.toggle==nil and not item.button
                and not item.media and not item.slider and not item.segments
            if item.button then item.title,item.size=title or row.label,14 end
            if row.search then item.accented=false end
            local label_left=item.x+(row.plain and (m.indent or 5) or (item.glyph or row.search) and (theme.twin and 42 or 40) or m.indent or 14)
            local inset=row.avatar and 58 or item.icon and 35 or m.indent or 14
            item.label_right=item.r-inset
            if row.toggle~=nil then item.label_right=item.r-54
            elseif item.segments and not item.segments.below then item.label_right=item.segments.x-8
            elseif value then
                item.value_right=item.label_right
                local space=item.value_right-label_left-12
                local title_width=measure(title,15)+6
                local size=theme.twin and not row.change and 13 or 14
                local value_width=measure(value,size)+4+(row.status and 17 or row.change and 18 or 0)
                local value_space=math.min(value_width,space-math.min(title_width,math.floor(space*.48)))
                item.label_right=item.value_right-value_space-12
                item.value=display(value,size,value_space)
            end
            item.accented=item.action and not value and not row.search
            item.display=display(item.caption,15,item.label_right-label_left-6)
            if item.media then
                local media=item.media
                item.display=display(row.media.title,media.large and 18 or 15,(step and step.x-10 or item.r-12)-(media.cover.x+media.cover.w+12),true)
                item.icon,item.tip_title=nil,row.media.title
            end
            if row.avatar then layout.avatar=paged({url=row.avatar,x=item.r-57,y=mid-12,size=24}) end
        end
        paging=nil

        local function round(key,cx,glyph,fn,title,tip)
            local button=hit(layout.header,cx-14,top+m.top/2-15,cx+14,top+m.top/2+13,key,key,fn,title,tip)
            button.glyph,button.round=glyph,14
            return button
        end
        if back and not (editing and not editing.live) then round("back",pane+(theme.twin and 18 or 16),"back",ui.escape,"Back","Return to the previous page.") end
        if small then
            if small.close then
                local button=hit(layout.header,right-35,top+7,right-7,bottom-7,"close","close",ui.close,"Close",small.close_tip)
                button.glyph,button.round="close",14
            end
            if small.run then hit({},left,top,right,bottom,"small","small:body",small.run,small.text,small.tip) end
        elseif not editing or editing.live then
            round("close",edge-14,"close",model.compact and ui.close or ui.shut,"Close",
                model.compact and (model.close_tip or "Dismiss this prompt and keep the update for later.") or "Close the panel.")
            local extra=not editing and model.header_button and model.header_button(ui.page)
            if extra then round("header",edge-48,extra.glyph,extra.run,extra.label,extra.tip) end
        end
        local function foot_button(x,r,key,fn,title,tip)
            local button=hit(layout.footer,x,bottom-37,r,bottom-9,key,key,fn,title,tip)
            button.size=14
            return button
        end
        local half=(pane+edge)/2
        if editing and not editing.live then
            foot_button(pane,half-4,"cancel",function() stop_edit(false) end,"Cancel","Discard this edit.")
            foot_button(half+4,edge,"save",function() stop_edit(true) end,"Done","Use the entered value.").primary=true
        elseif arrange then
            local foot_buttons=arrange.foot()
            local width=(edge-pane+8)/#foot_buttons
            for i,entry in ipairs(foot_buttons) do
                local button=foot_button(pane+(i-1)*width,pane+i*width-8,"arrange:"..i,entry.run,entry.label,entry.tip)
                button.primary,button.disabled=entry.primary,not entry.run
            end
        elseif foot_text then
            foot_button(pane,edge,"later",model.footer_run or ui.close,foot_text..((ui.keyboard or model.quiet) and "" or " · Tab for keys"),
                model.footer_tip or "Keep this update for later and let mpv continue.")
        elseif save_row then
            -- Save stays in view while a long entry scrolls.
            foot_button(pane,half-4,"leave",ui.escape,"Back","Return to the previous page. Your edits stay here until the panel closes.")
            foot_button(half+4,edge,"apply",save_row.run,save_row.footer,save_row.tip).primary=true
        elseif hints then layout.hints,layout.hint_y=hints,bottom-27 end

        if arrange then
            local still=not previous or previous.bounds~=bounds_key or previous.page~=ui.page
            for _,group in ipairs({layout.rows,layout.cells}) do
                for _,item in ipairs(group) do
                    if item.grab then
                        item.to_x,item.to_y=item.x,item.y
                        for axis,value in pairs({x=item.x,y=item.y}) do
                            local seat="seat:"..axis..":"..item.key
                            seats[seat]=true
                            if carried(item) then motion.clear(seat)
                            elseif still then motion.set(seat,value)
                            else go(seat,value,"slide",value,.2) end
                        end
                    end
                end
            end
        elseif next(seats) then
            for seat in pairs(seats) do motion.clear(seat) end
            seats,carry={},nil
        end

        if limit>0 then
            layout.scroll={start=top+m.top+4,finish=top+m.top+shown-4}
            place_bar(layout)
        end
        if dropdown then
            local anchor
            for _,group in ipairs({layout.rows,layout.cells}) do
                for _,item in ipairs(group) do
                    if item.key=="row:"..dropdown.id and ui.seen(item) then anchor=item end
                end
            end
            if anchor then
                local step, pad, gap = 30, 6, 4
                local capacity=math.max(1,math.min(8,#dropdown.entries))
                local below=math.max(0,math.floor((max_bottom-anchor.b-gap-pad*2)/step))
                local above=math.max(0,math.floor((anchor.y-min_top-gap-pad*2)/step))
                local upward=below<capacity and above>below
                local visible=math.max(1,math.min(capacity,upward and above or below))
                local size=visible*step+pad*2
                local finish=anchor.cell and anchor.r or anchor.r-6
                local width=190
                for _,entry in ipairs(dropdown.entries) do width=math.max(width,measure(entry.label,15,true)+58) end
                width=math.min(width,anchor.cell and inner or anchor.r-anchor.x-12,320)
                if anchor.cell then finish=math.max(anchor.r,pane+width) end
                local y=upward and anchor.y-gap-size or anchor.b+gap
                y=math.max(min_top,math.min(y,max_bottom-size))
                local popup={x=finish-width,y=y,r=finish,b=y+size,above=upward,rows={},anchor=anchor}
                layout.dropdown=popup
                popup.view_top,popup.view_bottom=y+pad,y+pad+visible*step
                popup.total=#dropdown.entries*step
                popup.limit=popup.total-visible*step
                if dropdown.reveal then
                    dropdown.offset=math.min((dropdown.focus-1)*step,math.max(dropdown.offset,(dropdown.focus-visible)*step))
                    dropdown.reveal=nil
                end
                dropdown.offset=math.max(0,math.min(popup.limit,dropdown.offset))
                if motion.get("dropdown")<.2 then motion.set("choices",dropdown.offset) else go("choices",dropdown.offset,"scroll",dropdown.offset,.3) end
                popup.at=popup.limit>0 and math.floor(motion.get("choices")/unit+.5)*unit or 0
                for i,entry in ipairs(dropdown.entries) do
                    local at=y+pad+(i-1)*step-popup.at
                    local item=hit(popup.rows,popup.x+5,at,finish-(popup.limit>0 and 11 or 5),at+step-1,
                        i,"choice:"..i,not entry.disabled and function() choose_entry(i) end or nil,entry.label,entry.detail)
                    item.display=display(entry.label,15,width-55,entry.selected)
                    item.focused,item.selected,item.disabled=i==dropdown.focus,entry.selected,entry.disabled
                    if item.focused and not (hovered and hovered:match("^choice:")) then
                        go("option:y",at,"glide",at,.1)
                        go("option",1,"fade",1)
                    end
                end
                if popup.limit>0 then
                    popup.scroll={start=y+pad,finish=y+pad+visible*step}
                    place_bar(popup)
                end
            else ui.dismiss_choices(false) end
        end
        local popup=layout.dropdown
        if popup then
            bounds[2]=math.min(bounds[2],math.floor(popup.y*scale))
            bounds[4]=math.max(bounds[4],math.ceil(popup.b*scale))
        end
        if preview then
            local k=preview.k
            local x=preview.inside and (left+right-preview.w)/2 or preview.right and right+12 or left-preview.w-12
            local y=preview.inside and layout.view_bottom+8 or math.max(min_top,math.min(top,max_bottom-preview.h))
            -- The badge centre and ring match the notch the plugin cuts into the artwork.
            local badge=math.floor(preview.art*.34)
            local centre=preview.art*.881
            local image_x,image_y=x+14*k,y+38*k
            layout.card={card=preview.card,k=k,x=x,y=y,w=preview.w,h=preview.h,art=preview.art,image_x=image_x,image_y=image_y,
                badge=badge,badge_x=math.floor(image_x+centre-badge/2),badge_y=math.floor(image_y+centre-badge/2)}
        end
        -- The edges can be taken from just outside as well.
        local around=model.sizable and not place_now.lock_size and math.floor(frame.reach*scale) or 0
        local mouse_bounds=table.concat(bounds,":")..":"..around
        if not previous or previous.mouse_bounds~=mouse_bounds then
            mp.set_mouse_area(bounds[1]-around,bounds[2]-around,bounds[3]+around,bounds[4]+around,mouse_section)
        end
        layout.room=room
        layout.mouse_bounds=mouse_bounds
        place_focus(not previous or previous.page~=ui.page)
        if tooltip then
            local updated
            for _,target in ipairs(ui.hits) do
                if target.key==tooltip.key and target.tip then updated=make_tip(target); break end
            end
            tooltip=updated
            if updated then for key,value in pairs({x=updated.x,y=updated.y,r=updated.x+updated.width,b=updated.y+updated.height}) do go("tip:"..key,value,"glide",value,.1) end end
        end
        render()
    end

    local function focus(delta)
        if dropdown then
            cancel_dropdown_timer()
            dropdown.mouse=false
            local entries=dropdown.entries
            local i=math.max(1,math.min(#entries,dropdown.focus+delta))
            local direction=delta<0 and -1 or 1
            if math.abs(delta)>#entries then direction=-direction end
            while entries[i] and entries[i].disabled do i=i+direction end
            if entries[i] then dropdown.focus=i end
            dropdown.reveal=true
            clear_hover(true)
            ui.draw()
            return
        end
        local mem=ui.memory[ui.page]
        clear_hover(false)
        -- Read-only rows and group labels are skipped. HOME and END search inward from the ends.
        local rows=model.rows(ui.page)
        local i=math.max(1,math.min(#rows,mem.focus+delta))
        local direction=delta<0 and -1 or 1
        if math.abs(delta)>#rows then direction=-direction end
        while rows[i] and not selectable(rows[i]) do i=i+direction end
        if not rows[i] and math.abs(delta)==1 then
            -- Nothing usable further on: scroll instead, so read-only rows can still be read.
            mem.offset=(mem.offset or 0)+delta*57
            mem.reveal=nil
            ui.draw()
            return
        end
        if rows[i] then mem.focus=i end
        -- With nothing usable above, show the page from the top, labels and status included.
        local above=false
        for k=1,mem.focus-1 do if selectable(rows[k]) then above=true; break end end
        if not above then mem.offset=0 end
        mem.id=nil
        mem.reveal=true
        ui.draw()
        -- After a short pause, show the focused row's help, as hovering does.
        focus_timer=mp.add_timeout(.6,function()
            focus_timer=nil
            if not layout or hovered or dropdown or editing then return end
            for _,group in ipairs({layout.rows,layout.footer}) do
                for _,item in ipairs(group) do
                    local target=item.cells and item.cells[item.cell] or item
                    if item.focused and target.tip then
                        show_tip(target)
                        render()
                        return
                    end
                end
            end
        end)
    end

    -- Esc goes back one page and closes the panel on its first page.
    function ui.escape()
        if dropdown then ui.dismiss_choices(); return end
        ui.back()
    end
    ui.leave=ui.escape
    -- Closes from any page. The model can hold it, for example to ask about unapplied edits.
    function ui.shut()
        ui.close()
    end

    -- Tab jumps to the next group: past a heading, or from one card or block of buttons to the next.
    function ui.next_group()
        if dropdown or not ui.open then return end
        local rows,mem=model.rows(ui.page),ui.memory[ui.page]
        local function block(row) return row.cells or row.button or row.primary end
        local apart=false
        for n=1,#rows do
            local i=(mem.focus+n-1)%#rows+1
            local row,before=rows[i],rows[i-1]
            if i==1 or row.heading or block(row) or before and block(before) then apart=true end
            if apart and selectable(row) then
                mem.focus,mem.id,mem.reveal=i,nil,true
                clear_hover(true)
                ui.draw()
                return
            end
        end
    end

    -- The control a row with several is on. Rows of covers share one column, so Up and Down go straight.
    function ui.cell(row)
        local mem=ui.memory[ui.page]
        mem.cells=mem.cells or {}
        local chosen=mem.cells[row.tiles and "tiles" or row.id]
        if not chosen then
            chosen=1
            for n,cell in ipairs(row.cells) do if cell.selected then chosen=n end end
        end
        return math.min(chosen,#row.cells)
    end

    -- Plus records the next episode of the focused anime, like its +1 button.
    local function step_focused()
        local mem=ui.memory[ui.page]
        local row=not dropdown and mem and model.rows(ui.page)[mem.focus]
        if row and row.media and row.media.step then row.media.step(); ui.draw() end
    end

    -- Choices that are side by side are changed with Left and Right.
    local function showing_segments(row)
        for _,item in ipairs(layout.rows) do if item.segments and item.key=="row:"..tostring(row.id) then return true end end
    end

    local function activate(delta)
        if dropdown then
            if delta==-1 then ui.dismiss_choices() else choose_entry(dropdown.focus) end
            return
        end
        local mem=ui.memory[ui.page]
        mem.reveal=true
        local row=model.rows(ui.page)[mem.focus]
        if row and row.cells then
            local n=ui.cell(row)
            if not delta then
                local cell=row.cells[n]
                if cell and cell.run then cell.run(); ui.draw() end
            elseif row.cells[n+delta] then
                mem.cells[row.tiles and "tiles" or row.id]=n+delta
                clear_hover(true)
                ui.draw()
            elseif delta==-1 then ui.leave() end
        elseif delta and row and layout and row.options and row.pick and showing_segments(row) then
            for i,option in ipairs(row.options) do
                if option.selected then
                    local n=i+delta
                    while row.options[n] and row.options[n].disabled do n=n+delta end
                    if row.options[n] then row.pick(row.options[n].value); ui.draw()
                    elseif delta==-1 then ui.leave() end
                    return
                end
            end
        elseif row and not row.disabled and delta and row.adjust then row.adjust(delta); ui.draw()
        elseif delta==-1 and not model.compact then ui.leave()
        elseif row and not row.disabled and row.run and (not delta or (delta==1 and (row.dropdown or row.opens))) then
            row.run(); ui.draw()
        end
    end

    -- Sends a page or a dropdown somewhere. Held means it stays with the pointer that drags its bar.
    local function scroll_to(value,popup,held)
        local mem=popup and dropdown or ui.memory[ui.page]
        local area=popup and layout.dropdown or layout
        local key=popup and "choices" or "scroll"
        local to=math.max(0,math.min(area.limit,value))
        if tooltip or hovered then clear_hover(true) end
        if held then motion.set(key,to); leaning=true
        elseif to==mem.offset then
            -- At its end the page gives a little and comes back.
            if value~=to and not motion.active(key) then motion.kick(key,value<to and -420 or 420,"bounce") end
        else go(key,to,(to==0 or to==area.limit) and "bounce" or "scroll",nil,.3) end
        mem.offset=to
        ui.settling=not held or nil
        animate()
        if not animation_timer or not held and not motion.active(key) then render() end
    end

    local function inside(item,x,y)
        if item and item.paged and layout.limit>0 and (y<layout.view_top or y>=layout.view_bottom) then return false end
        return item and x>=item.x and x<item.r and y>=item.y and y<item.b
    end

    local function watch_dropdown_pointer(near)
        if not dropdown then return end
        if near then cancel_dropdown_timer()
        elseif dropdown.mouse and not dropdown_timer and not drag and not (pressed and pressed:match("^choice:")) then
            dropdown_timer=mp.add_timeout(.32,function()
                dropdown_timer=nil
                ui.dismiss_choices()
            end)
        end
    end

    -- What the carried item is above: another one of its kind. A block reaches down to the next block.
    local function below_carried(x,y)
        local block=carry.grab.group=="block"
        local found
        for _,group in ipairs(block and {layout.rows} or {layout.rows,layout.cells}) do
            for _,item in ipairs(group) do
                if block then
                    if item.head and y>=item.to_y then found=item.grab.name end
                elseif item.grab and item.grab.group==carry.grab.group
                    and x>=item.to_x and x<item.to_x+item.r-item.x and y>=item.to_y and y<item.to_y+item.b-item.y then found=item.grab.name end
            end
        end
        return found
    end
    -- Dragging something on the page. True while it has the pointer.
    local function carrying(event,x,y)
        if event=="hover" then
            if not carry.moving then
                if math.abs(x-carry.from_x)+math.abs(y-carry.from_y)<6 then return false end
                carry.moving=true
                if pressed then touch("press:"..pressed,0,"press"); pressed=nil end
                clear_hover(true)
            end
            carry.x,carry.y=x-carry.off_x,y-carry.off_y
            local other=below_carried(x,y)
            if other~=carry.over then
                carry.over=other
                if other and other~=carry.grab.name then carry.grab.over(other) end
            end
            -- Near the top or bottom the page moves along.
            local now=mp.get_time()
            if layout.limit>0 and now-(carry.scrolled or 0)>.1 then
                local step=y<layout.top+layout.m.top+16 and -1 or y>layout.bottom-60 and 1 or 0
                if step~=0 then
                    local mem=ui.memory[ui.page]
                    mem.offset,carry.scrolled=math.max(0,math.min(layout.limit,mem.offset+step*44)),now
                end
            end
            ui.draw()
            return true
        end
        local done=carry
        carry=nil
        if not done.moving then return false end
        -- It springs from the hand to its place.
        motion.set("seat:x:"..done.key,done.x); motion.set("seat:y:"..done.key,done.y)
        if event=="up" then done.grab.drop() end
        ui.draw()
        for i,row in ipairs(model.rows(ui.page)) do
            local mem=ui.memory[ui.page]
            if "row:"..tostring(row.id)==done.key then mem.focus,mem.id=i,nil end
            for n,cell in ipairs(row.cells or {}) do
                if "row:"..tostring(cell.id)==done.key then mem.focus,mem.id=i,nil; mem.cells=mem.cells or {}; mem.cells[row.id]=n end
            end
        end
        ui.draw()
        return true
    end

    local function pointer(event)
        if not ui.open or not layout or (editing and editing.dialog) then return end
        local x,y=ui.at_x,ui.at_y
        if not x then x,y=mp.get_mouse_pos() end
        x,y=x/scale,y/scale
        pointer_x,pointer_y=x,y
        if carry and carry.page~=ui.page then carry=nil end
        if event=="hover" and ui.keyed then ui.keyed=nil; if not editing then ui.draw() end end
        go("near",inside({x=layout.left,y=layout.top,r=layout.right,b=layout.bottom},x,y) and (model.compact and 2 or 1) or 0,"rise",0)
        if model.compact and event~="hover" then go("push",event=="down" and motion.target("near")>0 and 1 or 0,"press",0) end
        if event=="hover" and model.entered and motion.target("near")>0 then model.entered() end
        if frame.held() then
            if event=="hover" then
                if frame.drag(x,y,layout.room,layout.h) then
                    if pressed then touch("press:"..pressed,0,"press"); pressed=nil end
                    clear_hover(true)
                    ui.draw()
                end
                if frame.dragging() then return end
            elseif frame.drop() then
                pressed,ui.grip=nil,nil
                go("grip",0,"fade",0); go("push",0,"press",0)
                ui.draw()
                return
            end
        end
        if carry and carrying(event,x,y) then return end
        local popup=layout.dropdown
        local in_popup=inside(popup,x,y)
        local grip=not popup and not drag and not slider_drag and frame.grip(layout,x,y)
        if grip then ui.grip=grip end
        if model.sizable then go("grip",grip and 1 or 0,"fade",0) end
        if event=="down" then
            local again=ui.last_down and mp.get_time()-ui.last_down.at<.35 and math.abs(ui.last_down.x-x)+math.abs(ui.last_down.y-y)<8
            ui.last_down={at=mp.get_time(),x=x,y=y}
            if grip then
                -- Twice on an edge goes back to the size of its own.
                if again and model.reset_place then ui.last_down=nil; frame.forget(); model.reset_place("size"); ui.draw(); return end
                frame.take(grip,layout,x,y)
                return
            end
            local on_title=y<layout.top+layout.m.top
            if frame.movable() and not popup and not editing and (layout.small or on_title) then
                local button
                for _,item in ipairs(layout.header) do if inside(item,x,y) then button=true end end
                if again and not button and not layout.small and model.reset_place then
                    ui.last_down=nil; frame.forget(); model.reset_place("place"); ui.draw(); return
                end
                frame.take("move",layout,x,y)
            end
        end
        if grip and event=="hover" then clear_hover(false); render(); return end
        local near=in_popup or (popup and x>=popup.x and x<popup.r and
            y>=math.min(popup.y,popup.anchor.y) and y<math.max(popup.b,popup.anchor.b)) or
            (popup and inside(popup.anchor,x,y))
        if event=="hover" then
            if in_popup then dropdown.mouse=true end
            watch_dropdown_pointer(near)
        end
        if slider_drag then
            local track
            for _,item in ipairs(ui.hits) do if item.key==slider_drag..":track" then track=item end end
            if track and event=="hover" then track.slide(x); ui.draw(); return end
            slider_drag,pressed=nil,nil
            ui.draw()
            return
        end
        local popup_bar=drag and drag.popup or (not drag and in_popup)
        local bar=popup_bar and popup and popup.scroll or (not popup_bar and layout.scroll)
        local edge=popup_bar and popup and popup.r or layout.right
        if drag then
            if event=="up" or drag.page~=ui.page or not bar then
                drag=nil
                redraw()
            elseif event=="hover" then
                if bar.travel>0 then scroll_to((y-bar.start-drag.offset)/bar.travel*(drag.popup and popup or layout).limit,drag.popup,true) end
            end
            return
        end
        if popup and not in_popup and event=="down" and not inside(popup.anchor,x,y) then
            ui.dismiss_choices()
            return
        end
        if bar and x>=edge-(popup_bar and 11 or 8) and x<edge and y>=bar.start and y<=bar.finish then
            if event=="down" then
                pressed=nil
                if y>=bar.first and y<bar.last then
                    drag={page=ui.page,offset=y-bar.first,popup=popup_bar}
                    clear_hover(true)
                    redraw()
                else
                    local mem=popup_bar and dropdown or ui.memory[ui.page]
                    local area=popup_bar and popup or layout
                    scroll_to(mem.offset+(y<bar.first and -1 or 1)*(area.view_bottom-area.view_top)*.9,popup_bar)
                end
            elseif event=="hover" and hovered then
                clear_hover(true)
                render()
            end
            return
        end
        local target
        for _,item in ipairs(in_popup and popup.rows or ui.hits) do
            if inside(item,x,y) and (in_popup and y>=popup.view_top and y<popup.view_bottom or not in_popup and not item.key:match("^choice:")) then target=item; break end
        end
        local own=editing and target and target.key=="row:"..tostring(editing.id)
        local hot=editing and editing.value~="" and target and (own and x>target.r-36 or target.key=="search:erase") and 1 or 0
        if motion.target("hover:typing:clear")~=hot then touch("hover:typing:clear",hot,hot==1 and "rise" or "leave") end
        if own or editing and not editing.live and target and target.key=="search:erase" then
            -- In the box itself a press places the caret, or empties it at its end.
            if event=="down" then
                if x>target.r-36 and editing.value~="" then
                    if editing.clear then editing.clear() end
                else typing.press(editing,x) end
            end
            if event~="hover" then render(); return end
        elseif editing and editing.live then
            -- Pressing a result ends the typing. The results stay where they are.
            if event=="down" and target and target.key~="search:erase" then
                typing.finish(editing,"row:"..tostring(editing.id))
                editing=nil
                unbind()
                controls()
            end
        elseif editing and target and target.key~="save" and target.key~="cancel" then target=nil end
        local key=target and target.key
        if event=="hover" then
            if popup and not in_popup then target,key=nil,nil end
            if key==hovered then
                -- What the pointer is on leans towards it.
                -- However fast the mouse reports, it is drawn with the next step only.
                if target and lifted(target) then leaning=true; animate() end
                return
            end
            clear_hover(false)
            hovered=key
            if target and target.fn then touch("hover:"..key,1,"rise") end
            if in_popup and target then
                dropdown.focus=target.id
                go("option:y",target.y,"glide",target.y,.1)
                go("option",1,"fade",0)
            end
            -- Without animation long text cannot scroll, so its tooltip shows the full text.
            local function cut(item)
                return model.animate==false and math.max(item.display and item.display.overflow or 0,
                    item.value and item.value.overflow or 0)>0
            end
            if target and (target.tip or cut(target)) then
                hover_timer=mp.add_timeout(tooltip and motion.get("hint")>.2 and .1 or .33,function()
                    hover_timer=nil
                    for _,item in ipairs(ui.hits) do
                        if item.key==hovered then
                            if item.tip or cut(item) then
                                show_tip(item)
                            end
                            local distance=math.max(item.display and item.display.overflow or 0,item.value and item.value.overflow or 0)
                            if distance>0 and model.animate~=false then
                                marquee={key=item.key,at=0,distance=distance,start=mp.get_time(),speed=math.max(74,distance/14)}
                                stale=true
                                animate()
                            end
                            render()
                            break
                        end
                    end
                end)
            end
        elseif event=="down" then
            cancel_dropdown_timer()
            pressed=target and target.fn and key or nil
            if pressed then touch("press:"..key,1,"press") end
            if pressed and target.grab and target.grab.over then
                carry={key=key,page=ui.page,grab=target.grab,over=target.grab.name,from_x=x,from_y=y,off_x=x-target.x,off_y=y-target.y}
            end
            if pressed and not in_popup and type(target.id)=="number" then
                local mem=ui.memory[ui.page]
                mem.focus,mem.id=target.id,nil
                if target.cell then
                    mem.cells=mem.cells or {}
                    mem.cells[target.row.tiles and "tiles" or target.row.id]=target.cell
                end
                if target.slide then slider_drag=target.key:gsub(":track$",""); target.slide(x) end
                ui.draw()
                return
            end
        elseif event=="up" then
            local clicked=pressed
            pressed=nil
            if clicked then touch("press:"..clicked,0,"let") end
            if target and clicked==key and target.fn then
                clear_hover(true)
                pointer_action=true
                target.fn()
                pointer_action=false
                ui.draw()
                return
            end
        end
        if event=="up" then watch_dropdown_pointer(near) end
        render()
    end

    ui.mouse_moved=function(_,position)
        if position and position.x then ui.at_x,ui.at_y=position.x,position.y end
        if frame.dragging() or carry and carry.moving then pointer("hover")
        elseif position and position.hover==false then go("grip",0,"fade",0); drag,pressed,slider_drag=nil,nil,nil; watch_dropdown_pointer(false); clear_hover(false); go("near",0,"rise",0); go("push",0,"press",0); render()
        else pointer("hover") end
    end
    local function scroll(delta)
        if editing then return end
        local popup=layout and layout.dropdown
        if popup then
            local x,y=ui.at_x,ui.at_y
            if not x then x,y=mp.get_mouse_pos() end
            if not inside(popup,x/scale,y/scale) and dropdown.mouse then ui.dismiss_choices(); return end
            if not popup.scroll then return end
            scroll_to(dropdown.offset+delta*90,true)
            return
        end
        if tooltip and tooltip.key==hovered and tooltip.max_scroll>0 then
            go("tip:scroll",math.max(0,math.min(tooltip.max_scroll,motion.target("tip:scroll")+delta*72)),"scroll",0,.3)
            render()
        elseif layout and layout.scroll then scroll_to(ui.memory[ui.page].offset+delta*layout.m.step*3) end
    end
    local bindings={
        {"wheel_up",function() scroll(-1) end},
        {"wheel_down",function() scroll(1) end},
        {"mbtn_left",nil,function() pointer("down") end,function() pointer("up") end},
        {"mbtn_left_dbl","ignore"},
    }
    if model.sizable then
        local function zoom(step)
            return function()
                local now=math.floor(frame.wanted_zoom()*100+.5)
                local to=math.max(60,math.min(200,now+step))
                if to~=now and not frame.place().lock_size then frame.change({zoom=to}); ui.draw() end
            end
        end
        bindings[#bindings+1]={"ctrl+wheel_up",zoom(5)}
        bindings[#bindings+1]={"ctrl+wheel_down",zoom(-5)}
    end
    if mp.register_script_message and mp.get_script_name then
        local name=mouse_section.."-wheel"
        mp.add_key_binding(nil,name,function(event)
            if event.event=="press" or event.event=="down" then
                scroll((event.arg=="up" and -1 or 1)*(event.scale or 1))
            end
        end,{complex=true,scalable=true})
        bindings[1][2]="script-binding "..mp.get_script_name().."/"..name.." up"
        bindings[2][2]="script-binding "..mp.get_script_name().."/"..name.." down"
    end
    mp.set_key_bindings(bindings,mouse_section,"force")

    -- The glass steps aside for a screenshot. While something is typed, these keys are letters.
    local function bind_shots()
        for key,run in pairs(ui.shots or {}) do
            local id="rich_presence_"..name.."_shot_"..key
            mp.add_forced_key_binding(key,id,run)
            keys[#keys+1]=id
        end
    end
    controls=function()
        local function keys()
            bind("HOME",function() focus(-100000) end); bind("END",function() focus(100000) end)
            bind("UP",function() focus(-1) end,{repeatable=true})
            bind("DOWN",function() focus(1) end,{repeatable=true})
            -- Holding Left or Right keeps changing a number. Everywhere else one press is one step.
            local function sideways(delta)
                return function(event)
                    local kind=event and event.event or "press"
                    if kind=="up" then return end
                    if kind=="repeat" then
                        local mem=ui.memory[ui.page]
                        local row=mem and not dropdown and model.rows(ui.page)[mem.focus]
                        if not (row and row.adjust) then return end
                    end
                    activate(delta)
                end
            end
            bind("LEFT",sideways(-1),{complex=true,repeatable=true}); bind("RIGHT",sideways(1),{complex=true,repeatable=true})
            if not model.compact then
                local function plus()
                    if model.arrange and model.arrange.active(ui.page) then model.arrange.size() else step_focused() end
                end
                bind("+",plus); bind("=",plus)
            end
            if model.arrange then
                for key,delta in pairs({UP=-1,LEFT=-1,DOWN=1,RIGHT=1}) do
                    bind("Shift+"..key,function() if model.arrange.active(ui.page) then model.arrange.move(delta) end end,{repeatable=true})
                end
                if model.undo then bind("Ctrl+z",model.undo) end
                bind("DEL",function() if model.arrange.active(ui.page) then model.arrange.hide() end end)
            end
            bind("ENTER",function() activate() end)
            if model.search then bind("/",model.search); bind("Ctrl+f",model.search) end
        end
        if not model.compact or not dimensions() or ui.keyboard then
            keys()
            if not model.compact then
                bind("BS",ui.leave)
                bind("TAB",ui.next_group)
            end
        elseif not model.quiet then
            -- The ask prompt leaves the arrow keys to mpv for seeking until Tab asks for them.
            bind("TAB",function()
                ui.keyboard=true
                mp.remove_key_binding("rich_presence_"..name.."_TAB")
                keys()
                ui.draw()
            end)
        end
        if not model.quiet or ui.keyboard then bind("ESC",model.compact and not model.quiet and ui.close or ui.escape) end
        mp.enable_key_bindings(mouse_section,"allow-hide-cursor")
        bind_shots()
    end

    -- Gives a prompt that leaves the keyboard alone the keys, for whoever opened it with one.
    function ui.take_keys()
        if not ui.open or ui.hidden or ui.keyboard then return end
        ui.keyboard,ui.keyed=true,true
        unbind()
        controls()
        ui.draw()
    end

    stop_edit=function(save)
        local session=editing
        if not session then return end
        editing=nil
        if session.cursor then typing.finish(session,ui.open and "row:"..tostring(session.id)) end
        unbind()
        if ui.open then controls(); ui.draw() end
        if save then session.done(session.value) end
    end

    -- With live, every change is passed on at once and the page stays usable while typing.
    function ui.text(prompt, value, done, live)
        local mem=ui.memory[ui.page]
        local session={prompt=prompt,value=tostring(value or ""),done=done,live=live,id=mem and mem.id}
        editing=session
        clear_hover(true)
        pressed=nil
        motion.finish()
        motion.set("shell",1); motion.set("page",1)
        unbind()
        -- Without a window mpv's own text prompt is used, which mpv has since 0.38.
        if (dimensions() or not ok_input) and session.id then
            session.animate=animate
            typing.begin(session)
            local function changed()
                if live then live(session.value); ui.draw() else render() end
            end
            local function insert(value) if typing.insert(session,value) then changed() end end
            local function erase(direction,word) if typing.erase(session,direction,word) then changed() else render() end end
            local function move(direction,word) typing.step(session,direction,word); render() end
            local function place(at) typing.move(session,at); render() end
            session.clear=function() if typing.clear(session) then changed() end end
            local function paste() insert(mp.get_property("clipboard/text","")) end
            local function copy()
                if session.selected and session.value~="" then mp.set_property("clipboard/text",session.value) end
            end
            bind("any_unicode",function(event)
                if event.event~="up" and event.key_text then insert(event.key_text) end
            end,{complex=true,repeatable=true})
            bind("Ctrl+v",paste)
            bind("Shift+INS",paste)
            bind("Ctrl+c",copy)
            bind("Ctrl+x",function() copy(); if session.selected then session.clear() end end)
            bind("Ctrl+a",function() typing.select(session); render() end)
            for name,direction in pairs({LEFT=-1,RIGHT=1}) do
                bind(name,function() move(direction) end,{repeatable=true})
                bind("Ctrl+"..name,function() move(direction,true) end,{repeatable=true})
            end
            bind("HOME",function() place(0) end)
            bind("END",function() place(#session.value) end)
            for name,direction in pairs({BS=-1,DEL=1}) do
                bind(name,function() erase(direction) end,{repeatable=true})
                bind("Ctrl+"..name,function() erase(direction,true) end,{repeatable=true})
            end
            bind("ENTER",function() stop_edit(true) end)
            bind("ESC",function() if live then live("") end; stop_edit(false) end)
            if live then
                for key,delta in pairs({UP=-1,DOWN=1,TAB=1}) do
                    bind(key,function() session.done=function() end; stop_edit(true); focus(delta) end)
                end
            end
            mp.enable_key_bindings(mouse_section,"allow-hide-cursor")
            mem.reveal=true
            ui.draw()
            return
        end
        session.dialog=true
        remove_overlay()
        if not ok_input then stop_edit(false); model.notice("Text input unavailable."); return end
        input.get({prompt=prompt,default_text=value or "",submit=function(s)
            if editing==session then done(s) end
        end,closed=function()
            if editing~=session then return end
            editing=nil
            if ui.open then controls(); ui.draw() end
        end})
    end

    function ui.toast(message,page)
        if ui.open then model.notice(message,page); return end
        local w,h=mp.get_osd_size()
        if not w or w<=0 or h<=0 then mp.msg.info(message); return end
        if toast_timer then toast_timer:kill() end
        motion.reset()
        stop_animation()
        -- A toast can cut a fade-out short; the blur goes with the panel.
        if model.backdrop then model.backdrop() end
        hide_images()
        remove_overlay()
        local ass=assdraw.ass_new()
        local res=math.floor(w*720/h)
        -- Top right, clear of the bottom OSC and the subtitles, and below a top bar if one is shown.
        D.update_font(theme.font,theme.twin and theme.sizes or nil)
        local margins=ask("user-data/osc/margins",{})
        local right=res-16-res*(margins.r or 0)
        local left=math.max(8,right-460)
        local top=math.max(16,16+720*(margins.t or 0))
        box(ass,left,top,right,top+60,theme.black,.92,16,.24,(theme.veil or theme.text))
        label(ass,left+16,top+18,fit(message,18,right-left-32),18,theme.text,1)
        layout={w=res,h=720}
        paint("popup",ass.text)
        show_layers()
        layout=nil
        toast_timer=mp.add_timeout(4,function()
            if not ui.open then remove_overlay() end
            toast_timer=nil
        end)
    end

    ui.measure=measure
    -- From is where the prompt before it was, to grow out of that place.
    -- Caller is for who opened it from a menu of its own. Going back from the first page returns there.
    function ui.show(page,from,caller)
        local back=ui.open and ui.hidden
        if ui.open and not back then
            if page then ui.stack=(page=="Menu" or caller) and {} or {"Menu"}; ui.caller=caller; show_page(page,1)
            -- The menu key closes the panel. The model can hold it, for example to ask about unapplied edits.
            else ui.shut() end
            return
        end
        if toast_timer then toast_timer:kill(); toast_timer=nil; remove_overlay() end
        ui.terminal,last_terminal=false,nil
        ui.open,ui.hidden,ui.from=true,nil,from
        ui.undress()
        page=page or back and ui.page or model.resume and model.resume() and ui.resume or nil
        ui.page=page or "Menu"
        if not back then frame.forget() end
        if not back then ui.stack=page and page~="Menu" and not model.quiet and not caller and {"Menu"} or {}; ui.caller=caller end
        ui.keyed=not model.quiet or nil
        motion.set("page",1); motion.set("hint",0)
        if not motion.has("shell") then motion.set("shell",0) end
        local twin=model.theme and (model.theme() or {}).twin
        if from and from.left or model.compact and not twin then motion.set("shell",1) end
        if from and from.left then motion.set("page",.15); go("page",1,"fade") end
        -- Called back while it was still slipping into the edge: it turns around where it is.
        if ui.leaving then ui.leaving,ui.flying=nil,true; if layout then layout.bounds=nil end end
        go("shell",1,model.compact and "tip" or "grow")
        controls()
        mp.observe_property("osd-dimensions","native",ui.resized)
        mp.observe_property("osd-scale-by-window","native",ui.resized)
        mp.observe_property("display-hidpi-scale","native",ui.resized)
        mp.observe_property("user-data/osc/margins","native",ui.resized)
        mp.observe_property("mouse-pos","native",ui.mouse_moved)
        model.refresh()
        refresh_timer=mp.add_periodic_timer(1,model.refresh)
        ui.draw()
        -- After the first picture: mpv is busy for a moment when it starts to repeat frames.
        if model.pace then model.pace.show(ui,true) end
        -- Asking mpv for its keys takes a moment, so that waits until the panel stands still.
        if model.screenshot_keys then
            if shots_timer then shots_timer:kill() end
            shots_timer=mp.add_timeout(.5,function()
                shots_timer=nil
                if not ui.open or ui.hidden then return end
                local first=ui.shots==nil
                ui.shots=model.screenshot_keys()
                if first and not editing then bind_shots() end
            end)
        end
    end
    return ui
end
