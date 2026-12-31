-- SPDX-License-Identifier: AGPL-3.0-or-later
local assdraw = require("mp.assdraw")
local ok_input, input = pcall(require, "mp.input")
-- ASS colors are BGR. The video output composites the alpha under the whole sheet.
local default_theme = {black="050403", rail="050403", row="1B1816", hover="40352B", focus="594636",
    text="F7F3EF", muted="C2B8AD", accent="FFD9AF", ink="1B1008", rim="ABA096",
    switch="5F5348", hint="18130F", ok="8FD87B", warn="5AC4F2", error="707AFF"}
local utf8_char = "[%z\1-\127\194-\244][\128-\191]*"
local function escape(text)
    return (text:gsub("\\", "\\\239\187\191"):gsub("{", "\\{"):gsub("}", "\\}"))
end
local function codepoint(ch)
    local b1,b2,b3,b4=ch:byte(1,4)
    if #ch==2 then return (b1%32)*64+b2%64 end
    if #ch==3 then return (b1%16)*4096+(b2%64)*64+b3%64 end
    if #ch==4 then return (b1%8)*262144+(b2%64)*4096+(b3%64)*64+b4%64 end
    return b1
end
-- Ranges are in em widths: marks and joiners take no space, CJK and emoji take a full em.
local zero_width={{0x0300,0x036F},{0x0483,0x0489},{0x0591,0x05BD},{0x05BF,0x05C7},{0x0610,0x061A},
    {0x064B,0x065F},{0x0670,0x0670},{0x06D6,0x06ED},{0x0E31,0x0E31},{0x0E34,0x0E3A},{0x0E47,0x0E4E},
    {0x200B,0x200F},{0x202A,0x202E},{0x2060,0x2064},{0x20D0,0x20FF},{0xFE00,0xFE0F},{0xFE20,0xFE2F},
    {0x1F3FB,0x1F3FF},{0xE0000,0xE01EF}}
local wide={{0x1100,0x115F},{0x2E80,0x303E},{0x3041,0x33FF},{0x3400,0x4DBF},{0x4E00,0x9FFF},{0xA000,0xA4CF},
    {0xAC00,0xD7A3},{0xF900,0xFAFF},{0xFE30,0xFE4F},{0xFF00,0xFF60},{0xFFE0,0xFFE6},{0x1F000,0x1FAFF},
    {0x20000,0x3FFFD}}
local function within(ranges,code)
    for _,range in ipairs(ranges) do
        if code>=range[1] and code<=range[2] then return true end
    end
    return false
end
-- Widths of the characters from space to ~ in Segoe UI, in thousandths of the text size.
local widths={206,214,295,444,405,615,602,173,227,227,314,514,163,301,163,293,405,405,405,405,405,405,405,405,
    405,405,163,163,514,514,514,337,718,485,431,465,527,380,367,516,534,200,268,436,354,675,562,567,
    421,567,450,399,394,517,467,702,443,416,429,227,285,227,514,312,202,383,442,347,443,393,235,443,
    425,182,182,374,182,648,425,441,442,443,261,319,255,425,360,543,345,364,340,227,180,227,514}
