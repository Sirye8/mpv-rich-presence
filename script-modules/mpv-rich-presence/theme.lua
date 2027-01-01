-- SPDX-License-Identifier: AGPL-3.0-or-later
-- The colours of the panel and the prompts: the saved theme, and where the accent comes from.
local M={}
M.list={
    frosted={background="0C0D13",accent="9CCBFF",opacity=68,blur=true,strength=24,method="frosted"},
    light={background="F4F5F8",accent="2B62C9",opacity=80,blur=true,strength=24,method="frosted"},
    glass={background="030405",accent="AFD9FF",opacity=87,blur=true,strength=6},
    midnight={background="0B1323",accent="A7D0FF",opacity=82,blur=true,strength=8},
    graphite={background="101113",accent="C9DEDA",opacity=100,blur=false,strength=6},
    contrast={background="000000",accent="FFE14D",opacity=100,blur=false,strength=6,contrast=true},
}
M.names={frosted="Frosted glass",light="Light glass",glass="Dark glass",midnight="Midnight",graphite="Graphite",contrast="High contrast",custom="Custom"}

local function parts(rgb) return tonumber(rgb:sub(1,2),16),tonumber(rgb:sub(3,4),16),tonumber(rgb:sub(5,6),16) end
local function join(r,g,b) return string.format("%02X%02X%02X",math.floor(r+.5),math.floor(g+.5),math.floor(b+.5)) end
local function bgr(rgb) return rgb:sub(5,6)..rgb:sub(3,4)..rgb:sub(1,2) end
local function mix(first,second,fraction)
    local r,g,b=parts(first)
    local x,y,z=parts(second)
    return join(r+(x-r)*fraction,g+(y-g)*fraction,b+(z-b)*fraction)
end
local function light(rgb)
    local r,g,b=parts(rgb)
    return .2126*r+.7152*g+.0722*b>145
end
local function contrast(first,second)
    local function shine(rgb)
        local sum=0
        for i,weight in ipairs({.2126,.7152,.0722}) do
            local c=select(i,parts(rgb))/255
            sum=sum+weight*(c<=.04045 and c/12.92 or ((c+.055)/1.055)^2.4)
        end
        return sum
    end
    local a,b=shine(first),shine(second)
    return (math.max(a,b)+.05)/(math.min(a,b)+.05)
end
M.contrast=contrast
-- The same hue, lighter on a dark panel or darker on a light one, until it can be read there.
local function readable(rgb,background,least)
    local r,g,b=parts(rgb)
    r,g,b=r/255,g/255,b/255
    local high,low=math.max(r,g,b),math.min(r,g,b)
    local level,range=(high+low)/2,high-low
    local rich=range==0 and 0 or range/(1-math.abs(2*level-1))
    local turn=range==0 and 0 or high==r and ((g-b)/range)%6 or high==g and (b-r)/range+2 or (r-g)/range+4
    local step=light(background) and -.02 or .02
    local color=rgb
    while contrast(color,background)<least and (step>0 and level<1 or step<0 and level>0) do
        level=math.max(0,math.min(1,level+step))
        local c=(1-math.abs(2*level-1))*rich
        local x,m=c*(1-math.abs(turn%2-1)),level-c/2
        local six={{c,x,0},{x,c,0},{0,c,x},{0,x,c},{x,0,c},{c,0,x}}
        local one=six[math.floor(turn)%6+1]
        color=join((one[1]+m)*255,(one[2]+m)*255,(one[3]+m)*255)
    end
    return color
end
M.readable=readable

-- Where the accent comes from. The cover is for panels nobody has restyled; a theme saved before keeps its own.
function M.source(saved,look) return look.accent or (next(saved or {}) and "theme" or "cover") end

