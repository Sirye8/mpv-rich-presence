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
            shadow=number(from.shadow,0,1.5,1),radius=number(from.radius,2,28),
            font=font:match("%S") and font or nil,
            motion=motions[from.motion] or "springy",speed=number(from.speed,.25,4,1)}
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
    mp.observe_property("user-data/mpv-aura-osd/look","native",function(_,value) given=value; changed() end)

    function M.present() return look~=nil end
    -- It draws on layer 2000, and its start screen fills the window. The panel belongs above that.
    function M.layer() return other~=nil and 2001 or 0 end
    -- The look to follow, or nil. Saved are the options of the panel, which can turn it off.
    function M.look(saved) return not (saved and saved.follow_aura==false) and look or nil end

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
