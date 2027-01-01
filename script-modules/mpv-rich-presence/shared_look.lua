-- SPDX-License-Identifier: AGPL-3.0-or-later
-- The look options of mpv-aura-osd, shown on Panel look while the panel follows it. They are saved there, so either
-- place can change them.
local themes={{"system","Like the system"},{"dark","Dark"},{"light","Light"},{"contrast","High contrast"},{"black","Black"},
    {"nord","Nord"},{"catppuccin","Catppuccin"},{"latte","Catppuccin Latte"},{"dracula","Dracula"},{"rosepine","Rosé Pine"},
    {"dawn","Rosé Pine Dawn"},{"gruvbox","Gruvbox"},{"tokyonight","Tokyo Night"},{"everforest","Everforest"},
    {"solarized","Solarized"},{"paper","Paper"},{"custom","Your own"}}
-- These take any accent. The others come with one that goes with them.
local plain={system=true,dark=true,light=true,custom=true}
local accents={{"theme","Of the theme"},{"picture","Of the cover or film"},{"system","Of Windows"},{"violet","Violet"},{"blue","Blue"},
    {"teal","Teal"},{"green","Green"},{"amber","Amber"},{"orange","Orange"},{"red","Red"},{"pink","Pink"},{"graphite","Graphite"},
    {"custom","Own color"}}

-- Page has the functions that add rows, and text and notice for what is typed.
return function(page,link,look,windows)
    local now=look.whole.options
    local function set(key,value) if now[key]~=value then link.set(key,value) end end
    local function pick(label,key,list,change)
        local current,names,values=now[key],{},{}
        if current==nil then return end
        for _,entry in ipairs(list) do values[#values+1]=entry[1]; names[entry[1]]=entry[2] end
        page.choice(label,values,names[current] and current or "custom",change or function(value) set(key,value) end,nil,names)
    end
    local function color(label,key)
        local value=type(now[key])=="string" and now[key]:match("^#?(%x%x%x%x%x%x)$") or look.accent
        page.row(label.."   #"..value:upper(),function()
            page.text(label.." (hex RGB)","#"..value:upper(),function(text)
                local hex=text:match("^%s*#?(%x%x%x%x%x%x)%s*$")
                if not hex then return page.notice("Enter six hex digits, for example #8F7BFF.") end
                set(key,hex:lower())
            end)
        end)
    end
    local function slide(label,key,low,high,step)
        local value=tonumber(now[key])
        if not value then return end
        local function put(wanted)
            wanted=math.floor(wanted/step+.5)*step
            set(key,tonumber(string.format("%.2f",math.max(low,math.min(high,wanted)))))
        end
        local function percent(number) return math.floor(number*100+.5).."%" end
        local item=page.row(label.."   "..percent(value),function()
            page.text(label.." (percent, "..math.floor(low*100+.5).." to "..math.floor(high*100+.5)..")",tostring(math.floor(value*100+.5)),function(text)
                local number=tonumber((text:gsub("%%","")))
                if not number or number<low*100-.01 or number>high*100+.01 then
                    return page.notice("Enter a number from "..math.floor(low*100+.5).." to "..math.floor(high*100+.5)..".")
                end
                put(number/100)
            end)
        end,function(steps) put(value+steps*step) end)
        item.slider={value=value,min=low,max=high,step=step,set=put,text=percent(value)}
    end

    local M={}
    function M.looks()
        pick("Theme","theme",themes,function(theme)
            if not plain[theme] then set("accent","theme") elseif now.accent=="theme" then set("accent","violet") end
            set("theme",theme)
        end)
        if now.theme=="custom" then
            color("Ground color","theme_ground")
            color("Text color","theme_ink")
        end
        local list={}
        for _,entry in ipairs(accents) do if entry[1]~="system" or windows or now.accent=="system" then list[#list+1]=entry end end
        pick("Accent","accent",list,function(value) set("accent",value=="custom" and look.accent:lower() or value) end)
        if type(now.accent)=="string" and now.accent:match("^#?%x%x%x%x%x%x$") then color("Accent color","accent") end
        pick("Glass","glass",{{"live","Blurred"},{"tinted","Clear"},{"solid","Solid"}})
        if now.glass~="solid" then slide("Tint","glass_strength",.1,.95,.05) end
        if now.glass=="live" then
            slide("Blur","glass_blur",.1,2.5,.1)
            slide("Colors behind it","glass_color",0,2,.1)
            slide("Bent edges","glass_bend",0,1,.05)
            slide("Color fringe","glass_fringe",0,1,.05)
        end
        slide("Highlight","glass_highlight",0,3,.1)
        slide("Shadow","shadow",0,1.5,.1)
        slide("Roundness","roundness",0,1,.05)
        slide("Size in a window","scale",.7,2,.05)
        slide("Size in fullscreen","scale_fullscreen",.7,2.5,.05)
        if type(now.font)=="string" then
            page.row("Font   "..now.font,function()
                page.text("Font",now.font,function(text)
                    text=text:gsub("[%c{}\\]",""):match("^%s*(.-)%s*$")
                    if #text>100 then return page.notice("Enter the name of a font.") end
                    set("font",text~="" and text or "Aura Inter")
                end)
            end)
        end
    end
    function M.motion()
        pick("Motion","motion",{{"springy","Springy"},{"calm","Calm"},{"off","Off"}})
        if now.motion~="off" then pick("Speed","speed",{{"relaxed","Relaxed"},{"normal","Normal"},{"snappy","Snappy"}}) end
        pick("Pointer effects","pointer",{{"off","Off"},{"subtle","Subtle"},{"full","Full"}})
        pick("Controls come in","entrance",{{"slide","Slide"},{"bounce","Bounce"},{"zoom","Zoom"},{"fade","Fade"}})
    end
    return M
end