-- The colours and the glass of mpv-aura-osd, as they are. A colour can carry how much of it shows after an @.
function M.twin(look)
    local c,a,g,s=look.colors,look.alphas,look.glass,look.sizes
    g.scale=look.scale
    local function ink(share) return bgr(c.ink).."@"..share end
    local flat=mix(c.top,c.bottom,.5)
    -- The fills of this panel are made for white at a tenth under the pointer.
    local veil=bgr(c.wash).."@"..a.hover/.1
    -- Colours as three numbers, blue first as in ASS.
    local function parts(color)
        color=bgr(color)
        return {tonumber(color:sub(1,2),16),tonumber(color:sub(3,4),16),tonumber(color:sub(5,6),16)}
    end
    return {twin=true,black=bgr(flat),rail=bgr(flat),hint=bgr(g.mode=="solid" and c.solid or flat),
        text=bgr(c.ink),muted=ink(a.dim),faint=ink(a.faint),icon=ink(.85),value=ink(a.faint),act=bgr(c.ink),
        veil=veil,switch=bgr(c.wash).."@"..a.track,track=bgr(c.wash).."@"..(a.track+.06),line=bgr(c.wash),
        row=veil,hover=veil,focus=veil,rim="FFFFFF",knob="FFFFFF",
        accent=bgr(c.accent),card=bgr(c.accent),ink=bgr(c.on_accent),ok=bgr(c.good),warn=bgr(c.warn),error=bgr(c.bad),
        wash=0,opacity=1,blur=g.mode=="live",strength=g,method="aura",pointer=look.pointer,alphas=a,sizes=s,scale=look.scale,
        glass={mode=g.mode,top_parts=parts(c.top),bottom_parts=parts(c.bottom),flat_parts=parts(flat),flat=bgr(flat),solid=bgr(c.solid),body_top=g.body_top,body_bottom=g.body_bottom,
            rim_top=g.rim_top,rim_bottom=g.rim_bottom,shadow=g.shadow,menu=a.menu}}
end
M.mix,M.bgr=mix,bgr

