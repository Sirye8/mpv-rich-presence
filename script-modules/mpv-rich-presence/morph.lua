-- SPDX-License-Identifier: AGPL-3.0-or-later
-- Moves a whole look to another one: every color and number in a table, at the same pace. What changes together
-- arrives together, and a change on the way goes on from what is on the screen, at the speed it had.
-- Advance is the spring of motion.lua.
return function(advance)
    local at,speed,to,ends,moving={},{},{},{},{}
    local goal,made
    local M={}

    -- Calls visit for each number, and each part of a color, and builds the same table from what that returns.
    local function build(from,path,visit)
        local out={}
        for key,value in pairs(from) do
            local name=path..key
            local color,share
            if type(value)=="string" and key~="font" then
                color,share=value:match("^(%x%x%x%x%x%x)@([%d%.e%-]+)$")
                color=color or value:match("^%x%x%x%x%x%x$")
            end
            if type(value)=="number" then out[key]=visit(name,value)
            elseif type(value)=="table" then out[key]=build(value,name..".",visit)
            elseif color then
                local parts={}
                for i=1,3 do parts[i]=math.floor(visit(name..i,tonumber(color:sub(i*2-1,i*2),16),255)+.5) end
                out[key]=string.format("%02X%02X%02X",parts[1],parts[2],parts[3])
                local seen=visit(name.."@",tonumber(share) or 1)
                if share or seen<1 then out[key]=out[key].."@"..string.format("%.4f",seen) end
            else out[key]=value end
        end
        return out
    end

    -- Sends everything to the values of a table. Without a spring it is there at once. Seed has the start of
    -- what the last table did not have, or meant something else by, and jump says which names don't move. Returns whether something moves.
    function M.aim(wanted,spring,seed,jump)
        local first=goal==nil
        goal,made=wanted,nil
        local starts={}
        if seed then build(seed,"",function(name,value) starts[name]=value; return value end) end
        local known={}
        build(wanted,"",function(name,value,most)
            known[name]=true
            if starts[name] then at[name],speed[name]=starts[name],0 end
            if first or not spring or at[name]==nil or jump and jump(name) then at[name],speed[name],moving[name]=value,0,nil end
            if to[name]~=value or at[name]~=value then
                -- A share never leaves 0 to 1, and a size never gets below nothing.
                local low,high=math.min(at[name],value),math.max(at[name],value)
                ends[name]={low>=0 and 0 or -math.huge,most or low>=0 and high<=1 and 1 or math.huge}
            end
            to[name]=value
            if at[name]~=value or speed[name]~=0 then moving[name]=true end
            return value
        end)
        for name in pairs(at) do if not known[name] then at[name],speed[name],to[name],ends[name],moving[name]=nil,nil,nil,nil,nil end end
        return next(moving)~=nil
    end
    -- Returns whether something moved, and whether fits is true for one of those names.
    function M.step(dt,pull,damping,fits)
        local any,matched=false,false
        for name in pairs(moving) do
            any=true
            if fits and fits(name) then matched=true end
            local distance,v=advance(at[name]-to[name],speed[name],pull,damping,dt)
            local close=ends[name][2]==255 and .4 or .002*math.max(1,math.abs(to[name]))
            if math.abs(distance)<close and math.abs(v)<close*pull then at[name],speed[name],moving[name]=to[name],0,nil
            else at[name],speed[name]=to[name]+distance,v end
        end
        if any then made=nil end
        return any,matched
    end
    function M.value()
        if not made then
            made=next(moving) and build(goal,"",function(name)
                return math.max(ends[name] and ends[name][1] or -math.huge,math.min(ends[name] and ends[name][2] or math.huge,at[name]))
            end) or goal
        end
        return made
    end
    function M.moving() return next(moving)~=nil end
    function M.forget() at,speed,to,ends,moving,goal,made={},{},{},{},{},nil,nil end
    return M
end
