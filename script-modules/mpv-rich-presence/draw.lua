-- SPDX-License-Identifier: AGPL-3.0-or-later
local assdraw = require("mp.assdraw")
-- Shapes, text and icons for everything the plugin draws over the video.
-- ASS colors are BGR. The video output composites the alpha under the whole sheet.
local default_theme = {black="050403", rail="050403", row="1B1816", hover="40352B", focus="594636",
    text="F7F3EF", muted="C2B8AD", accent="FFD9AF", ink="1B1008", rim="ABA096",
    switch="5F5348", hint="18130F", veil="F7F3EF", line="F7F3EF", ok="8FD87B", warn="5AC4F2", error="707AFF"}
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
-- Real font sizes for the sizes that are used here, while the look of mpv-aura-osd is followed.
local sizes
local function points(size) return sizes and sizes[size] or size end
local bold_scale=1.08
local known,count={},0
local function measure(text,size,bold)
    -- The same words are measured for every picture, so their widths are kept.
    size=points(size)
    local width=known[text]
    if width then return math.ceil(width*size*font_scale*(bold and bold_scale or 1)) end
    width=0
    for ch in text:gmatch(utf8_char) do width=width+advance(ch) end
    if count>2000 then known,count={},0 end
    known[text],count=width,count+1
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
    local scale=points(size)*font_scale*(bold and bold_scale or 1)
    local chars, remaining={}, math.max(0,space-.7*scale)
    for ch in text:gmatch(utf8_char) do
        remaining=remaining-advance(ch)*scale
        if remaining<0 then break end
        chars[#chars+1]=ch
    end
    return escape(table.concat(chars)).."…"
end

local function alpha(opacity)
    return string.format("%02X", math.floor(255*(1-math.max(0,math.min(1,opacity)))+.5))
end
-- A colour like FFFFFF@0.5 shows half as much as it is asked to.
local function shade(color,opacity)
    local at=color:find("@",1,true)
    if not at then return color,opacity end
    return color:sub(1,at-1),opacity*tonumber(color:sub(at+1))
end

local function box(ass, x,y,r,b, color, opacity, radius, rim, rim_color, tags)
    if r<=x or b<=y then return end
    radius=math.min(radius or 8,(r-x)/2,(b-y)/2)
    color,opacity=shade(color,opacity)
    if rim then rim_color,rim=shade(rim_color or default_theme.rim,rim) end
    ass:new_event(); ass:an(7); ass:pos(0,0)
    ass:append("{\\shad0\\bord"..(rim and 1 or 0).."\\1c&H"..color.."&\\1a&H"..alpha(opacity).."&"..
        (rim and "\\3c&H"..rim_color.."&\\3a&H"..alpha(rim).."&" or "")..(tags or "").."}")
    ass:draw_start(); ass:round_rect_cw(x,y,r,b,radius); ass:draw_stop()
end

-- Icons are drawn in panel coordinates, so they look the same with every font. ASS only fills paths,
-- so a line is a thin box with round ends, turned around its middle.
local function stroke(ass, ax,ay,bx,by, color, opacity, half)
    local x,y=(ax+bx)/2,(ay+by)/2
    half=half or .9
    local length=math.sqrt((bx-ax)^2+(by-ay)^2)/2+half
    color,opacity=shade(color,opacity)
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
-- Outline icons for sections, tiles and buttons, drawn on a 14 px square.
local function ring(ass,cx,cy,size,color,opacity) box(ass,cx-size,cy-size,cx+size,cy+size,color,0,size,opacity,color) end
local function dot(ass,x,y,r,b,color,opacity) box(ass,x,y,r,b,color,opacity,1) end
local glyphs={}
function glyphs.search(ass,x,y,c,o) ring(ass,x-1.5,y-1.5,4.6,c,o); stroke(ass,x+2.2,y+2.2,x+5.6,y+5.6,c,o) end
function glyphs.share(ass,x,y,c,o) badge(ass,x,y,2.2,c,o); ring(ass,x,y,6.2,c,o) end
function glyphs.track(ass,x,y,c,o) stroke(ass,x-5.4,y+.4,x-1.8,y+4,c,o); stroke(ass,x-1.8,y+4,x+5.8,y-4.6,c,o) end
function glyphs.music(ass,x,y,c,o) for i,h in ipairs({5,11,7,12}) do dot(ass,x-9+i*3.6,y-h/2,x-7+i*3.6,y+h/2,c,o) end end
function glyphs.clock(ass,x,y,c,o) ring(ass,x,y,6.2,c,o); stroke(ass,x,y-3,x,y,c,o); stroke(ass,x,y,x+2.4,y+1.4,c,o) end
function glyphs.hide(ass,x,y,c,o) ring(ass,x,y,6.2,c,o); stroke(ass,x-4,y+4,x+4,y-4,c,o) end
function glyphs.window(ass,x,y,c,o) box(ass,x-6.6,y-5.2,x+6.6,y+5.2,c,0,2.5,o,c); dot(ass,x-6.2,y-4.6,x+6.2,y-2.4,c,o) end
function glyphs.list(ass,x,y,c,o) for i=-1,1 do dot(ass,x-6.4,y+i*4.4-1,x-4.4,y+i*4.4+1,c,o); dot(ass,x-2.6,y+i*4.4-.8,x+6.6,y+i*4.4+.8,c,o) end end
function glyphs.look(ass,x,y,c,o) ring(ass,x,y,6.2,c,o); badge(ass,x-2.3,y-1.6,1.4,c,o); badge(ass,x+2.3,y-1.6,1.4,c,o); badge(ass,x,y+2.5,1.4,c,o) end
function glyphs.shield(ass,x,y,c,o) box(ass,x-5.4,y-6.2,x+5.4,y+6.2,c,0,4.4,o,c); stroke(ass,x-2.4,y+.2,x-.6,y+2,c,o); stroke(ass,x-.6,y+2,x+2.6,y-2,c,o) end
function glyphs.data(ass,x,y,c,o) for i=-1,1 do box(ass,x-6,y+i*4.4-1.6,x+6,y+i*4.4+1.6,c,0,1.6,o,c) end end
function glyphs.update(ass,x,y,c,o) stroke(ass,x,y-6,x,y+2.4,c,o); stroke(ass,x-3.6,y-1.2,x,y+2.4,c,o); stroke(ass,x+3.6,y-1.2,x,y+2.4,c,o); stroke(ass,x-5.6,y+6,x+5.6,y+6,c,o) end
function glyphs.pulse(ass,x,y,c,o) stroke(ass,x-6.4,y,x-3,y,c,o); stroke(ass,x-3,y,x-.8,y-5,c,o); stroke(ass,x-.8,y-5,x+1.6,y+4.6,c,o); stroke(ass,x+1.6,y+4.6,x+3.4,y,c,o); stroke(ass,x+3.4,y,x+6.4,y,c,o) end
function glyphs.person(ass,x,y,c,o) ring(ass,x,y-2.8,2.9,c,o); box(ass,x-5.6,y+2,x+5.6,y+6.4,c,0,2.2,o,c) end
function glyphs.sliders(ass,x,y,c,o) stroke(ass,x-6,y-3,x+6,y-3,c,o); stroke(ass,x-6,y+3,x+6,y+3,c,o); badge(ass,x+2.4,y-3,2.4,c,o); badge(ass,x-2.4,y+3,2.4,c,o) end
function glyphs.edit(ass,x,y,c,o) stroke(ass,x-4.6,y+4.6,x+3.4,y-3.4,c,o); stroke(ass,x+1,y-5.6,x+5.6,y-1,c,o); stroke(ass,x-6,y+6,x-4.8,y+2.4,c,o); stroke(ass,x-6,y+6,x-2.4,y+4.8,c,o) end
function glyphs.grab(ass,x,y,c,o) for i=-1,1 do badge(ass,x-2.4,y+i*4.2,1.2,c,o); badge(ass,x+2.4,y+i*4.2,1.2,c,o) end end
function glyphs.ask(ass,x,y,c,o) ring(ass,x,y,6.2,c,o); stroke(ass,x-1.8,y-2,x,y-3.2,c,o); stroke(ass,x,y-3.2,x+1.6,y-1.6,c,o); stroke(ass,x+1.6,y-1.6,x,y+.6,c,o); badge(ass,x,y+3,.9,c,o) end
function glyphs.heart(ass,x,y,c,o) badge(ass,x-2.4,y-1.6,3,c,o); badge(ass,x+2.4,y-1.6,3,c,o); stroke(ass,x-4.2,y+.4,x,y+4.8,c,o); stroke(ass,x+4.2,y+.4,x,y+4.8,c,o); badge(ass,x,y+1,2.6,c,o) end
function glyphs.back(ass,x,y,c,o) stroke(ass,x+1.6,y-3.8,x-2.2,y,c,o); stroke(ass,x-2.2,y,x+1.6,y+3.8,c,o) end
function glyphs.close(ass,x,y,c,o) stroke(ass,x-3.4,y-3.4,x+3.4,y+3.4,c,o); stroke(ass,x+3.4,y-3.4,x-3.4,y+3.4,c,o) end
glyphs.right=function(ass,x,y,c,o) stroke(ass,x-1.7,y-3.6,x+1.9,y,c,o); stroke(ass,x+1.9,y,x-1.7,y+3.6,c,o) end
glyphs.down=function(ass,x,y,c,o) stroke(ass,x-3.6,y-1.7,x,y+1.9,c,o); stroke(ass,x,y+1.9,x+3.6,y-1.7,c,o) end
glyphs.up=function(ass,x,y,c,o) stroke(ass,x-3.6,y+1.7,x,y-1.9,c,o); stroke(ass,x,y-1.9,x+3.6,y+1.7,c,o) end
-- The arrows of mpv-aura-osd are larger and thinner.
local function thin(ax,ay,bx,by,cx,cy)
    return function(ass,x,y,c,o) stroke(ass,x+ax,y+ay,x+bx,y+by,c,o,.62); stroke(ass,x+bx,y+by,x+cx,y+cy,c,o,.62) end
end
glyphs.thin={right=thin(-2.5,-4.9,2.4,0,-2.5,4.9),down=thin(-4.9,-2.5,0,2.4,4.9,-2.5),up=thin(-4.9,2.5,0,-2.4,4.9,2.5),left=thin(2.5,-4.9,-2.4,0,2.5,4.9)}
glyphs.external=function(ass,x,y,c,o) stroke(ass,x-3,y+3,x+3,y-3,c,o); stroke(ass,x-1.2,y-3,x+3,y-3,c,o); stroke(ass,x+3,y-3,x+3,y+1.2,c,o) end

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
local chosen
-- How large a font is drawn, how wide it is next to the table above, and how much of a line is above the baseline.
-- Aura Inter fills its whole line, so at the same size it would be a third larger than the others.
local shapes={["Aura Inter"]={.76,1.12,.864}}
local draw_size,above=1,nil
local real_sizes -- those of the look that is followed
local exact_size -- while sizes are those of the font, nothing is made to match another one
-- Wanted is a font to use instead of the user's own.
function update_font(wanted,look)
    -- Asked once: an answer during playback takes as long as a video frame.
    if chosen==nil then
        chosen=mp.get_property("options/osd-font","")
        mp.observe_property("options/osd-font","string",function(_,value) chosen=value or "" end)
    end
    local name=wanted or chosen
    name=type(name)=="string" and name:gsub("[{}\\]","") or ""
    if not name:match("%S") or name=="sans-serif" then
        name=package.config:sub(1,1)=="\\" and "Segoe UI" or "sans-serif"
    end
    font=name
    local shape=shapes[name]
    font_scale=shape and shape[2] or name=="Segoe UI" and 1 or 1.25
    draw_size,above=shape and shape[1] or 1,shape and shape[3]
    sizes=look and {[20]=look.title,[18]=look.title,[15]=look.text,[14]=(look.text+look.small)/2,[13]=look.small,[12]=look.note,[11]=look.note-1}
    exact_size,real_sizes=sizes~=nil,look
    if sizes then font_scale,draw_size,above=font_scale/draw_size,1,nil end
end
local function label(ass, x,y, text, size, color, opacity, align, bold, clip)
    size=points(size)
    color,opacity=shade(color,opacity)
    text=text:gsub("→"," "..text_arrow(size).." ")
    if above then
        -- On the same baseline as Segoe UI, whatever part of the line is held in place.
        local row=math.floor(((align or 7)-1)/3)    -- 0 is the bottom, 2 the top
        local held=row==2 and 0 or row==1 and .5 or 1
        y=y+((.811-held)-(above-held)*draw_size)*size
        size=size*draw_size
    end
    ass:new_event(); ass:an(align or 7); ass:pos(x,y)
    ass:append("{\\fn"..font.."\\fs"..size.."\\b"..(bold and 1 or 0).."\\bord0\\shad0\\q2\\1c&H"..color..
        "&\\alpha&H"..alpha(opacity).."&"..(clip or "").."}"..text)
end

-- Asks mpv how wide a text is, without waiting for the answer. The guess is how wide it should be about.
-- The answer is about 8 pixels too wide and rounded, so small text is asked for as large as the window has room for.
local function extent(text,size,guess,ready)
    if not mp.command_native_async or guess<=0 then return end
    size=points(size)
    local larger=math.max(1,math.min(8,900/guess))
    mp.command_native_async({name="osd-overlay",id=63,format="ass-events",res_x=0,res_y=720,z=0,hidden=true,compute_bounds=true,
        data="{\\an7\\pos(0,0)\\q2\\bord0\\shad0\\fn"..font.."\\fs"..size*draw_size*larger.."}"..text},function(ok,bounds)
        local wide=ok and type(bounds)=="table" and bounds.x1 and (bounds.x1-bounds.x0-8)/larger
        -- What does not fit in a narrow window is left out of the answer.
        ready(wide and wide>guess*.7 and wide<guess*1.4 and wide or nil)
    end)
end
-- Text in other fonts is measured a little too wide, so that it never runs out of its column. A text box needs the
-- real width, so mpv is asked once for each font, without waiting for the answer. Returns what to multiply with.
local asked={}
local function exact(ready)
    local name,scale=font..draw_size,font_scale
    if type(asked[name])=="number" then return asked[name]/scale end
    if not asked[name] then
        asked[name]=true
        local sample="the quick brown fox jumps over the lazy dog THE QUICK BROWN FOX 0123456789"
        local width=0
        for ch in sample:gmatch(utf8_char) do width=width+advance(ch)*18.5 end
        extent(sample,18.5,width*scale,function(wide)
            local real=wide and wide/width
            -- Without a window there is no answer. It is asked again the next time.
            asked[name]=real and real>.5 and real<2 and real or nil
            if asked[name] and ready then ready() end
        end)
    end
    return 1
end
-- The line where text is typed, after the given start of the text. Only the line itself is visible.
local function caret(ass,x,mid,width,height,text,size,color,opacity,clip)
    size=points(size)
    color,opacity=shade(color,opacity)
    if above then size=size*draw_size end
    ass:new_event(); ass:an(7); ass:pos(x,mid-height/2)
    local w,h=math.floor(width*8+.5),math.floor(height*8+.5)
    ass:append("{\\fn"..font.."\\fs"..size.."\\b0\\bord0\\shad0\\q2\\1c&H"..color.."&"..(clip or "").."}"..text..
        "{\\alpha&H"..alpha(opacity).."&\\p4}"..string.format("m 0 4 b 0 -1 %d -1 %d 4 l %d %d b %d %d 0 %d 0 %d",w,w,w,h-4,w,h+1,h+1,h-4).."{\\p0}")
end

-- Discord's dark activity card, in ASS colours (BBGGRR).
local discord={card="282423",image="47413F",text="F5F3F2",muted="C1BAB5",button="58504E",bar="FFFFFF"}
-- Music cards on Discord give the album art more room than video cards.
-- The drawn Discord card. K is its size, 1 is that of Discord.
local function card_size(card,k)
    k=k or 1
    if card.header=="Listening" then return 344*k,math.floor(112*k) end
    return 304*k,math.floor(84*k)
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

local function card_text_height(card,k)
    return (#card_lines(card)*19+((card.start or card["end"]) and 24 or 0))*(k or 1)
end

local function card_height(card,k)
    k=k or 1
    local _,art=card_size(card,k)
    return 54*k+math.max(art,card_text_height(card,k))+#(card.buttons or {})*38*k
end

local function paint_card(ass,place,opacity)
    local card,x,y,w,k=place.card,place.x,place.y,place.w,place.k or 1
    local card_image=place.art
    local round,edge,small,line=12*k,14*k,11*k,19*k
    box(ass,x+1,y+4,x+w+1,y+place.h+5,"000000",.35*opacity,round)
    box(ass,x,y,x+w,y+place.h,discord.card,.98*opacity,round)
    label(ass,x+edge,y+round,escape(card.header),round,discord.muted,opacity,nil,true)
    local image_x,image_y=place.image_x,place.image_y
    if not place.large_loaded then box(ass,image_x,image_y,image_x+card_image,image_y+card_image,discord.image,opacity,8*k) end
    if card.small_image then
        -- The badge sits on a ring cut into the artwork corner, as on Discord.
        box(ass,place.badge_x-3*k,place.badge_y-3*k,place.badge_x+place.badge+3*k,place.badge_y+place.badge+3*k,discord.card,opacity,(place.badge+6*k)/2)
        if not place.small_loaded then
            box(ass,place.badge_x,place.badge_y,place.badge_x+place.badge,place.badge_y+place.badge,discord.image,opacity,place.badge/2)
        end
    end
    local text_x=image_x+card_image+round
    local space=x+w-edge-text_x
    local line_y=image_y
    for _,one in ipairs(card_lines(card)) do
        label(ass,text_x,line_y,fit(one[1],one[2]*k,space,one[4]),one[2]*k,one[3],opacity,nil,one[4])
        line_y=line_y+line
    end
    local now=os.time()*1000
    if card.start and card["end"] and card["end"]>card.start then
        local done=math.max(0,math.min(1,(now-card.start)/(card["end"]-card.start)))
        local bar_y=line_y+round
        label(ass,text_x,bar_y-6*k,clock(now-card.start),small,discord.muted,opacity,7)
        label(ass,x+w-edge,bar_y-6*k,clock(card["end"]-card.start),small,discord.muted,opacity,9)
        local bar_left,bar_right=text_x+40*k,x+w-54*k
        box(ass,bar_left,bar_y,bar_right,bar_y+4*k,discord.button,opacity,2*k)
        box(ass,bar_left,bar_y,bar_left+math.max(4*k,(bar_right-bar_left)*done),bar_y+4*k,discord.bar,opacity,2*k)
    elseif card.start then
        label(ass,text_x,line_y+2*k,clock(now-card.start).." elapsed",13*k,discord.muted,opacity)
    elseif card["end"] then
        label(ass,text_x,line_y+2*k,clock(card["end"]-now).." left",13*k,discord.muted,opacity)
    end
    local button_y=y+40*k+math.max(card_image,card_text_height(card,k))+edge
    for _,button in ipairs(card.buttons or {}) do
        box(ass,x+edge,button_y,x+w-edge,button_y+32*k,discord.button,opacity,6*k)
        label(ass,x+w/2,button_y+16*k,fit(button.label,14*k,w-40*k,true),14*k,discord.text,opacity,5,true)
        button_y=button_y+38*k
    end
end


-- The card looks like Discord, whatever the rest looks like.
local function draw_card(ass,place,opacity)
    local look=sizes and real_sizes
    if look then update_font(font) end
    paint_card(ass,place,opacity)
    if look then update_font(font,look) end
end

-- Text sits by its small letters, which are a little below the middle of the line. With real font sizes it is the
-- middle of the line, as in mpv-aura-osd.
local function middle(y,size) return exact_size and y-.5*points(size) or y-.61*size end

-- A line inside the edge, as thick as given.
local function line(ass,x,y,r,b,color,opacity,radius,thick,tags)
    local t=thick/2
    if r-x<=thick or b-y<=thick then return end
    color,opacity=shade(color,opacity)
    ass:new_event(); ass:an(7); ass:pos(0,0)
    ass:append(string.format("{\\shad0\\bord%.2f\\1a&HFF&\\3c&H%s&\\3a&H%s&%s}",t,color,alpha(opacity),tags or ""))
    ass:draw_start(); ass:round_rect_cw(x+t,y+t,r-t,b-t,math.max(0,math.min(radius,(r-x)/2,(b-y)/2)-t)); ass:draw_stop()
end

-- The same as a shape with a hole. libass takes away a part of a border that lies on its own shape.
-- Each part of a panel has the same outlines, so they are made once.
local function outlines(x,y,r,b,radius)
    local body,ring=assdraw.ass_new(),assdraw.ass_new()
    for _,ass in ipairs({body,ring}) do ass:draw_start(); ass:round_rect_cw(x,y,r,b,radius) end
    ring:round_rect_ccw(x+1,y+1,r-1,b-1,math.max(0,radius-1))
    body:draw_stop(); ring:draw_stop()
    return body.text,ring.text
end
local function fill(ass,shape,color,opacity,tags)
    ass:new_event(); ass:an(7); ass:pos(0,0)
    ass:append(string.format("{\\shad0\\bord0\\1c&H%s&\\1a&H%s&%s}",color,alpha(opacity),tags))
    ass:append(shape)
end

-- A panel in the glass of mpv-aura-osd: its tint, the line along its edge, and a flat layer that keeps text calm,
-- all in one. Live is for when the shader blurs behind it. Without that, the tint is denser and the shadow is drawn
-- too. Cover is how much of what is below may not be seen.
local function glass(ass,x,y,r,b,radius,g,opacity,flat,live,cover)
    if opacity<=.002 or r-x<1 or b-y<1 then return end
    radius=math.max(0,math.min(radius,(r-x)/2,(b-y)/2))
    -- On the way to clear glass the shadow of the shader turns into this one.
    local drop=live and not cover and g.drop or g.shadow
    if drop>0 then
        box(ass,x-1,y+3,r+1,b+5,"000000",.3*drop*opacity,radius+1,nil,nil,"\\blur7")
    end
    if not live or cover then
        box(ass,x,y,r,b,g.flat,math.max(cover or 0,g.dense)*opacity,radius)
        line(ass,x,y,r,b,"FFFFFF",(g.rim_top+g.rim_bottom)/2*opacity,radius,1)
        return
    end
    local function mix(from,to,part)
        local parts={}
        for i=1,3 do parts[i]=from[i]+(to[i]-from[i])*part end
        return parts
    end
    local function hex(c) return string.format("%02X%02X%02X",math.floor(c[1]+.5),math.floor(c[2]+.5),math.floor(c[3]+.5)) end
    -- ASS has no gradients, so each part of the height gets its own colour. The space in the clip marks those edges,
    -- which have to meet.
    local steps=math.max(2,math.min(12,math.floor((b-y)/14)))
    local rim=mix(g.flat_parts,{255,255,255},1-flat)
    local from=math.floor(y)-2
    local inside,edge=outlines(x,y,r,b,radius)
    for i=1,steps do
        local part=(i-.5)/steps
        local to=i==steps and math.ceil(b)+2 or math.floor(y+(b-y)*i/steps+.5)
        local clip=string.format("\\clip( %d,%d,%d,%d)",math.floor(x)-2,from,math.ceil(r)+2,to)
        local body=g.body_top+(g.body_bottom-g.body_top)*part
        local whole=1-(1-body)*(1-flat)
        local tint=mix(g.top_parts,g.bottom_parts,part)
        if whole>0 then tint=mix(tint,g.flat_parts,flat/whole) end
        fill(ass,inside,hex(tint),whole*opacity,clip)
        fill(ass,edge,hex(rim),(g.rim_top+(g.rim_bottom-g.rim_top)*part)*opacity,clip)
        from=to
    end
end

return {theme=default_theme,char=utf8_char,escape=escape,advance=advance,measure=measure,display=display,fit=fit,
    alpha=alpha,box=box,stroke=stroke,badge=badge,icons=icons,glyphs=glyphs,label=label,caret=caret,exact=exact,extent=extent,middle=middle,
    update_font=function(wanted,look) update_font(wanted,look) end,points=points,line=line,glass=glass,font_scale=function() return font_scale end,bold_scale=bold_scale,
    card_size=card_size,card_lines=card_lines,card_height=card_height,draw_card=draw_card}