return function(options)
    local T={list=M.list,names=M.names,source=M.source,contrast=contrast,readable=readable}

    -- The saved theme with everything it leaves out filled in.
    function T.settings(saved)
        saved=saved or {}
        -- Frosted glass is for panels nobody has restyled. A look saved before it existed keeps its base.
        local preset=M.list[saved.preset] and saved.preset or next(saved) and "glass" or "frosted"
        local config={}
        for key,value in pairs(M.list[preset]) do config[key]=value end
        if options.panel_blur==false and not saved.preset then config.blur=false end
        for key,value in pairs(saved) do config[key]=value end
        config.preset=saved.preset or preset
        return config
    end

    -- Following Windows swaps light and dark. The glass itself stays as it was chosen.
    local function follow(config,look,around)
        local wanted=(around.system or {}).light
        if look.scheme~="windows" or wanted==nil or config.contrast or light(config.background)==wanted then return config end
        local other={}
        for key,value in pairs(M.list[wanted and "light" or "frosted"]) do other[key]=value end
        other.blur,other.strength,other.method=config.blur,config.strength,config.method
        other.preset=wanted and "light" or "frosted"
        return other
    end

    -- A new colour fades in instead of jumping. The first one can fade from another.
    local function fader()
        local shown,from,goal,began,timer
        return function(color,start)
            if not goal and start then shown,goal=start,start end
            if not color or not goal or options.menu_animations==false then shown,goal,began=color,color,nil
            elseif color~=goal then
                from,goal,began=shown,color,mp.get_time()
                if not timer then
                    timer=mp.add_periodic_timer(1/(options.pace and options.pace.rate() or 30),function()
                        local done=not began
                        if done then timer:kill(); timer=nil end
                        -- On the way only the colors change, so nothing is laid out again.
                        local again=not done and options.repaint or options.redraw
                        if again then again() end
                    end)
                end
            end
            if began then
                local part=(mp.get_time()-began)/.35
                if part>=1 then shown,began=goal,nil else shown=mix(from,goal,part*part*(3-2*part)) end
            end
            return shown
        end
    end
    local eased,background_fade,accent_fade=fader(),fader(),fader()

    -- The look of mpv-aura-osd in the place of the saved theme.
    local seen={}
    local function linked(look,who)
        local given=options.link and options.link.look(look)
        if not given then return end
        local start=seen[who] or {}
        -- Its glass holds down a bright video, which the one here does less. So a low opacity is raised to where text
        -- stays readable, but a lower one still gives a clearer panel.
        local opacity=given.blur and given.opacity<68 and 58+given.opacity*10/68 or given.opacity
        return {preset="aura",method="frosted",blur=given.blur,strength=given.strength,opacity=opacity,
            background=background_fade(given.background,start[1]),accent=accent_fade(given.accent,start[2])},given
    end

    -- The panel and the prompts can have different data for a moment, so each keeps its own copy.
    local made={}
    function T.colors(saved,look,around,who)
        look,around=look or {},around or {}
        who=who or "panel"
        local twin=options.link and options.link.look(look)
        if twin and twin.whole then
            if made[who] and made[who].key==twin then return made[who].colors end
            local colors=M.twin(twin.whole)
            colors.font=twin.font
            made[who]={key=twin,colors=colors}
            return colors
        end
        local config,given=linked(look,who)
        config=config or follow(T.settings(saved),look,around)
        local bright=light(config.background)
        if given and type(given.dark)=="boolean" then bright=not given.dark end
        if config.method=="frosted" and (config.preset=="frosted" or config.preset=="light" or given)
            and not (config.blur and (not options.blur_works or options.blur_works())) then
            config.opacity=math.max(config.opacity,bright and 94 or 88)
        end
        local source=(given or config.contrast) and "theme" or M.source(saved,look)
        local cover=(source=="cover" or source=="card") and options.cover_colour and eased(options.cover_colour(around.cover)) or nil
        local background,accent=config.background,config.accent
        if source=="cover" and cover then
            accent=readable(cover,background,bright and 4.8 or 7.5)
            background=mix(background,cover,.10)
        elseif source=="windows" and (around.system or {}).accent then accent=readable(around.system.accent,background,bright and 4.8 or 7.5)
        elseif source=="custom" and look.accent_color then accent=readable(look.accent_color:upper(),background,3) end
        local card=cover and readable(cover,background,bright and 4.8 or 7.5) or accent
        local key=table.concat({background,accent,card,config.opacity,tostring(config.blur),config.strength,config.method or "classic",tostring(config.contrast),
            given and table.concat({given.ink,given.shadow,given.radius or "",given.font or "",tostring(bright)},":") or ""},":")
        if not given then
            seen[who]={background,accent}
            background_fade(nil); accent_fade(nil)
        end
        local old=made[who]
        if old and old.key==key then return old.colors end
        local function tint(second,fraction) return bgr(mix(background,second,fraction)) end
        local text=bright and "090D10" or "EFF3F7"
        local colors={black=bgr(background),rail=bgr(background),row=tint("FFFFFF",bright and .6 or .08),
            focus=tint(accent,.31),hover=tint(accent,.18),
            text=bgr(text),muted=bright and bgr("4A4F59") or "C2B8AD",
            accent=bgr(accent),ink=light(accent) and "1B1008" or "F7F3EF",rim=tint(text,.68),
            switch=tint(accent,.42),hint=bright and tint("FFFFFF",.55) or tint("202835",.65),
            card=bgr(card),wash=cover and .13 or 0,
            opacity=config.opacity/100,blur=config.blur,strength=config.strength,
            method=bright and config.method=="frosted" and "frosted-light" or config.method}
        -- The usual green, yellow and red are too pale on a light panel.
        if bright then
            colors.knob="FFFFFF"
            colors.ok,colors.warn,colors.error=bgr("1B7F3B"),bgr("8A5A00"),bgr("C02B3C")
        end
        if config.contrast then
            -- Pure white text, light secondary text and a strong focus fill for low vision.
            colors.contrast=true
            colors.text,colors.muted,colors.rim="FFFFFF","EBEBEB","FFFFFF"
            colors.row,colors.hover,colors.focus=bgr("1C1C1C"),tint(accent,.30),tint(accent,.48)
            colors.ink="000000"
        end
        if given then
            colors.ink=bgr(given.ink)
            colors.shadow,colors.radius,colors.font=given.shadow,given.radius,given.font
        end
        made[who]={key=key,colors=colors}
        return colors
    end
    return T
end
