-- SPDX-License-Identifier: AGPL-3.0-or-later
-- Springs for the panel. A spring can be sent somewhere else while it moves and keeps its speed,
-- so a panel that is closed while it opens turns around instead of jumping.
-- Each kind has a pull (how fast it gets there) and a damping (1 never overshoots, less bounces).
local kinds={
    panel={17,.72},     -- the panel and the pill growing
    pop={13,.68},       -- a prompt coming out of the window edge
    spread={11,.66},    -- getting wider on the way
    trail={9,.78},      -- its near side, which lets go of the edge last
    sink={15,1},        -- back into the edge
    tip={21,.66},       -- a tooltip or dropdown growing out of what it belongs to
    leave={24,1},       -- anything that goes away
    grow={17,.72},      -- the whole panel when it opens
    away={24,1},        -- and when it closes
    back={15,1},        -- a tooltip that goes
    let={42,.60},       -- what was pressed, coming back
    turn={30,1},        -- one page taking the place of another
    glide={26,.80},     -- the selection moving between rows
    rise={30,.55},      -- a tile lifting under the pointer
    press={42,.60},     -- giving way to a click, and coming back
    slide={30,.72},     -- switches and segmented choices
    fade={30,1},        -- opacity
    scroll={21,1},      -- a page under the wheel
    breathe={6,1},      -- the caret of a text box while nothing is typed
    bounce={24,.62},    -- the same page where it ends
    morph={22,.82},     -- one look turning into another
}
-- The springs of mpv-aura-osd that move the same kind of thing.
local twins={panel="panel",pop="near",spread="near",trail="near",sink="sink",tip="near",leave="fade",grow="near",away="retreat",
    back="retreat",let="bounce",turn="follow",glide="follow",rise="rise",press="press",slide="near",fade="fade",scroll="follow",bounce="follow",morph="morph"}
local speeds={relaxed=.72,normal=1,fast=1.35}

-- Where a spring is after some time: how far from its end, and its speed. It is the exact solution, so a late frame
-- lands where it should instead of flying past.
local function advance(d,v,w,z,dt)
    if z<1 then
        local wd=w*math.sqrt(1-z*z)
        local decay,c,n=math.exp(-z*w*dt),math.cos(wd*dt),math.sin(wd*dt)
        local b=(v+z*w*d)/wd
        return decay*(d*c+b*n),decay*((b*wd-z*w*d)*c-(d*wd+z*w*b)*n)
    end
    local decay,b=math.exp(-w*dt),v+w*d
    return (d+b*dt)*decay,(v-w*b*dt)*decay
end

return function(settings)
    local springs,values={},{}
    local M={}

    local function config()
        local s=settings and settings() or {}
        return s.style or "springy",tonumber(s.speed) or speeds[s.speed] or speeds.fast,s.springs
    end

    function M.get(key,default)
        local value=values[key]
        if value==nil then return default or 0 end
        return value
    end
    function M.has(key) return values[key]~=nil end
    function M.set(key,value)
        springs[key]=nil
        values[key]=value
    end
    -- Moves a value and where it is going by the same distance, when everything around it moved.
    function M.shift(key,distance)
        if values[key]==nil then return end
        values[key]=values[key]+distance
        if springs[key] then springs[key].to=springs[key].to+distance end
    end
    function M.clear(key) springs[key],values[key]=nil,nil end
    function M.active(key) return springs[key]~=nil end
    function M.still() return (config())=="off" end
    M.advance=advance
    -- The pull and the damping of a kind, or nil when nothing should move.
    function M.spring(kind)
        local style,speed,theirs=config()
        if style=="off" then return end
        local pull=theirs and theirs[twins[kind]] or kinds[kind]
        return pull[1]*speed,style=="calm" and 1 or pull[2]
    end
    function M.any() return next(springs)~=nil end
    -- Where a value is going, which is where it is once it stops.
    function M.target(key,default) return springs[key] and springs[key].to or M.get(key,default) end

    -- Sends a value to a new place. Precision is how close counts as arrived: pixels need less than fades.
    -- Returns whether something has to move.
    function M.to(key,to,kind,precision)
        local style,speed,theirs=config()
        if style=="off" or values[key]==nil then M.set(key,to); return false end
        local spring=springs[key]
        if not spring then
            if values[key]==to then return false end
            spring={v=0}
            springs[key]=spring
        end
        local pull=theirs and theirs[twins[kind or "fade"]] or kinds[kind or "fade"]
        spring.to,spring.w,spring.eps=to,pull[1]*speed,precision or .004
        spring.z=style=="calm" and 1 or pull[2]
        return true
    end

    -- A push without a new destination, such as the small hop of a tile that was clicked.
    function M.kick(key,velocity,kind)
        if values[key]==nil then values[key]=0 end
        local style=config()
        if style~="springy" then return false end
        local to=M.target(key)
        springs[key]=springs[key] or {v=0,to=to}
        local spring=springs[key]
        M.to(key,to,kind)
        spring.v=spring.v+velocity
        return true
    end

    -- Moves everything by the time that passed.
    function M.step(dt)
        for key,s in pairs(springs) do
            local x,v=advance(values[key]-s.to,s.v,s.w,s.z,dt)
            if math.abs(x)<s.eps and math.abs(v)<s.eps*s.w then
                values[key]=s.to
                springs[key]=nil
            else
                values[key],s.v=s.to+x,v
            end
        end
        return M.any()
    end
    function M.finish()
        for key,s in pairs(springs) do values[key]=s.to end
        springs={}
    end
    function M.reset() springs,values={},{} end
    return M
end