local function advance(ch)
    if #ch>=2 then
        if ch=="→" then return 1.18 end
        if ch=="·" or ch=="’" then return .17 end
        local code=codepoint(ch)
        if within(zero_width,code) then return 0 end
        if within(wide,code) then return 1 end
        return (#ch>2 or code>=0x0400) and .6 or .47
    end
    return (widths[ch:byte()-31] or 420)/1000
end
local font_scale=1
local update_font
local bold_scale=1.08
local function measure(text,size,bold)
    local width=0
    for ch in text:gmatch(utf8_char) do width=width+advance(ch) end
    return math.ceil(width*size*font_scale*(bold and bold_scale or 1))
end
local function display(text,size,space,bold)
    text=tostring(text or ""):gsub("[%c]", " ")
    local overflow=measure(text,size,bold)-space
    return {full=escape(text),overflow=overflow>0 and overflow+3 or 0}
end
local function fit(text,size,space,bold)
    text=tostring(text or ""):gsub("[%c]", " ")
    if measure(text,size,bold)<=space then return escape(text) end
    local scale=size*font_scale*(bold and bold_scale or 1)
    local chars, remaining={}, math.max(0,space-.7*scale)
    for ch in text:gmatch(utf8_char) do
        remaining=remaining-advance(ch)*scale
        if remaining<0 then break end
        chars[#chars+1]=ch
    end
    return escape(table.concat(chars)).."…"
end

local function alpha(opacity)
    return string.format("%02X", math.floor(255*(1-opacity)+.5))
end

local function box(ass, x,y,r,b, color, opacity, radius, rim, rim_color)
    ass:new_event(); ass:an(7); ass:pos(0,0)
    ass:append("{\\shad0\\bord"..(rim and 1 or 0).."\\1c&H"..color.."&\\1a&H"..alpha(opacity).."&"..
        (rim and "\\3c&H"..(rim_color or default_theme.rim).."&\\3a&H"..alpha(rim).."&" or "").."}")
    ass:draw_start(); ass:round_rect_cw(x,y,r,b,radius or 8); ass:draw_stop()
end

-- Icons are drawn in panel coordinates, so they look the same with every font. ASS only fills paths,
-- so a line is a thin box with round ends, turned around its middle.
local function stroke(ass, ax,ay,bx,by, color, opacity)
    local x,y,half=(ax+bx)/2,(ay+by)/2,.9
    local length=math.sqrt((bx-ax)^2+(by-ay)^2)/2+half
    ass:new_event(); ass:an(7); ass:pos(x,y)
    ass:append(string.format("{\\org(%.2f,%.2f)\\frz%.1f\\shad0\\bord0\\1c&H%s&\\1a&H%s&}",
        x,y,-math.deg(math.atan2(by-ay,bx-ax)),color,alpha(opacity)))
    ass:draw_start(); ass:round_rect_cw(-length,-half,length,half,half); ass:draw_stop()
end
local function badge(ass,cx,cy,size,color,opacity)
    box(ass,cx-size,cy-size,cx+size,cy+size,color,opacity,size)
end
local icons={}
-- Arrows sit in a soft circle, tinted with the icon's own color so it shows on every row fill.
local function arrow(lines)
    return function(ass,cx,cy,color,opacity)
        badge(ass,cx,cy,9,color,.17*opacity)
        for _,l in ipairs(lines) do stroke(ass,cx+l[1],cy+l[2],cx+l[3],cy+l[4],color,opacity) end
    end
end
icons.right=arrow({{-1.5,-3.5,2,0},{2,0,-1.5,3.5}})
icons.down=arrow({{-3.5,-1.5,0,2},{0,2,3.5,-1.5}})
icons.up=arrow({{-3.5,2,0,-1.5},{0,-1.5,3.5,2}})
icons.external=arrow({{-3,3,3,-3},{-1.5,-3,3,-3},{3,-3,3,1.5}})
-- Signs are filled circles with the mark cut in a contrasting color.
function icons.check(ass,cx,cy,color,opacity,mark)
    badge(ass,cx,cy,7.5,color,opacity)
    stroke(ass,cx-3.4,cy+.2,cx-1,cy+2.6,mark,opacity)
    stroke(ass,cx-1,cy+2.6,cx+3.4,cy-2.4,mark,opacity)
end
function icons.empty(ass,cx,cy,color,opacity)
    box(ass,cx-6.5,cy-6.5,cx+6.5,cy+6.5,color,0,6.5,.75*opacity,color)
end
function icons.current(ass,cx,cy,color,opacity)
    box(ass,cx-4.5,cy-4.5,cx+4.5,cy+4.5,color,0,4.5,opacity,color)
    badge(ass,cx,cy,2.5,color,opacity)
end
function icons.minus(ass,cx,cy,color,opacity,mark)
    badge(ass,cx,cy,8.5,color,opacity)
    stroke(ass,cx-3.6,cy,cx+3.6,cy,mark,opacity)
end
function icons.plus(ass,cx,cy,color,opacity,mark)
    icons.minus(ass,cx,cy,color,opacity,mark)
    stroke(ass,cx,cy-3.6,cx,cy+3.6,mark,opacity)
end
function icons.close(ass,cx,cy,color,opacity,mark)
    badge(ass,cx,cy,11,color,opacity)
    stroke(ass,cx-3.4,cy-3.4,cx+3.4,cy+3.4,mark,opacity)
    stroke(ass,cx+3.4,cy-3.4,cx-3.4,cy+3.4,mark,opacity)
end
function icons.dot(ass,cx,cy,color,opacity) badge(ass,cx,cy,3.5,color,opacity) end
-- An arrow inside text is drawn as part of the line, so it always sits between its words.
-- The drawing is in quarter pixels and stands on the baseline.
local function text_arrow(size)
    local n=size/15*4
    local function p(...)
        local out={}
        for i,v in ipairs({...}) do out[i]=string.format("%d",math.floor(v*n+.5)) end
        return table.concat(out," ")
    end
    return "{\\p3}m "..p(0,3.2).." l "..p(7.4,3.2,4.9,.7,6,-.4,10.4,4,6,8.4,4.9,7.3,7.4,4.8,0,4.8).."{\\p0}"
end

-- The user's osd-font, so text looks like mpv's own OSD. With mpv's default font, Windows keeps
-- Segoe UI, whose widths the table above holds; other fonts are measured wider, so text
-- is cut with an ellipsis rather than drawn past its column. The name goes inside an ASS tag, so
-- braces and backslashes are dropped from it.
local font="sans-serif"
function update_font()
    local name=mp.get_property("options/osd-font","")
    name=type(name)=="string" and name:gsub("[{}\\]","") or ""
    if not name:match("%S") or name=="sans-serif" then
        name=package.config:sub(1,1)=="\\" and "Segoe UI" or "sans-serif"
    end
    font=name
    font_scale=name=="Segoe UI" and 1 or 1.25
end
local function label(ass, x,y, text, size, color, opacity, align, bold, clip)
    text=text:gsub("→"," "..text_arrow(size).." ")
    ass:new_event(); ass:an(align or 7); ass:pos(x,y)
    ass:append("{\\fn"..font.."\\fs"..size.."\\b"..(bold and 1 or 0).."\\bord0\\shad0\\q2\\1c&H"..color..
        "&\\alpha&H"..alpha(opacity).."&"..(clip or "").."}"..text)
end

-- Discord's dark activity card, in ASS colours (BBGGRR).
local discord={card="282423",image="47413F",text="F5F3F2",muted="C1BAB5",button="58504E",bar="FFFFFF"}
-- Music cards on Discord give the album art more room than video cards.
local function card_size(card)
    if card.header=="Listening" then return 344,112 end
    return 304,84
end

local function clock(ms)
    local seconds=math.max(0,math.floor(ms/1000))
    local h,m,s=math.floor(seconds/3600),math.floor(seconds%3600/60),seconds%60
    return h>0 and string.format("%d:%02d:%02d",h,m,s) or string.format("%02d:%02d",m,s)
end

-- Lines beside the artwork: name, details, state, then the timer.
local function card_lines(card)
    local lines={}
    if card.name then lines[#lines+1]={card.name,15,discord.text,true} end
    if card.details and card.details~=card.name then lines[#lines+1]={card.details,13,discord.text} end
    if card.state and card.state~=card.name then lines[#lines+1]={card.state,13,discord.muted} end
    return lines
end

local function card_height(card)
    local text=#card_lines(card)*19+((card.start or card["end"]) and 24 or 0)
    local _,art=card_size(card)
    return 40+math.max(art,text)+14+#(card.buttons or {})*38
end

local function draw_card(ass,place,opacity)
    local card,x,y,w=place.card,place.x,place.y,place.w
    local card_image=place.art
    box(ass,x+1,y+4,x+w+1,y+place.h+5,"000000",.35*opacity,12)
    box(ass,x,y,x+w,y+place.h,discord.card,.98*opacity,12)
    label(ass,x+14,y+12,escape(card.header),12,discord.muted,opacity,nil,true)
    local image_x,image_y=x+14,y+38
    if not place.large_loaded then box(ass,image_x,image_y,image_x+card_image,image_y+card_image,discord.image,opacity,8) end
    if card.small_image then
        -- The badge sits on a ring cut into the artwork corner, as on Discord.
        box(ass,place.badge_x-3,place.badge_y-3,place.badge_x+place.badge+3,place.badge_y+place.badge+3,discord.card,opacity,(place.badge+6)/2)
        if not place.small_loaded then
            box(ass,place.badge_x,place.badge_y,place.badge_x+place.badge,place.badge_y+place.badge,discord.image,opacity,place.badge/2)
        end
    end
    local text_x=image_x+card_image+12
    local space=x+w-14-text_x
    local line_y=image_y
    for _,line in ipairs(card_lines(card)) do
        label(ass,text_x,line_y,fit(line[1],line[2],space,line[4]),line[2],line[3],opacity,nil,line[4])
        line_y=line_y+19
    end
    local now=os.time()*1000
    if card.start and card["end"] and card["end"]>card.start then
        local done=math.max(0,math.min(1,(now-card.start)/(card["end"]-card.start)))
        local bar_y=line_y+12
        label(ass,text_x,bar_y-6,clock(now-card.start),11,discord.muted,opacity,7)
        label(ass,x+w-14,bar_y-6,clock(card["end"]-card.start),11,discord.muted,opacity,9)
        local bar_left,bar_right=text_x+40,x+w-54
        box(ass,bar_left,bar_y,bar_right,bar_y+4,discord.button,opacity,2)
        box(ass,bar_left,bar_y,bar_left+math.max(4,(bar_right-bar_left)*done),bar_y+4,discord.bar,opacity,2)
    elseif card.start then
        label(ass,text_x,line_y+2,clock(now-card.start).." elapsed",13,discord.muted,opacity)
    elseif card["end"] then
        label(ass,text_x,line_y+2,clock(card["end"]-now).." left",13,discord.muted,opacity)
    end
    local button_y=y+40+math.max(card_image,place.text_height)+14
    for _,button in ipairs(card.buttons or {}) do
        box(ass,x+14,button_y,x+w-14,button_y+32,discord.button,opacity,6)
        label(ass,x+w/2,button_y+16,fit(button.label,14,w-40,true),14,discord.text,opacity,5,true)
        button_y=button_y+38
    end
end

return function(model)
    local theme=default_theme
    local row_step, row_height = model.compact and 28 or 32, model.compact and 25 or 29
    local mouse_section = model.compact and "rich-presence-ask" or "rich-presence-panel"
    local ui = {open=false, page="Menu", memory={}, stack={}, hits={}}
    local overlay, layout, refresh_timer, toast_timer, hover_timer, animation_timer
    local dropdown_timer, pointer_action, focus_timer
    local slider_drag -- the score slider that is being dragged
    local last_frame, last_terminal
    local keys, editing, pressed, hovered, tooltip, drag, dropdown = {}
    local stop_edit,controls
    local scale = 1
    local motion = {shell=0, page=1, focus=1, hover=0, hint=0, scroll=0, dropdown=0}
    local tweens = {}

    local function dimensions()
        local w,h = mp.get_osd_size()
        if not w or w<=0 or not h or h<=0 then return end
        -- Follow mpv's own OSD: scale with the window, or with the display's DPI scale when
        -- osd-scale-by-window is off.
        local base = mp.get_property_native("osd-scale-by-window",true)==false
            and (tonumber(mp.get_property_native("display-hidpi-scale",1)) or 1) or h/740
        local factor = math.max(.76, math.min(base, 2.4)) * (model.scale or 1)
        factor = math.min(factor, w/300, h/380)
        return w/factor,h/factor,factor
    end

    local function columns(w,h)
        local margins = mp.get_property_native("user-data/osc/margins",{})
        local min_left,max_right = 12+w*(margins.l or 0),w-12-w*(margins.r or 0)
        local min_top = math.max(48,12+h*(margins.t or 0))
        local max_bottom = math.min(h*.86,h-12-h*(margins.b or 0))
        local span = max_right-min_left
        local wide = not model.compact and span>=716 and h>=560 and max_bottom-min_top>=88+row_step*#model.sections and ui.page~="Menu"
        local width = math.min(span,model.compact and 360 or wide and 670 or 438)
        local position = model.position and model.position() or "top-left"
        local left = min_left
        if position:match("%-right$") then left=max_right-width
        elseif position=="center" or position:match("%-center$") then left=(min_left+max_right-width)/2 end
        return left,left+width,left+(wide and 220 or 0),wide,position,min_top,max_bottom
    end

    -- A page can be shown under another name while its key stays the same.
    local function named(page) return model.page_name and model.page_name(page) or page end
    -- How many covers fit side by side in the cover grid, or nil without a window.
    function ui.tile_columns()
        local w,h = dimensions()
        if not w then return end
        local _,right,pane = columns(w,h)
        return math.max(3,math.min(6,math.floor((right-pane-16+8)/88)))
    end
    -- Where the parts of a row with several controls go, and how many row heights they need.
    local function cell_layout(row,width,slots)
        local places={}
        if row.tiles then
            local w=math.floor(math.min((width-8*(row.tiles-1))/row.tiles,(slots*row_step-38)/1.5))
            for i=1,#row.cells do places[i]={x=(i-1)*(w+8),y=0,w=w,h=w*1.5+34} end
            return math.ceil((w*1.5+38)/row_step),places
        end
        local lines={{used=0}}
        for i,cell in ipairs(row.cells) do
            local w=math.min(width,measure(cell.label,13,true)+(cell.dropdown and 34 or 18))
            local line=lines[#lines]
            if #line>0 and line.used+5+w>width then line={used=0}; lines[#lines+1]=line end
            line.used=line.used+w+(#line>0 and 5 or 0)
            line[#line+1]={i,w}
        end
        for n,line in ipairs(lines) do
            local x,extra=0,math.max(0,(width-line.used)/#line)
            for _,part in ipairs(line) do
                places[part[1]]={x=x,y=(n-1)*row_step,w=part[2]+extra,h=row_height}
                x=x+part[2]+extra+5
            end
        end
        return #lines,places
    end
    function ui.text_columns(size)
        local w,h = dimensions()
        if not w then return 72 end
        local _,right,pane = columns(w,h)
        return math.max(3,math.floor((right-pane-32)/((size or 15)*.44)))
    end

    -- Images are separate overlays, so they have to go by themselves when the panel does.
    local function hide_images()
        if model.avatar then model.avatar() end
        if model.card_images then model.card_images.show() end
        if model.covers then model.covers.show({}) end
    end

    local function remove_overlay()
        if overlay then overlay:remove(); overlay=nil end
        last_frame=nil
    end

    local function paint(ass, w,h)
        local frame = w..":"..h..ass.text
        if frame==last_frame then return end
        overlay = overlay or mp.create_osd_overlay("ass-events")
        if model.compact then overlay.z=1 end
        overlay.res_x,overlay.res_y,overlay.data = w,h,ass.text
        overlay:update()
        last_frame=frame
    end

    local function draw_cell(ass,item,cell,x,y,r,size,color,opacity,right,bold)
        -- The clip follows the actual cell. A font-width estimate only decides
        -- alignment and travel, so text that fits is never shortened here.
        local align_right=right and cell.overflow==0
        local shift=hovered==item.key and math.min(cell.overflow,math.floor(motion.scroll)) or 0
        local clip=string.format("\\clip(%d,%d,%d,%d)",math.ceil(x),math.floor(y),math.floor(r),math.ceil(y+size+8))
        label(ass,align_right and r or x-shift,y,cell.full,size,color,opacity,align_right and 9 or nil,bold,clip)
    end

    -- "4 → 5" with the last new value in a pill at the edge of the row.
    local function draw_change(ass,item,y,fill,ink,quiet,opacity)
        local before,new=item.value_text:match("^(.+) → (.-)$")
        local r=item.value_right
        local x=r-math.max(22,measure(new,14,true)+16)
        box(ass,x,y-1,r,y+17,fill,opacity,9)
        label(ass,(x+r)/2,y,escape(new),14,ink,opacity,8,true)
        label(ass,x-6,y,escape(before).." →",14,quiet,opacity,9)
    end

    -- Accent for what is watched. Without a known total there is nothing to measure against.
    local function progress_bar(ass,x,y,r,progress,total,opacity)
        if not total or total<=0 then return end
        box(ass,x,y,r,y+3,theme.switch,.85*opacity,1.5)
        local done=math.min(1,(progress or 0)/total)
        if done>0 then box(ass,x,y,x+math.max(3,(r-x)*done),y+3,theme.accent,opacity,1.5) end
    end
    local function cover_box(ass,cover,opacity)
        -- The image has the same corners and lies above this, which stays visible while a tooltip hides the image.
        box(ass,cover.x,cover.y,cover.x+cover.w,cover.y+cover.h,theme.switch,.55*opacity,cover.w*.1)
    end

    local function render()
        if (editing and editing.dialog) or not layout or motion.shell<=0 then return end
        local ass = assdraw.ass_new()
        theme=model.theme and model.theme() or default_theme
        local left,top,right,bottom,pane = layout.left,layout.top,layout.right,layout.bottom,layout.pane
        local shell = motion.shell
        local content = shell*(.58+.42*motion.page)
        local offset = layout.direction*math.floor(6*(1-motion.page)+.5)
        local rise = math.floor(4*(1-shell)+.5)
        box(ass,left+1,top+4,right+1,bottom+5,theme.rail,.34*shell,16)
        box(ass,left,top,right,bottom,theme.black,(theme.opacity or .87)*shell,16,.34*shell,theme.rim)
        if layout.wide then
            box(ass,left+5,top+5,pane-5,bottom-5,theme.rail,.34*shell,12)
            label(ass,left+14,top+13,"Rich Presence",16,theme.accent,shell,nil,true)
            for _,item in ipairs(layout.nav) do
                local active = item.title==layout.page
                local highlight = hovered==item.key and motion.hover or 0
                -- Keyboard focus in the sidebar gets an outline, the open page a tint.
                local ring = item.focused and .9*shell or nil
                if active or highlight>0 or ring then
                    box(ass,item.x,item.y,item.r,item.b,theme.focus,(active and .82 or .58*highlight)*shell,8,ring,ring and theme.accent)
                end
                draw_cell(ass,item,item.display,item.x+13,item.y+5,item.r-8,15,active and theme.text or theme.muted,shell)
            end
        end
        label(ass,pane+14+offset,top+10+rise,layout.title,20,theme.text,content,nil,true)
        box(ass,pane+9,top+39,right-9,top+40,theme.rim,.22*shell,.5)
        for _,item in ipairs(layout.rows) do
            local is_pressed = pressed==item.key and not item.disabled
            local highlight = hovered==item.key and motion.hover or 0
            local focus = item.focused and motion.focus or 0
            local inset = is_pressed and 1 or 0
            local x,y,r,b = item.x+inset,item.y+inset,item.r-inset,item.b-inset
            if item.heading then
                -- A group label sits low in its slot, so the space above it separates the groups.
                label(ass,x+5+offset,y+13+rise,item.display.full,12,theme.muted,.9*content,nil,true)
            elseif item.cells then
                for _,cell in ipairs(item.cells) do
                    local hot=hovered==cell.key and motion.hover or 0
                    local chosen=item.focused and cell.cell==item.cell
                    local cx,cy,cr,cb=cell.x,cell.y,cell.r,cell.b
                    if cell.cover then
                        if hot>0 or chosen then
                            box(ass,cx-4,cy-3,cr+4,cb,theme.focus,(chosen and .76 or .52*hot)*content,6,
                                chosen and .9*content or nil,chosen and theme.accent)
                        end
                        cover_box(ass,cell.cover,content)
                        label(ass,cx,cell.cover.y+cell.cover.h+3,fit(cell.title,12,cr-cx),12,theme.text,content)
                        progress_bar(ass,cx,cell.cover.y+cell.cover.h+22,cr,cell.progress,cell.total,content)
                    else
                        local fill=cell.selected or pressed==cell.key
                        box(ass,cx,cy+1,cr,cb-1,fill and theme.accent or theme.hover,(fill and .94 or .5+.42*hot)*content,8)
                        if chosen then box(ass,cx-2,cy-1,cr+2,cb+1,theme.accent,0,9,.9*content,theme.accent) end
                        label(ass,(cx+cr-(cell.dropdown and 14 or 0))/2,cy+6+rise,fit(cell.title,13,cr-cx-(cell.dropdown and 28 or 6),cell.selected),13,
                            fill and theme.ink or theme.text,content,8,cell.selected)
                        if cell.dropdown then icons.down(ass,cr-13,cy+14+rise,fill and theme.ink or theme.accent,content) end
                    end
                end
            elseif item.plain then
                draw_cell(ass,item,item.display,x+5+offset,y+5+rise,item.r-9,15,theme.text,content)
            elseif item.primary or is_pressed then
                box(ass,x,y,r,b,theme.accent,(is_pressed and .81 or .96)*content)
                -- The fill is the accent itself, so the focus outline sits just outside the row.
                if item.focused and focus>0 then box(ass,x-3,y-3,r+3,b+3,theme.accent,0,10,focus*.9*content,theme.accent) end
            else
                -- Read-only rows carry no fill. Actions get an accent-tinted fill so they read as buttons.
                if item.disabled then box(ass,x,y,r,b,theme.row,.22*content)
                elseif item.action then box(ass,x,y,r,b,theme.hover,.62*content)
                else box(ass,x,y,r,b,theme.row,.61*content) end
                local emphasis = math.max(.76*focus,.52*highlight)
                -- Keyboard focus adds an accent outline to the tint; hover is the tint alone.
                local ring = item.focused and focus*.9*content or nil
                if emphasis>0 then box(ass,x,y,r,b,theme.focus,emphasis*content,nil,ring,ring and theme.accent) end
            end
            local color = (item.primary or is_pressed) and theme.ink or (item.disabled and theme.muted or theme.text)
            if item.editor and editing then
                box(ass,x+2,y+2,r-2,b-2,theme.hover,content,7,.65,theme.rim)
                local value=editing.selected and editing.value or editing.value:sub(1,editing.cursor).."│"..editing.value:sub(editing.cursor+1)
                local left=x+12
                local right=r-12
                local shift=editing.selected and 0 or math.max(0,measure(editing.value:sub(1,editing.cursor),15)-(right-left-18))
                if editing.selected then box(ass,left-3,y+4,math.min(right,left+measure(value,15)+4),b-4,theme.focus,content,4) end
                local clip=string.format("\\clip(%d,%d,%d,%d)",math.ceil(left),math.floor(y),math.floor(right),math.ceil(b))
                label(ass,left-shift,y+5,escape(value),15,theme.text,content,nil,false,clip)
            elseif item.stepper then
                -- One small pill holds minus, the number and plus, at the edge where other rows have their value.
                local minus,plus=item.stepper[1],item.stepper[2]
                label(ass,x+13+offset,y+5+rise,escape(item.caption),15,theme.text,content)
                if item.note then label(ass,minus.x-10,y+7+rise,escape(item.note),13,theme.muted,content,9) end
                box(ass,minus.x,y+3,plus.r,b-3,theme.rail,.55*content,11,.30*content,theme.rim)
                for _,button in ipairs(item.stepper) do
                    local active=hovered==button.key and motion.hover or 0
                    local down=pressed==button.key
                    local cx,cy=(button.x+button.r)/2,(y+b)/2
                    if active>0 or down then badge(ass,cx,cy,11,theme.accent,(down and .5 or .3*active)*content) end
                    icons[button==plus and "plus" or "minus"](ass,cx,cy,theme.accent,content,theme.ink)
                end
                label(ass,(minus.r+plus.x)/2,y+5+rise,escape(item.value_text),15,item.changed and theme.accent or theme.text,content,8,true)
            elseif item.slider then
                local s=item.slider
                local track,mid=s.last-s.first,(y+b)/2
                local function at(value) return s.first+track*math.max(0,math.min(1,value/s.max)) end
                label(ass,x+13+offset,y+5+rise,escape(item.caption),15,theme.text,content)
                box(ass,s.first,mid-2,s.last,mid+2,theme.switch,.85*content,2)
                if s.value>0 then box(ass,s.first,mid-2,at(s.value),mid+2,theme.accent,content,2) end
                -- A small mark stays where the saved score is.
                if s.was and s.was~=s.value then box(ass,at(s.was)-1,mid-6,at(s.was)+1,mid+6,theme.muted,.9*content,1) end
                local size=(slider_drag==item.key or hovered==item.key..":track") and 7 or 6
                box(ass,at(s.value)-size,mid-size,at(s.value)+size,mid+size,theme.accent,content,size)
                label(ass,r-11,y+6+rise,fit(s.text,14,r-s.last-24),14,item.changed and theme.accent or theme.text,content,9)
            elseif item.media then
                local m=item.media
                cover_box(ass,m.cover,content)
                local left,edge=m.cover.x+m.cover.w+11,m.step and m.step.x-10 or r-11
                local big=m.large and 3 or 0
                local clip=string.format("\\clip(%d,%d,%d,%d)",math.ceil(left),math.floor(y),math.floor(edge),math.ceil(b))
                local shift=hovered==item.key and math.min(item.display.overflow,math.floor(motion.scroll)) or 0
                label(ass,left-shift,y+(m.large and 10 or 6)+rise,item.display.full,15+big,theme.text,content,nil,true,clip)
                label(ass,left,y+(m.large and 36 or 26)+rise,fit(m.detail,13,edge-left),13,theme.muted,content)
                if m.extra then label(ass,left,y+55+rise,fit(m.extra,13,edge-left),13,theme[m.extra_state or "muted"] or default_theme[m.extra_state],content) end
                progress_bar(ass,left,b-10,edge,m.progress,m.total,content)
                if m.step then
                    local hot,down=hovered==m.step.key and motion.hover or 0,pressed==m.step.key
                    local mid=(y+b)/2
                    box(ass,m.step.x,mid-13,m.step.r,mid+13,down and theme.accent or theme.hover,(down and .95 or .6+.4*hot)*content,9)
                    label(ass,(m.step.x+m.step.r)/2,mid-9,"+1",14,down and theme.ink or theme.accent,content,8,true)
                end
            elseif not item.plain and not item.heading and not item.cells then
                draw_cell(ass,item,item.display,x+13+offset,y+5+rise,item.label_right,15,color,content,false,item.primary)
            end
            if item.value then
                -- Accent marks what can be changed. Read-only values use body text, status its own color.
                local status = item.status and (theme[item.status] or default_theme[item.status])
                local color = item.primary and theme.ink or status or (item.disabled and theme.text or theme.accent)
                if item.change and item.value.overflow==0 then
                    local filled=item.primary or is_pressed
                    draw_change(ass,item,y+6+rise,filled and theme.ink or theme.accent,filled and theme.accent or theme.ink,
                        filled and theme.ink or theme.muted,content)
                else draw_cell(ass,item,item.value,item.label_right+12,y+6+rise,item.value_right,14,color,content,true) end
                if status then
                    local start=item.value.overflow>0 and item.label_right+12 or item.value_right-measure(item.value_text,14)
                    icons.dot(ass,start-10,y+14+rise,status,content)
                end
            end
            if item.icon then
                icons[item.icon](ass,r-17,y+14+rise,is_pressed and theme.ink or theme.accent,content)
            end
            if item.toggle~=nil then
                local sx = r-46
                local knob = sx+(item.toggle and 20 or 3)
                box(ass,sx,y+6,sx+36,y+23,item.toggle and theme.accent or theme.switch,content,8)
                box(ass,knob,y+8,knob+13,y+21,item.toggle and theme.ink or theme.text,content,6)
            end
        end
        for _,item in ipairs(layout.footer) do
            local emphasis = hovered==item.key and motion.hover or 0
            local inset = pressed==item.key and 1 or 0
            if item.icon then
                icons[item.icon](ass,(item.x+item.r)/2,(item.y+item.b)/2+inset,theme.hover,(.7+.3*emphasis)*shell,theme.text)
            else
                box(ass,item.x+inset,item.y+inset,item.r-inset,item.b-inset,
                    item.primary and theme.accent or theme.hover,(item.primary and .95 or .38+.48*emphasis)*shell)
                if item.focused then box(ass,item.x-3,item.y-3,item.r+3,item.b+3,theme.accent,0,10,.9*shell,theme.accent) end
                label(ass,item.x+12,item.y+5+inset,escape(item.title),14,item.primary and theme.ink or theme.accent,shell,nil,true)
            end
        end
        if layout.scroll then
            local scroll = layout.scroll
            box(ass,right-6,scroll.start,right-2,scroll.finish,theme.rim,.25*shell,2)
            box(ass,right-6,scroll.first,right-2,scroll.last,theme.accent,(drag and 1 or .8)*shell,2)
        end
        local place=layout.card
        if place then
            place.large_loaded=model.card_images and model.card_images.large_ready and model.card_images.large_ready(place.card.large_image)
            place.small_loaded=model.card_images and model.card_images.small_ready and model.card_images.small_ready(place.card.small_image)
            draw_card(ass,place,shell)
        end
        if model.card_images or model.covers then
            -- Images are drawn above the panel, so each one is hidden only while a tooltip or dropdown overlaps it.
            -- The 4 px margin covers the slide-in animation of both popups.
            local popup=layout.dropdown
            local function covered(x,y,size,tall)
                if shell<1 then return true end
                local r,b=x+size,y+(tall or size)
                return (tooltip and tooltip.x<r and tooltip.x+tooltip.width>x
                        and tooltip.y<b and tooltip.y+tooltip.height+4>y)
                    or (popup and popup.x<r and popup.r>x and popup.y-4<b and popup.b+4>y)
            end
            local function at(value) return math.floor(value*scale) end
            if model.covers then
                local list={}
                for _,cover in ipairs(layout.covers) do
                    if cover.url and not covered(cover.x,cover.y,cover.w,cover.h) then
                        list[#list+1]={url=cover.url,x=at(cover.x),y=at(cover.y),w=at(cover.w),h=at(cover.h)}
                    end
                end
                model.covers.show(list)
            end
            if model.card_images then model.card_images.show(place and not covered(place.x+14,place.y+38,place.art) and place.card.large_image,
                place and at(place.x+14),place and at(place.y+38),place and at(place.art),
                place and not covered(place.badge_x,place.badge_y,place.badge) and place.card.small_image,
                place and at(place.badge_x),place and at(place.badge_y),place and at(place.badge)) end
        end
        if layout.dropdown then
            local popup=layout.dropdown
            local open=motion.dropdown
            local y_offset=math.floor((1-open)*(popup.above and 4 or -4)+.5)
            local opacity=shell*open
            box(ass,popup.x+1,popup.y+3+y_offset,popup.r+1,popup.b+4+y_offset,theme.black,.45*opacity,11)
            box(ass,popup.x,popup.y+y_offset,popup.r,popup.b+y_offset,theme.hint,.99*opacity,11,.65*opacity,theme.rim)
            for _,item in ipairs(popup.rows) do
                local emphasis=item.focused and .95 or hovered==item.key and .65 or item.selected and .34 or 0
                if emphasis>0 then box(ass,item.x,item.y+y_offset,item.r,item.b+y_offset,theme.focus,emphasis*opacity,7) end
                local color=item.disabled and theme.muted or item.selected and theme.accent or theme.text
                local item_opacity=item.disabled and .58*opacity or opacity
                icons[item.selected and "check" or "empty"](ass,item.x+15,item.y+14+y_offset,
                    item.selected and theme.accent or theme.muted,item_opacity,theme.ink)
                draw_cell(ass,item,item.display,item.x+31,item.y+5+y_offset,item.r-8,15,color,item_opacity,false,item.selected)
            end
            if popup.scroll then
                local bar=popup.scroll
                box(ass,popup.r-7,bar.start+y_offset,popup.r-3,bar.finish+y_offset,theme.rim,.30*opacity,2)
                box(ass,popup.r-7,bar.first+y_offset,popup.r-3,bar.last+y_offset,theme.accent,.85*opacity,2)
            end
        end
        if tooltip and motion.hint>0 then
            local tip = tooltip
            local opacity = shell*motion.hint
            local y = tip.y + math.floor(4*(1-motion.hint)+.5)
            box(ass,tip.x,y,tip.x+tip.width,y+tip.height,theme.hint,.97*opacity,12,.45*opacity,theme.rim)
            for _,line in ipairs(tip.lines) do
                local line_y=line.y-tip.scroll
                if line_y>=8 and line_y+line.size+3<=tip.height-(tip.max_scroll>0 and 25 or 4) then
                    label(ass,tip.x+line.x,y+line_y,line.text,line.size,line.color,opacity,nil,line.bold)
                    if line.current then icons.current(ass,tip.x+17,y+line_y+7,line.color,opacity) end
                end
            end
            if tip.max_scroll>0 then
                label(ass,tip.x+12,y+tip.height-21,"Scroll to read the full tooltip",12,theme.accent,opacity)
            end
        end
        paint(ass,layout.w,layout.h)
    end

    -- Rows the keyboard can land on: not group labels, read-only values or disabled actions.
    local function selectable(row)
        return not row.heading and not row.disabled and (row.run or row.adjust or row.editor or row.cells) ~= nil
    end

    local function stop_animation()
        if animation_timer then animation_timer:kill(); animation_timer=nil end
    end

    local function tick()
        local now = mp.get_time()
        for key,tween in pairs(tweens) do
            local progress = math.min(1,(now-tween.start)/tween.duration)
            local eased=tween.linear and progress or 1-(1-progress)^3
            motion[key] = tween.from+(tween.to-tween.from)*eased
            if progress==1 then
                motion[key]=tween.to
                tweens[key]=nil
            end
        end
        if motion.hint==0 then tooltip=nil end
        if not ui.open and motion.shell==0 then
            remove_overlay()
            if model.backdrop then model.backdrop() end
            layout=nil
        else
            render()
        end
        if not next(tweens) then stop_animation() end
    end

    local function animate(key, from, to, duration, linear)
        if model.animate==false or from==to then
            motion[key],tweens[key] = to,nil
            return
        end
        motion[key] = from
        tweens[key] = {from=from,to=to,start=mp.get_time(),duration=duration,linear=linear}
        if not animation_timer then animation_timer=mp.add_periodic_timer(1/60,tick) end
    end

    local function clear_hover(immediate)
        if hover_timer then hover_timer:kill(); hover_timer=nil end
        if focus_timer then focus_timer:kill(); focus_timer=nil end
        hovered=nil
        motion.hover,tweens.hover=0,nil
        motion.scroll,tweens.scroll=0,nil
        if immediate or motion.hint==0 or model.animate==false then
            motion.hint,tweens.hint,tooltip=0,nil,nil
        else
            animate("hint", motion.hint, 0, .10)
        end
    end

    local function wrap(text, width, size, bold)
        if bold then width=width/bold_scale end
        local space=advance(" ")*size*font_scale
        local lines,line,used = {},"",0
        for word in text:gmatch("%S+") do
            local length=measure(word,size)
            if line~="" and used+length+space>width then
                lines[#lines+1]=line
                line,used="",0
            end
            if length>width then
                for ch in word:gmatch(utf8_char) do
                    local pixels=advance(ch)*size*font_scale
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
        local function line(text,x,y,size,color,bold)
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
        if not beside then
            if layout.bottom+8<=ceiling then y=layout.bottom+8
            elseif layout.top-height-8>=layout.min_top then y=layout.top-height-8
            else y=target.y-height-8 end
        end
        return {x=x,y=math.max(layout.min_top,math.min(y,ceiling)),width=width,height=height,
            key=target.key,lines=lines,max_scroll=max_scroll,scroll=0}
    end

    local function unbind()
        for _,id in ipairs(keys) do mp.remove_key_binding(id) end
        keys = {}
        mp.disable_key_bindings(mouse_section)
    end

    local function bind(key, fn, opts)
        local id = (model.compact and "rich_presence_ask_" or "rich_presence_sheet_") .. key
        mp.add_forced_key_binding(key,id,fn,opts)
        keys[#keys+1] = id
    end

    local function cancel_dropdown_timer()
        if dropdown_timer then dropdown_timer:kill(); dropdown_timer=nil end
    end

    function ui.close()
        if not ui.open then return end
        ui.open=false
        ui.keyboard,ui.sidebar=nil,nil
        ui.dismiss_choices(false)
        if editing and editing.dialog and input.terminate then input.terminate() end
        hide_images()
        clear_hover(true)
        if refresh_timer then refresh_timer:kill(); refresh_timer=nil end
        mp.unobserve_property(ui.draw)
        mp.unobserve_property(ui.mouse_moved)
        unbind()
        -- Reopening the panel returns to the section that was open.
        ui.resume=nil
        local sections={}
        for _,name in ipairs(model.sections or {}) do sections[name]=true end
        for i=#ui.stack+1,1,-1 do
            local name=i>#ui.stack and ui.page or ui.stack[i]
            if sections[name] then ui.resume=name; break end
        end
        ui.stack,ui.hits,pressed,editing,drag,dropdown = {},{},nil,nil,nil,nil
        model.closed()
        tweens={}
        if layout and overlay then animate("shell",motion.shell,0,.14) end
        if not tweens.shell then
            stop_animation()
            remove_overlay()
            layout=nil
            motion.shell=0
        end
        -- The blur stays behind the panel while it fades out, then goes with it.
        if not tweens.shell and model.backdrop then model.backdrop() end
    end

    local function show_page(page, direction)
        ui.dismiss_choices(false)
        if editing and stop_edit then stop_edit(false) end
        if model.changed then model.changed() end
        if layout then layout.direction=direction end
        ui.page=page
        pressed,drag=nil,nil
        clear_hover(true)
        animate("page",0,1,.16)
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
        if not force and model.before_leave and model.before_leave(ui.page,function() ui.back(true) end)==false then return end
        if model.leaving then model.leaving(ui.page) end
        local page = table.remove(ui.stack)
        if page then show_page(page,-1) else ui.close() end
    end

    function ui.dismiss_choices(redraw)
        if not dropdown then return end
        cancel_dropdown_timer()
        dropdown=nil
        if layout then layout.dropdown=nil end
        motion.dropdown,tweens.dropdown=0,nil
        pressed,drag=nil,nil
        clear_hover(true)
        if redraw~=false then ui.draw() end
    end

    function ui.choose(id, entries, on_select)
        if dropdown and dropdown.id==id then ui.dismiss_choices(); return end
        ui.dismiss_choices(false)
        local focus
        for i,entry in ipairs(entries) do
            if not entry.disabled and (not focus or entry.selected) then focus=i end
        end
        dropdown={id=id,entries=entries,on_select=on_select,focus=focus or 1,top=1,reveal=true,mouse=pointer_action==true}
        pressed,drag=nil,nil
        clear_hover(true)
        animate("dropdown",.12,1,.14)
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

    function ui.draw()
        if not ui.open or (editing and editing.dialog) then return end
        local rows=model.rows(ui.page)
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
                    rows[i]={id=row.id,label=editing.prompt,editor=true}
                    found=true
                    break
                end
            end
            if not found then rows[#rows+1]={id=editing.id,label=editing.prompt,editor=true} end
        end
        local mem = ui.memory[ui.page] or {focus=1,top=1}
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
                clear_hover(true)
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
            if model.compact then lines[#lines+1]=model.footer().." · Esc" end
            local frame=table.concat(lines,"\n")
            if frame~=last_terminal then mp.set_property("term-status-msg",frame); last_terminal=frame end
            ui.terminal=true
            return
        end
        if ui.terminal then
            mp.set_property("term-status-msg",ui.old_term)
            ui.terminal,last_terminal=false,nil
        end
        scale=factor
        local left,right,pane,wide,position,min_top,max_bottom = columns(w,h)
        -- Sidebar focus ends when the sidebar does, for example after the window gets smaller.
        if not wide then ui.sidebar=nil end
        local available = math.max(1,math.floor((math.min(h*(model.compact and .76 or .80)-min_top,max_bottom-min_top)-88)/row_step))
        -- Rows can be taller than one line, so the viewport is measured in row heights.
        local inner=right-pane-16
        local spans,places,total={},{},0
        for i,row in ipairs(rows) do
            -- A docked row is the last one. It is drawn only as the footer button, where the keyboard reaches it too.
            spans[i]=row.docked and 0 or row.span or 1
            if row.cells then spans[i],places[i]=cell_layout(row,inner,available) end
            total=total+spans[i]
        end
        local function last_row(top)
            local used,i=0,top
            while rows[i] and (i==top or used+spans[i]<=available) do used=used+spans[i]; i=i+1 end
            return i-1
        end
        local limit,below=#rows,spans[#rows] or 1
        while limit>1 and below+spans[limit-1]<=available do limit=limit-1; below=below+spans[limit] end
        limit=math.max(1,limit)
        local shown = math.max(1,math.min(total,available))
        local height = 88+row_step*math.max(shown,wide and #model.sections or 0)
        local top = position:match("^bottom%-") and math.max(min_top,max_bottom-height) or min_top
        if position=="center" then top=math.max(min_top,math.min((h-height)/2,max_bottom-height)) end
        local bottom = top+height
        local bounds = {math.floor(left*scale),math.floor(top*scale),math.ceil(right*scale),math.ceil(bottom*scale)}
        if model.backdrop then
            theme=model.theme and model.theme() or default_theme
            model.backdrop(bounds,16*scale,theme.blur,theme.strength,theme.method)
        end
        local bounds_key = table.concat(bounds,":")
        if not layout or layout.bounds~=bounds_key then
            clear_hover(true)
            pressed=nil
        end
        local previous = layout
        layout = {w=math.floor(w),h=math.floor(h),left=left,top=top,right=right,bottom=bottom,pane=pane,wide=wide,
            min_top=min_top,max_bottom=max_bottom,
            title=fit(editing and editing.prompt or (ui.page=="Menu" and "Rich Presence" or named(ui.page)),20,right-pane-(model.compact and 57 or 36),true),
            page=ui.page,direction=previous and previous.direction or 1,
            bounds=bounds_key,focus=mem.id,nav={},rows={},footer={},cells={},covers={}}
        ui.hits={}
        local function hit(group,x,y,r,b,id,key,fn,title,tip)
            local item={x=x,y=y,r=r,b=b,id=id,key=key,fn=fn,title=title,tip=tip}
            group[#group+1]=item
            ui.hits[#ui.hits+1]=item
            return item
        end
        if wide then
            for i,page in ipairs(model.sections) do
                local y=top+44+(i-1)*row_step
                local key="nav"..i
                local item=hit(layout.nav,left+6,y,pane-6,y+row_height,key,key,function()
                    local function go()
                        if model.leaving then model.leaving(ui.page) end
                        ui.stack={"Menu"}
                        show_page(page,1)
                    end
                    if model.before_leave and model.before_leave(ui.page,go)==false then return end
                    go()
                end,page,model.help and model.help(page))
                item.display=display(named(page),15,item.r-item.x-21)
                item.focused=ui.sidebar==i
            end
        end
        mem.top=math.max(1,math.min(mem.top,limit))
        if mem.reveal then
            mem.top=math.min(mem.top,math.max(1,mem.focus))
            while last_row(mem.top)<mem.focus do mem.top=mem.top+1 end
            mem.reveal=nil
        end
        local used,last=0,last_row(mem.top)
        if rows[last] and rows[last].docked then last=last-1 end
        for i=mem.top,last do
            local row=rows[i]
            local y=top+44+used*row_step
            local tall=y+spans[i]*row_step-(row_step-row_height)
            used=used+spans[i]
            local key="row:"..(row.id or i)
            local item,step
            if row.stepper then
                local buttons={}
                local number=math.max(40,measure(row.label:match("   (.+)$") or "",15)+12)
                for _,button in ipairs({{-1,"−","Decrease by one.",right-76-number,right-46-number},
                    {1,"+","Increase by one.",right-46,right-16}}) do
                    hit(buttons,button[4],y,button[5],y+row_height,i,key..button[2],
                        function() row.adjust(button[1]) end,button[2],button[3].." Nothing is sent until you apply it.")
                end
                item=hit(layout.rows,pane+8,y,right-8,tall,i,key,row.run,row.label,row.tip)
                item.stepper,item.note,item.changed=buttons,row.note,row.changed
            elseif row.slider and not row.editor then
                local s=row.slider
                local first,last=pane+22+math.max(56,measure(row.label:match("^(.-)   ") or "",15)+8),right-104
                -- The whole height of the row takes the pointer, not only the thin track.
                local track=hit({},first-8,y,last+8,tall,i,key..":track",function() end,row.label,row.tip)
                track.slide=function(at)
                    s.set(math.floor(math.max(0,math.min(1,(at-first)/(last-first)))*s.max/s.step+.5)*s.step)
                end
                item=hit(layout.rows,pane+8,y,right-8,tall,i,key,row.run,row.label,row.tip)
                item.slider={first=first,last=last,value=s.value,was=s.was,max=s.max,text=s.text}
                item.changed=row.changed
            elseif row.cells then
                local cells={}
                for n,cell in ipairs(row.cells) do
                    local place=places[i][n]
                    local x=pane+8+place.x
                    local part=hit(layout.cells,x,y+place.y,x+place.w,y+place.y+place.h,i,"row:"..(cell.id or key.."/"..n),
                        cell.run,cell.label,cell.tip or row.tip)
                    part.cell,part.row,part.selected,part.dropdown=n,row,cell.selected,cell.dropdown
                    if row.tiles then
                        part.cover={url=cell.cover,x=x,y=part.y,w=place.w,h=place.w*1.5}
                        part.progress,part.total=cell.progress,cell.total
                        part.value_text=cell.detail
                        layout.covers[#layout.covers+1]=part.cover
                    end
                    cells[n]=part
                end
                item={x=pane+8,y=y,r=right-8,b=tall,id=i,key=key,title=row.label,tip=row.tip,cells=cells,cell=ui.cell(row)}
                layout.rows[#layout.rows+1]=item
            else
                if row.media and row.media.step then
                    step=hit({},right-58,y,right-14,tall,i,key..":step",row.media.step,"+1",row.media.step_tip)
                end
                item=hit(layout.rows,pane+8,y,right-8,tall,i,key,not row.disabled and row.run or nil,row.label,row.tip)
            end
            item.focused,item.disabled,item.primary,item.toggle,item.adjust,item.plain = mem.focus==i and not ui.sidebar,row.disabled,row.primary,row.toggle,row.adjust,row.plain
            item.editor,item.dropdown,item.heading,item.status=row.editor,row.dropdown,row.heading,row.status
            item.avatar=row.avatar
            item.change=row.change
            if row.media then
                local m=row.media
                local h=tall-y-8
                item.media={cover={url=m.cover,x=item.x+5,y=y+4,w=h/1.5,h=h},step=step,detail=m.detail,extra=m.extra,
                    extra_state=m.extra_state,progress=m.progress,total=m.total,large=m.large}
                layout.covers[#layout.covers+1]=item.media.cover
            end
            local title,value=row.label:match("^(.-)   (.+)$")
            if row.heading then title,value=nil,nil end
            item.caption,item.value_text,item.link=title or row.label,value,row.link
            if item.stepper or item.slider or item.media or item.cells then value=nil end
            -- A chevron only where a row opens a page; dropdowns and links get their own glyph.
            item.icon=not row.disabled and not row.primary and row.toggle==nil and
                (row.link and "external" or row.expanded and "up" or row.dropdown and "down" or row.opens and "right") or nil
            item.action=item.fn~=nil and not item.icon and not row.adjust and not row.stepper and row.toggle==nil and not row.primary
                and not item.media and not item.slider
            local label_left=item.x+(row.plain and 5 or 13)
            local inset=row.avatar and 52 or item.icon and 33 or 11
            item.label_right=item.r-inset
            if row.toggle~=nil then
                item.label_right=item.r-49
            elseif value then
                item.value_right=item.label_right
                local space=item.value_right-label_left-12
                local title_width=measure(title,15,row.primary)+6
                local value_width=measure(value,14)+4+(row.status and 17 or row.change and 18 or 0)
                local value_space=math.min(value_width,space-math.min(title_width,math.floor(space*.48)))
                item.label_right=item.value_right-value_space-12
                item.value=display(value,14,value_space)
            end
            item.display=display(item.caption,15,item.label_right-label_left-6,row.primary)
            if item.media then
                local m=item.media
                item.display=display(row.media.title,m.large and 18 or 15,(step and step.x-10 or item.r-11)-(m.cover.x+m.cover.w+11),true)
                item.icon,item.tip_title=nil,row.media.title
            end
        end
        if editing then
            local mid=(pane+right)/2
            hit(layout.footer,pane+8,bottom-35,mid-3,bottom-7,"cancel","cancel",function() stop_edit(false) end,"Cancel","Discard this edit.")
            local save=hit(layout.footer,mid+3,bottom-35,right-8,bottom-7,"save","save",function() stop_edit(true) end,"Done","Use the entered value.")
            save.primary=true
        elseif model.compact then
            hit(layout.footer,right-38,top+6,right-8,top+34,"close","close",ui.close,"Close",
                "Dismiss this prompt and keep the update for later.").icon="close"
            hit(layout.footer,pane+8,bottom-35,right-8,bottom-7,"later","later",ui.close,
                model.footer()..(ui.keyboard and "" or " · Tab for keys"),
                "Keep this update for later and let mpv continue.")
        elseif ui.page=="Appearance" then
            local mid=(pane+right)/2
            hit(layout.footer,pane+8,bottom-35,mid-3,bottom-7,"cancel","cancel",function() ui.back(true) end,"Cancel","Discard the unsaved preview.")
            for i,row in ipairs(rows) do
                if row.docked then
                    local apply=hit(layout.footer,mid+3,bottom-35,right-8,bottom-7,"apply","apply",row.run,"Apply",row.tip)
                    apply.primary,apply.focused=true,mem.focus==i and not ui.sidebar
                    break
                end
            end
        elseif save_row then
            -- Save stays in view while a long entry scrolls.
            local mid=(pane+right)/2
            hit(layout.footer,pane+8,bottom-35,mid-3,bottom-7,"back","back",ui.escape,"Back","Return to the previous page. Your edits stay here until the panel closes.")
            hit(layout.footer,mid+3,bottom-35,right-8,bottom-7,"apply","apply",save_row.run,save_row.footer,save_row.tip).primary=true
        else
            local closes=ui.page=="Menu" or (wide and #ui.stack<=1)
            hit(layout.footer,pane+8,bottom-35,right-8,bottom-7,"back","back",ui.escape,closes and "Close" or "Back",
                closes and "Close the panel." or "Return to the previous page.")
        end
        if total>available then
            local size=shown*row_step-3
            local before=0
            for i=1,mem.top-1 do before=before+spans[i] end
            local first=top+45+size*before/total
            layout.scroll={first=first,last=math.min(top+45+size,first+size*shown/total),
                start=top+45, finish=top+45+size, limit=limit, page_size=math.max(1,last_row(mem.top)-mem.top+1)}
        end
        if dropdown then
            local anchor
            for _,item in ipairs(layout.rows) do
                if item.key=="row:"..dropdown.id then anchor=item; break end
            end
            for _,item in ipairs(layout.cells) do
                if item.key=="row:"..dropdown.id then anchor=item; break end
            end
            if anchor then
                local step, pad, gap = 30, 5, 2
                local capacity=math.max(1,math.min(7,#dropdown.entries))
                local below=math.max(0,math.floor((max_bottom-anchor.b-gap-pad*2)/step))
                local above=math.max(0,math.floor((anchor.y-min_top-gap-pad*2)/step))
                local upward=below<capacity and above>below
                local visible=math.max(1,math.min(capacity,upward and above or below))
                local size=visible*step+pad*2
                local edge=anchor.r
                local width=190
                for _,entry in ipairs(dropdown.entries) do width=math.max(width,measure(entry.label,15,true)+58) end
                width=math.min(width,anchor.cell and inner or anchor.r-anchor.x,320)
                if anchor.cell then edge=math.max(anchor.r,pane+8+width) end
                local y=upward and anchor.y-gap-size or anchor.b+gap
                y=math.max(min_top,math.min(y,max_bottom-size))
                local popup={x=edge-width,y=y,r=edge,b=y+size,above=upward,rows={},anchor=anchor}
                layout.dropdown=popup
                dropdown.limit=#dropdown.entries-visible+1
                if dropdown.reveal then
                    dropdown.top=math.max(dropdown.focus-visible+1,math.min(dropdown.top,dropdown.focus))
                    dropdown.reveal=nil
                end
                dropdown.top=math.min(dropdown.top,dropdown.limit)
                for i=dropdown.top,dropdown.top+visible-1 do
                    local entry=dropdown.entries[i]
                    local top=y+pad+(i-dropdown.top)*step
                    local item=hit(popup.rows,popup.x+pad,top,edge-(dropdown.limit>1 and 11 or pad),top+step-1,
                        i,"choice:"..i,not entry.disabled and function() choose_entry(i) end or nil,entry.label,entry.detail)
                    item.display=display(entry.label,15,width-55,entry.selected)
                    item.focused,item.selected,item.disabled=i==dropdown.focus,entry.selected,entry.disabled
                end
                if dropdown.limit>1 then
                    local length=visible*step
                    local first=y+pad+length*(dropdown.top-1)/#dropdown.entries
                    popup.scroll={start=y+pad,finish=y+pad+length,first=first,
                        last=first+length*visible/#dropdown.entries,limit=dropdown.limit,page_size=visible}
                end
            else ui.dismiss_choices(false) end
        end
        local popup=layout.dropdown
        if popup then
            bounds[2]=math.min(bounds[2],math.floor(popup.y*scale))
            bounds[4]=math.max(bounds[4],math.ceil(popup.b*scale))
        end
        local preview=not model.compact and not editing and model.card_preview and model.card_preview(ui.page)
        if preview then
            local h=card_height(preview)
            local card_width,card_image=card_size(preview)
            local space_right=layout.w-layout.right>=card_width+24
            local space_left=layout.left>=card_width+24
            if (space_right or space_left) and h<=layout.max_bottom-layout.min_top then
                local x=space_right and layout.right+12 or layout.left-card_width-12
                local y=math.max(layout.min_top,math.min(top,layout.max_bottom-h))
                -- The badge centre and ring match the notch the plugin cuts into the artwork.
                local badge=math.floor(card_image*.34)
                local centre=card_image*.881
                layout.card={card=preview,x=x,y=y,w=card_width,h=h,badge=badge,art=card_image,
                    text_height=#card_lines(preview)*19+((preview.start or preview["end"]) and 24 or 0),
                    badge_x=math.floor(x+14+centre-badge/2),badge_y=math.floor(y+38+centre-badge/2)}
            end
        end
        if model.avatar then
            local avatar
            for _,item in ipairs(layout.rows) do
                if item.avatar and not (popup and popup.x<item.r-24 and popup.r>item.r-47
                    and popup.y<item.y+26 and popup.b>item.y+3) then avatar=item; break end
            end
            model.avatar(avatar and avatar.avatar,avatar and math.floor((avatar.r-47)*scale),
                avatar and math.floor((avatar.y+3)*scale),avatar and math.max(16,math.floor(23*scale)))
        end
        local mouse_bounds=table.concat(bounds,":")
        if not previous or previous.mouse_bounds~=mouse_bounds then
            mp.set_mouse_area(bounds[1],bounds[2],bounds[3],bounds[4],mouse_section)
        end
        layout.mouse_bounds=mouse_bounds
        if previous and previous.page==ui.page and previous.focus~=mem.id then animate("focus",.4,1,.11) end
        if tooltip then
            local updated
            for _,target in ipairs(ui.hits) do
                if target.key==tooltip.key and target.tip then updated=make_tip(target); break end
            end
            if updated then updated.scroll=math.min(tooltip.scroll,updated.max_scroll) end
            tooltip=updated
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
        if ui.sidebar and layout and layout.wide then
            ui.sidebar=math.max(1,math.min(#model.sections,ui.sidebar+delta))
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
            mem.top=math.max(1,(mem.top or 1)+delta)
            mem.reveal=false
            ui.draw()
            return
        end
        if rows[i] then mem.focus=i end
        -- With nothing usable above, show the page from the top, labels and status included.
        local above=false
        for k=1,mem.focus-1 do if selectable(rows[k]) then above=true; break end end
        if not above then mem.top=1 end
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
                        tooltip=make_tip(target)
                        animate("hint",.18,1,.13)
                        render()
                        return
                    end
                end
            end
        end)
    end

    -- Esc and Back on a section page opened from the sidebar close the panel. Going back would
    -- open the section list, which repeats the sidebar.
    function ui.escape()
        if dropdown then ui.dismiss_choices(); return end
        if layout and layout.wide and #ui.stack<=1 then
            if model.before_leave and model.before_leave(ui.page,ui.close)==false then return end
            if model.leaving then model.leaving(ui.page) end
            ui.close()
        else ui.back() end
    end

    -- Left and Backspace go back. On a section page beside the sidebar they move focus to the sidebar.
    function ui.leave()
        if dropdown then ui.dismiss_choices(); return end
        if layout and layout.wide and #ui.stack<=1 then
            for i,name in ipairs(model.sections) do if name==ui.page then ui.sidebar=i end end
            ui.sidebar=ui.sidebar or 1
            clear_hover(true)
            ui.draw()
        else ui.back() end
    end

    function ui.toggle_sidebar()
        if not layout or not layout.wide or dropdown then return end
        if ui.sidebar then ui.sidebar=nil; ui.draw() else ui.leave() end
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
        local row=not dropdown and not ui.sidebar and mem and model.rows(ui.page)[mem.focus]
        if row and row.media and row.media.step then row.media.step(); ui.draw() end
    end

    local function activate(delta)
        if dropdown then
            if delta==-1 then ui.dismiss_choices() else choose_entry(dropdown.focus) end
            return
        end
        if ui.sidebar and layout and layout.wide then
            if delta==-1 then return end
            local item=layout.nav[ui.sidebar]
            ui.sidebar=nil
            if item and item.title~=ui.page then item.fn() else ui.draw() end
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
        elseif row and not row.disabled and delta and row.adjust then row.adjust(delta); ui.draw()
        elseif delta==-1 and not model.compact then ui.leave()
        elseif row and not row.disabled and row.run and (not delta or (delta==1 and (row.dropdown or row.opens))) then
            row.run(); ui.draw()
        end
    end

    local function scroll_to(value, popup)
        local mem=popup and dropdown or ui.memory[ui.page]
        local bar=popup and layout.dropdown.scroll or layout.scroll
        local top=math.max(1,math.min(bar.limit,value))
        if top==mem.top then return end
        mem.top=top
        clear_hover(true)
        ui.draw()
    end

    local function inside(item,x,y)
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

    local function pointer(event)
        if not ui.open or not layout or (editing and editing.dialog) then return end
        local x,y=mp.get_mouse_pos()
        x,y=x/scale,y/scale
        local popup=layout.dropdown
        local in_popup=inside(popup,x,y)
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
                render()
            elseif event=="hover" then
                local travel=bar.finish-bar.start-(bar.last-bar.first)
                if travel>0 then scroll_to(1+math.floor((y-bar.start-drag.offset)/travel*(bar.limit-1)+.5),drag.popup) end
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
                    render()
                else
                    local mem=popup_bar and dropdown or ui.memory[ui.page]
                    scroll_to(mem.top+(y<bar.first and -bar.page_size or bar.page_size),popup_bar)
                end
            elseif event=="hover" and hovered then
                clear_hover(true)
                render()
            end
            return
        end
        local target
        for _,item in ipairs(in_popup and popup.rows or ui.hits) do
            if inside(item,x,y) and (in_popup or not item.key:match("^choice:")) then target=item; break end
        end
        if editing and target and target.key~="save" and target.key~="cancel" then target=nil end
        local key=target and target.key
        if event=="hover" then
            if popup and not in_popup then target,key=nil,nil end
            if key==hovered then return end
            clear_hover(false)
            hovered=key
            if target then animate("hover",.15,1,.11) end
            -- Without animation long text cannot scroll, so its tooltip shows the full text.
            local function cut(item)
                return model.animate==false and math.max(item.display and item.display.overflow or 0,
                    item.value and item.value.overflow or 0)>0
            end
            if target and (target.tip or cut(target)) then
                hover_timer=mp.add_timeout(.33,function()
                    hover_timer=nil
                    for _,item in ipairs(ui.hits) do
                        if item.key==hovered then
                            if item.tip or cut(item) then
                                tooltip=make_tip(item)
                                animate("hint",.18,1,.13)
                            end
                            local distance=math.max(item.display and item.display.overflow or 0,item.value and item.value.overflow or 0)
                            if distance>0 and model.animate~=false then
                                animate("scroll",0,distance,math.max(.25,math.min(14,distance/74)),true)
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
        if position and position.hover==false then drag,pressed,slider_drag=nil,nil,nil; watch_dropdown_pointer(false); clear_hover(false); render()
        else pointer("hover") end
    end
    local function scroll(delta)
        if editing then return end
        local popup=layout and layout.dropdown
        if popup then
            local x,y=mp.get_mouse_pos()
            if not inside(popup,x/scale,y/scale) and dropdown.mouse then ui.dismiss_choices(); return end
            if not popup.scroll then return end
            local accumulated=(dropdown.wheel or 0)+delta*3
            local steps=accumulated>=0 and math.floor(accumulated) or math.ceil(accumulated)
            dropdown.wheel=accumulated-steps
            if steps~=0 then scroll_to(dropdown.top+steps,true) end
            return
        end
        if tooltip and tooltip.key==hovered and tooltip.max_scroll>0 then
            tooltip.scroll=math.max(0,math.min(tooltip.max_scroll,tooltip.scroll+delta*72))
            render()
        elseif layout and layout.scroll then
            local mem=ui.memory[ui.page]
            mem.wheel=(mem.wheel or 0)+delta*3
            local steps=mem.wheel>=0 and math.floor(mem.wheel) or math.ceil(mem.wheel)
            mem.wheel=mem.wheel-steps
            if steps~=0 then scroll_to(mem.top+steps) end
        end
    end
    local bindings={
        {"wheel_up",function() scroll(-1) end},
        {"wheel_down",function() scroll(1) end},
        {"mbtn_left",nil,function() pointer("down") end,function() pointer("up") end},
        {"mbtn_left_dbl","ignore"},
    }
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
                        local row=mem and not dropdown and not ui.sidebar and model.rows(ui.page)[mem.focus]
                        if not (row and row.adjust) then return end
                    end
                    activate(delta)
                end
            end
            bind("LEFT",sideways(-1),{complex=true,repeatable=true}); bind("RIGHT",sideways(1),{complex=true,repeatable=true})
            if not model.compact then bind("+",step_focused); bind("=",step_focused) end
            bind("ENTER",function() activate() end)
        end
        if not model.compact or not dimensions() or ui.keyboard then
            keys()
            if not model.compact then
                bind("BS",ui.leave)
                bind("TAB",ui.toggle_sidebar)
            end
        elseif model.compact then
            -- The ask prompt leaves the arrow keys to mpv for seeking until Tab asks for them.
            bind("TAB",function()
                ui.keyboard=true
                mp.remove_key_binding("rich_presence_ask_TAB")
                keys()
                ui.draw()
            end)
        end
        bind("ESC",model.compact and ui.close or ui.escape)
        mp.enable_key_bindings(mouse_section,"allow-hide-cursor")
    end

    stop_edit=function(save)
        local session=editing
        if not session then return end
        editing=nil
        unbind()
        if ui.open then controls(); ui.draw() end
        if save then session.done(session.value) end
    end

    function ui.text(prompt, value, done)
        local mem=ui.memory[ui.page]
        local session={prompt=prompt,value=tostring(value or ""),done=done,id=mem and mem.id}
        editing=session
        clear_hover(true)
        pressed=nil
        tweens={}
        stop_animation()
        motion.shell,motion.page,motion.focus=1,1,1
        unbind()
        if dimensions() and session.id then
            session.cursor=#session.value
            session.selected=true
            local function insert(value)
                value=(value or ""):gsub("[%c]"," ")
                if value=="" then return end
                if session.selected then session.value,session.cursor,session.selected="",0,false end
                if #session.value+#value>8192 then return end
                local i=session.cursor
                session.value=session.value:sub(1,i)..value..session.value:sub(i+1)
                session.cursor=i+#value
                render()
            end
            local function boundary(direction)
                local i=session.cursor
                repeat i=i+direction until i<=0 or i>=#session.value or
                    not session.value:sub(i+1,i+1):match("[\128-\191]")
                return math.max(0,math.min(#session.value,i))
            end
            local function move(i)
                session.cursor,session.selected=i,false
                render()
            end
            local function erase(direction)
                if session.selected then
                    session.value,session.cursor,session.selected="",0,false
                else
                    local edge=boundary(direction)
                    local first,last=math.min(edge,session.cursor),math.max(edge,session.cursor)
                    session.value=session.value:sub(1,first)..session.value:sub(last+1)
                    session.cursor=first
                end
                render()
            end
            bind("any_unicode",function(event)
                if event.event~="up" and event.key_text then insert(event.key_text) end
            end,{complex=true,repeatable=true})
            bind("Ctrl+v",function() insert(mp.get_property("clipboard/text","")) end)
            bind("Shift+Insert",function() insert(mp.get_property("clipboard/text","")) end)
            bind("Ctrl+a",function() session.selected=true; render() end)
            bind("LEFT",function() move(session.selected and 0 or boundary(-1)) end,{repeatable=true})
            bind("RIGHT",function() move(session.selected and #session.value or boundary(1)) end,{repeatable=true})
            bind("HOME",function() move(0) end)
            bind("END",function() move(#session.value) end)
            bind("BS",function() erase(-1) end,{repeatable=true})
            bind("DEL",function() erase(1) end,{repeatable=true})
            bind("ENTER",function() stop_edit(true) end)
            bind("ESC",function() stop_edit(false) end)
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
        tweens={}
        stop_animation()
        -- A toast can cut a fade-out short; the blur goes with the panel.
        if model.backdrop then model.backdrop() end
        hide_images()
        layout=nil
        motion.shell=0
        local ass=assdraw.ass_new()
        local res=math.floor(w*720/h)
        -- Top right, clear of the bottom OSC and the subtitles, and below a top bar if one is shown.
        update_font()
        local margins=mp.get_property_native("user-data/osc/margins",{})
        local right=res-16-res*(margins.r or 0)
        local left=math.max(8,right-460)
        local top=math.max(16,16+720*(margins.t or 0))
        box(ass,left,top,right,top+60,theme.black,.92,12,.34,theme.rim)
        label(ass,left+16,top+18,fit(message,18,right-left-32),18,theme.text,1)
        paint(ass,res,720)
        toast_timer=mp.add_timeout(4,function()
            if not ui.open then remove_overlay() end
            toast_timer=nil
        end)
    end

    ui.measure=measure
    function ui.show(page)
        if ui.open then
            if page then ui.stack={"Menu"}; show_page(page,1)
            -- The menu key closes the panel. The model can hold it, for example to ask about unapplied edits.
            elseif not model.before_close or model.before_close(ui.close)~=false then ui.close() end
            return
        end
        if toast_timer then toast_timer:kill(); toast_timer=nil; remove_overlay() end
        ui.old_term=mp.get_property("term-status-msg","")
        ui.terminal,last_terminal=false,nil
        ui.open=true
        page=page or ui.resume
        ui.page=page or "Menu"
        ui.stack=page and {"Menu"} or {}
        motion.page,motion.focus=1,1
        animate("shell",math.max(.20,motion.shell),1,.18)
        controls()
        update_font()
        mp.observe_property("osd-dimensions","native",ui.draw)
        mp.observe_property("osd-scale-by-window","native",ui.draw)
        mp.observe_property("display-hidpi-scale","native",ui.draw)
        mp.observe_property("user-data/osc/margins","native",ui.draw)
        mp.observe_property("mouse-pos","native",ui.mouse_moved)
        model.refresh()
        refresh_timer=mp.add_periodic_timer(1,model.refresh)
        ui.draw()
    end
    return ui
end
