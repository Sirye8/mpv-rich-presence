-- SPDX-License-Identifier: AGPL-3.0-or-later
-- Where a panel or prompt sits and how large it is, once the user has moved or resized it.
-- A saved place is the middle of the panel across the window and its top edge down the window, both in
-- thousandths, so it stays put when the window changes size. 0 and 1000 stick to the edge. A size is saved as
-- it would be in a window 740 units high, so the panel keeps its share of the window.
return function(model)
    local M={}
    local live,held          -- the place while it is dragged, and until the saved one has caught up
    local kept               -- a place that lasts until the panel closes, when it should not be remembered
    local grab               -- what the pointer took hold of
    local reach,corner,snap=6,16,14

    local function with(place,values)
        local all={}
        for key,value in pairs(place) do all[key]=value end
        for key,value in pairs(values) do all[key]=value end
        return all
    end
    local function saved()
        local place=model.place and model.place() or {}
        if place.remember==false then
            place=with(place,{})
            place.x,place.y=nil,nil
            if kept then place=with(place,kept) end
        end
        return place
    end
    function M.place()
        if live and held and mp.get_time()>held then live,held=nil,nil end
        return live and with(saved(),live) or saved()
    end
    function M.wanted_zoom() return (model.sizable and tonumber(M.place().zoom) or 100)/100 end
    -- On the way to another zoom, it is the one on the screen.
    function M.zoom() return M.shown or M.wanted_zoom() end
    local function share(h) return h*M.zoom()/740 end
    function M.width(place,h) return place.width and math.max(280,place.width*share(h)) end
    function M.height(place,h) return place.height and math.max(200,place.height*share(h)) end
    function M.dragging() return grab and grab.moving end

    -- The room there is, in panel units.
    function M.room(w,h,margins,min_top)
        return {left=12+w*(margins.l or 0),right=w-12-w*(margins.r or 0),top=min_top,bottom=h-12-h*(margins.b or 0)}
    end
    function M.across(place,room,width)
        if not place.x then return end
        local middle=room.left+(room.right-room.left)*place.x/1000
        return math.max(room.left,math.min(middle-width/2,room.right-width))
    end
    function M.down(place,room,height)
        if not place.y then return end
        if place.y>=1000 then return math.max(room.top,room.bottom-height) end
        return math.max(room.top,math.min(room.top+(room.bottom-room.top)*place.y/1000,room.bottom-height))
    end

    -- Which edges the pointer is on: a string of l, r, t and b, or nil.
    function M.grip(box,x,y)
        if not model.sizable or M.place().lock_size then return end
        if x<box.left-reach or x>box.right+reach or y<box.top-reach or y>box.bottom+reach then return end
        local left,right=x<=box.left+3,x>=box.right-3
        local top,bottom=y<=box.top+3,y>=box.bottom-3
        if not (left or right or top or bottom) then return end
        -- Near a corner both sides move.
        if left or right then top,bottom=top or y<=box.top+corner,bottom or y>=box.bottom-corner end
        if top or bottom then left,right=left or x<=box.left+corner,right or x>=box.right-corner end
        return (left and "l" or right and "r" or "")..(top and "t" or bottom and "b" or "")
    end
    M.reach=reach
    function M.movable() return model.place and not M.place().lock_place end

    function M.take(kind,box,x,y)
        grab={kind=kind,x=x,y=y,left=box.left,right=box.right,top=box.top,bottom=box.bottom,moving=kind~="move"}
    end
    function M.held() return grab~=nil end

    local function round(value) return math.floor(value+.5) end
    local function near(value,to) return math.abs(value-to)<=(model.motion and model.motion().magnetic==false and 1 or snap) end

    -- Follows the pointer. Returns true once the place has changed.
    function M.drag(x,y,room,h)
        if not grab then return end
        local dx,dy=x-grab.x,y-grab.y
        if not grab.moving then
            if dx*dx+dy*dy<25 then return end
            grab.moving=true
        end
        held=nil
        live=live or {}
        local left,right,top,bottom=grab.left,grab.right,grab.top,grab.bottom
        local kind=grab.kind
        if kind=="move" then
            local width,height=right-left,bottom-top
            left=math.max(room.left,math.min(left+dx,room.right-width))
            top=math.max(room.top,math.min(top+dy,room.bottom-height))
            -- The edges and the middle of the window pull it in.
            if near(left,room.left) then left=room.left elseif near(left+width,room.right) then left=room.right-width
            elseif near(left+width/2,(room.left+room.right)/2) then left=(room.left+room.right-width)/2 end
            if near(top,room.top) then top=room.top elseif near(top+height,room.bottom) then top=room.bottom-height end
            right,bottom=left+width,top+height
        else
            local small,low=280,200
            if kind:find("l") then left=math.max(room.left,math.min(left+dx,right-small)); if near(left,room.left) then left=room.left end end
            if kind:find("r") then right=math.min(room.right,math.max(right+dx,left+small)); if near(right,room.right) then right=room.right end end
            if kind:find("t") then top=math.max(room.top,math.min(top+dy,bottom-low)); if near(top,room.top) then top=room.top end end
            if kind:find("b") then bottom=math.min(room.bottom,math.max(bottom+dy,top+low)); if near(bottom,room.bottom) then bottom=room.bottom end end
            if kind:find("[lr]") then live.width=math.max(280,math.min(1200,round((right-left)/share(h)))) end
            if kind:find("[tb]") then live.height=math.max(200,math.min(2400,round((bottom-top)/share(h)))) end
        end
        if left<=room.left+.5 then live.x=0 elseif right>=room.right-.5 then live.x=1000
        else live.x=math.max(1,math.min(999,round(((left+right)/2-room.left)/(room.right-room.left)*1000))) end
        if top<=room.top+.5 then live.y=0 elseif bottom>=room.bottom-.5 then live.y=1000
        else live.y=math.max(1,math.min(999,round((top-room.top)/(room.bottom-room.top)*1000))) end
        return true
    end
    -- Lets go and saves what changed. Returns whether it was dragged at all.
    function M.drop()
        if not grab then return end
        local moved=grab.moving and live~=nil
        grab=nil
        if moved then
            local values=with(live,{})
            if model.place().remember==false then
                kept={x=live.x,y=live.y}
                values.x,values.y,live.x,live.y=nil,nil,nil,nil
            end
            held=mp.get_time()+1
            if next(values) then model.save_place(values) end
        end
        return moved
    end
    function M.change(values)
        live,held=live or {},mp.get_time()+1
        for key,value in pairs(values) do live[key]=value end
        model.save_place(values)
    end
    function M.forget() live,held,grab,kept=nil,nil,nil,nil end
    return M
end
