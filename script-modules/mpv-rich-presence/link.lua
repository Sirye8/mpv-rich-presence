-- SPDX-License-Identifier: AGPL-3.0-or-later
-- The link with mpv-aura-osd. It says how it looks in user-data/mpv-aura-osd, and the panel and the prompts can follow.
-- Where they are is published for it in user-data/mpv-rich-presence. Without it none of this shows anywhere.
return function(options)
    local M={}
    local other,given,look
    local motions={springy="springy",smooth="calm",none="off"}

    local function number(value,low,high,default)
        value=tonumber(value)
        return value and math.max(low,math.min(high,value)) or default
    end
    -- Everything about the look, for a panel that can't be told apart from those of mpv-aura-osd. Nil when a part is
    -- missing, as with an older version of it. Then the few values of read() have to do.
    local ranges={
        alphas={dim={0,1},faint={0,1},track={0,1},hover={0,1},press={0,1},menu={0,1}},
        glass={body_top={0,1},body_bottom={0,1},rim_top={0,1},rim_bottom={0,1},saturation={0,4},fit={-1,1},shadow={0,1.5},
            blur={.1,4},bend={0,1},fringe={0,1}},
        sizes={panel_radius={0,28},row_radius={0,18},row={24,60},heading={20,60},head={30,80},pad={0,20},text={8,28},
            small={8,28},note={8,28},title={8,32}},
    }
    local function whole(from)
        local all={scale=number(from.scale,.4,8),colors={},springs={},options=type(from.options)=="table" and from.options or {}}
        if not all.scale or type(from.colors)~="table" or type(from.springs)~="table" then return end
        for _,name in ipairs({"top","bottom","solid","ink","wash","accent","on_accent","good","warn","bad"}) do
            local value=type(from.colors[name])=="string" and from.colors[name]:match("^%x%x%x%x%x%x$")
            if not value then return end
            all.colors[name]=value:upper()
        end
        for part,names in pairs(ranges) do
            if type(from[part])~="table" then return end
            all[part]={}
            for name,range in pairs(names) do
                all[part][name]=number(from[part][name],range[1],range[2])
                if not all[part][name] then return end
            end
        end
        for _,name in ipairs({"panel","retreat","near","sink","follow","rise","press","bounce","fade"}) do
            local one=from.springs[name]
            if type(one)~="table" then return end
            all.springs[name]={number(one[1],1,200),number(one[2],.1,1)}
            if not all.springs[name][2] then return end
        end
        -- The one between two looks came later.
        local morph=from.springs.morph
        if type(morph)=="table" and tonumber(morph[1]) and tonumber(morph[2]) then all.springs.morph={number(morph[1],1,200),number(morph[2],.1,1)} end
        all.glass.mode=from.glass.mode
        all.pointer=from.pointer
        return all
    end
    -- Anything can write these properties, so only what makes sense is used.
    local function read(from)
        if type(other)~="table" or type(from)~="table" then return end
        local colors={}
        for _,name in ipairs({"background","accent","ink"}) do
            local value=type(from[name])=="string" and from[name]:match("^#?(%x%x%x%x%x%x)$")
            if not value then return end
            colors[name]=value:upper()
        end
        local strength=number(from.strength,0,32,12)
        local font=type(from.font)=="string" and from.font:gsub("[{}\\%c]","") or ""
        return {background=colors.background,accent=colors.accent,ink=colors.ink,dark=from.dark,
            opacity=number(from.opacity,0,100,80),blur=from.blur==true and strength>=1,strength=math.max(2,strength),
            shadow=number(from.shadow,0,1.5,1),radius=number(from.radius,0,28),
            font=font:match("%S") and font or nil,
            motion=motions[from.motion] or "springy",speed=number(from.speed,.25,4,1),whole=whole(from)}
    end
    local function changed()
        look=read(given)
        if options.redraw then options.redraw() end
    end
    mp.observe_property("user-data/mpv-aura-osd/link","native",function(_,value)
        if (other~=nil)==(value~=nil) then other=value return end
        other=value
        changed()
    end)
    local theirs
    mp.observe_property("user-data/mpv-aura-osd/boxes","native",function(_,value) theirs=value end)
    mp.observe_property("user-data/mpv-aura-osd/look","native",function(_,value) given=value; changed() end)

    function M.present() return look~=nil end
    -- It draws on layer 2000, and its start screen fills the window. The panel belongs above that.
    function M.layer() return other~=nil and 2001 or 0 end
    -- The look to follow, or nil. Saved are the options of the panel, which can turn it off.
    function M.look(saved) return not (saved and saved.follow_aura==false) and look or nil end
    -- Whether one of its menus or questions is in this part of the window.
    function M.over(x,y,r,b)
        for _,box in ipairs(type(theirs)=="table" and theirs or {}) do
            box=type(box)=="table" and box or {}
            local left,top,right,bottom=number(box[1],-1e5,1e5),number(box[2],-1e5,1e5),number(box[3],-1e5,1e5),number(box[4],-1e5,1e5)
            if left and top and right and bottom and left<r and right>x and top<b and bottom>y then return true end
        end
        return false
    end
    -- Changes one of its options. It checks and saves the value, and the new look comes back at once.
    function M.set(option,value)
        local name=type(other)=="table" and type(other.name)=="string" and other.name:match("^[%w_]+$")
        if name then mp.commandv("script-message-to",name,"set-look",option,tostring(value)) end
    end

    -- Where the panel and the prompts come to rest, in window pixels. The plugin publishes it, since a script
    -- that sets a property has to wait for the next video frame.
    local last,timer="[]",nil
    function M.moved()
        if timer then return end
        timer=mp.add_timeout(.05,function()
            timer=nil
            local parts={}
            for _,box in ipairs(options.boxes and options.boxes() or {}) do
                parts[#parts+1]=string.format("[%d,%d,%d,%d]",math.floor(box[1]),math.floor(box[2]),math.ceil(box[3]),math.ceil(box[4]))
            end
            local now="["..table.concat(parts,",").."]"
            if now==last then return end
            last=now
            mp.command_native_async({"script-message-to","rich_presence","boxes",now},function() end)
        end)
    end
    return M
end
