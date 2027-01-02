-- SPDX-License-Identifier: AGPL-3.0-or-later
-- The text box: what is typed, and how it moves. Letters are placed by mpv itself: every moving part is drawn as the
-- whole line with only that part visible, so it ends exactly where the line has it.
return function(D,motion)
    local M={}
    local size=15
    local hidden="{\\alpha&HFF&}"
    local number=0
    local timer,left
    local function visible(opacity) return "{\\alpha&H"..D.alpha(math.max(0,math.min(1,opacity))).."&}" end
    -- mpv drops normal spaces at the ends of a line.
    local function text(value) return (D.escape(value):gsub(" ","\194\160")) end
    local function measure(value) return D.measure(value,size)*D.exact() end
    local function width(session,to) return measure(session.value:sub(1,to)) end
    local function key(name) return "type:"..name end

    -- The caret is steady while something happens, and breathes slowly after that.
    local function rest(session)
        if timer then timer:kill(); timer=nil end
        motion.to(key("caret:seen"),1,"fade")
        if motion.still() then return end
        local low=true
        timer=mp.add_timeout(.6,function()
            local function turn()
                if session.ended then timer:kill(); timer=nil; return end
                motion.to(key("caret:seen"),low and .15 or 1,"breathe")
                low=not low
                session.animate()
            end
            timer=mp.add_periodic_timer(.8,turn)
            turn()
        end)
    end
    -- Keeps the caret inside the box, and sends everything to where it belongs now.
    local function settle(session,at_once)
        local at,all=width(session,session.cursor),width(session,#session.value)
        local room=session.room or 1000
        local shift=motion.target(key("shift"))
        if at-shift>room-4 then shift=at-room+4 elseif at-shift<12 then shift=at-12 end
        shift=math.max(0,math.min(shift,all-room+4))
        if at_once then motion.set(key("caret"),at); motion.set(key("shift"),shift)
        else motion.to(key("caret"),at,"rise",.1); motion.to(key("shift"),shift,"fade",.1) end
        motion.to(key("empty"),session.value=="" and 1 or 0,"fade")
        motion.to(key("clear"),session.value~="" and 1 or 0,session.value~="" and "rise" or "leave")
        motion.to(key("selected"),session.selected and session.value~="" and 1 or 0,"fade")
        if session.selected and session.value~="" then
            session.marked=all
            local value=session.value
            D.extent(text(value),size,all,function(wide)
                if wide and not session.ended and session.value==value then session.marked=wide; session.animate() end
            end)
        end
        rest(session)
        session.animate()
    end

    function M.begin(session)
        session.fresh,session.gone={},{}
        session.cursor,session.selected=#session.value,true
        motion.set(key("open"),0); motion.to(key("open"),1,"slide")
        for _,name in ipairs({"shift","caret","selected"}) do motion.set(key(name),0) end
        motion.set(key("caret:seen"),1)
        motion.set(key("empty"),session.value=="" and 1 or 0)
        motion.set(key("clear"),0)
        left=nil
        D.exact(function() if not session.ended then settle(session,true) end end)
        settle(session,true)
    end
    -- The box shrinks back into the row it came from.
    function M.finish(session,row)
        session.ended=true
        if timer then timer:kill(); timer=nil end
        for _,name in ipairs({"caret","caret:seen","shift","empty","clear","selected"}) do motion.clear(key(name)) end
        for _,list in ipairs({session.fresh or {},session.gone or {}}) do
            for _,part in ipairs(list) do motion.clear(part.key) end
        end
        motion.clear(key("open"))
        if row then
            left=row
            motion.set(key("left"),1); motion.to(key("left"),0,"leave")
            if session.animate then session.animate() end
        end
    end
    function M.leaving(row) return left~=nil and left==row and motion.active(key("left")) end

    -- Takes out a part of the text. It fades where it stood.
    local function cut(session,from,to)
        if to<=from then return end
        number=number+1
        local part={line=session.value,from=from,to=to,shift=motion.get(key("shift")),key=key("gone:"..number)}
        motion.set(part.key,1); motion.to(part.key,0,"leave")
        if #session.gone>24 then motion.clear(table.remove(session.gone,1).key) end
        session.gone[#session.gone+1]=part
        session.value=session.value:sub(1,from)..session.value:sub(to+1)
        for i=#session.fresh,1,-1 do
            local one=session.fresh[i]
            if one.from>=to then one.from,one.to=one.from-(to-from),one.to-(to-from)
            elseif one.to>from then motion.clear(one.key); table.remove(session.fresh,i) end
        end
        session.cursor=from
    end
    function M.insert(session,value)
        value=(value or ""):gsub("[%c]"," ")
        if value=="" then return false end
        if session.selected then cut(session,0,#session.value); session.selected=false end
        if #session.value+#value>8192 then settle(session); return true end
        local at=session.cursor
        session.value=session.value:sub(1,at)..value..session.value:sub(at+1)
        for i=#session.fresh,1,-1 do
            local one=session.fresh[i]
            if one.from>=at then one.from,one.to=one.from+#value,one.to+#value
            elseif one.to>at then motion.clear(one.key); table.remove(session.fresh,i) end
        end
        number=number+1
        local part={from=at,to=at+#value,key=key("new:"..number)}
        motion.set(part.key,0); motion.to(part.key,1,"slide")
        session.fresh[#session.fresh+1]=part
        session.cursor=at+#value
        settle(session)
        return true
    end
    -- Where the caret lands one character or one word further.
    local function step(session,direction,word)
        local value,at=session.value,session.cursor
        local function one(i)
            repeat i=i+direction until i<=0 or i>=#value or not value:sub(i+1,i+1):match("[\128-\191]")
            return math.max(0,math.min(#value,i))
        end
        if not word then return one(at) end
        -- The character in the way, in the direction of travel.
        local function blank(i)
            local ch=direction<0 and value:sub(i,i) or value:sub(i+1,i+1)
            return ch:match("^[%s%p]$")~=nil
        end
        local function past(i) return direction<0 and i<=0 or direction>0 and i>=#value end
        while not past(at) and blank(at) do at=one(at) end
        while not past(at) and not blank(at) do at=one(at) end
        return at
    end
    function M.move(session,to)
        session.cursor,session.selected=to,false
        settle(session)
    end
    function M.step(session,direction,word)
        if session.selected and not word then M.move(session,direction<0 and 0 or #session.value)
        else M.move(session,step(session,direction,word)) end
    end
    function M.erase(session,direction,word)
        local before=session.value
        if session.selected then cut(session,0,#session.value)
        else
            local edge=step(session,direction,word)
            cut(session,math.min(edge,session.cursor),math.max(edge,session.cursor))
        end
        session.selected=false
        settle(session)
        return session.value~=before
    end
    function M.clear(session)
        session.selected=true
        return M.erase(session,-1)
    end
    function M.select(session)
        session.cursor,session.selected=#session.value,true
        settle(session)
    end
    -- A click puts the caret between the two letters it is closest to. A second one right after it takes everything.
    function M.press(session,x)
        local now=mp.get_time()
        if session.pressed and now-session.pressed<.35 then session.pressed=nil; M.select(session); return end
        session.pressed=now
        local want,at,i=x-(session.first or 0)+motion.get(key("shift")),0,0
        for ch in session.value:gmatch(D.char) do
            local after=measure(session.value:sub(1,i+#ch))
            if want<(at+after)/2 then break end
            i,at=i+#ch,after
        end
        M.move(session,i)
    end

    local function cross(ass,x,y,grown,color,opacity)
        local arm=3.2*grown
        D.badge(ass,x,y,8.5*grown,color,.16*opacity)
        D.stroke(ass,x-arm,y-arm,x+arm,y+arm,color,opacity)
        D.stroke(ass,x+arm,y-arm,x-arm,y+arm,color,opacity)
    end
    -- The outline of the box. It opens from the side where the row had its value. A search box is always there.
    local function outline(ass,item,theme,open,opacity)
        local x,y,r,b=item.x+3,item.y+(item.search and 2 or 3),item.r-3,item.b-(item.search and 2 or 3)
        if item.search then x,r=item.x,item.r
        else x=math.max(item.x+1,r-(b-y)-(r-x-(b-y))*open) end
        local seen=math.max(0,math.min(1,open))
        D.box(ass,x,y,r,b,(theme.veil or theme.text),(item.search and 0 or .10)*seen*opacity,(b-y)/2,.85*seen*opacity,theme.accent)
        return x
    end
    function M.draw_leaving(ass,item,theme,opacity) outline(ass,item,theme,motion.get(key("left")),opacity) end

    function M.draw(ass,item,session,theme,opacity,offset)
        local open=motion.get(key("open"),1)
        outline(ass,item,theme,open,opacity)
        opacity=opacity*math.max(0,math.min(1,(open-.25)/.5))
        local first,last=item.x+(item.search and 40 or 17)+(offset or 0),item.r-38
        local mid=(item.y+item.b)/2
        local y=D.middle(mid,size)
        session.first=first
        if session.room~=last-first then session.room=last-first; settle(session,true) end
        local clip=string.format("\\clip(%d,%d,%d,%d)",math.ceil(first)-3,math.floor(item.y),math.floor(last)+3,math.ceil(item.b))
        local at=first-motion.get(key("shift"))

        local empty=motion.get(key("empty"))
        if item.search and empty>.01 then
            D.label(ass,first+5+8*(1-empty),y,D.escape(session.prompt),size,theme.muted,.9*empty*opacity,nil,false,clip)
        end
        local marked=motion.get(key("selected"))
        if marked>.01 then
            D.box(ass,math.max(first-3,at-.5),mid-9.7,math.min(last+3,at+(session.marked or 0)+1),mid+6.5,theme.accent,.4*marked*opacity,2)
        end
        -- The line itself, with gaps for the letters that are still on their way.
        local value,parts,done=session.value,{},0
        for i=#session.fresh,1,-1 do
            if not motion.active(session.fresh[i].key) then motion.clear(session.fresh[i].key); table.remove(session.fresh,i) end
        end
        table.sort(session.fresh,function(a,b) return a.from<b.from end)
        for _,part in ipairs(session.fresh) do
            parts[#parts+1]=visible(opacity)..text(value:sub(done+1,part.from))..hidden..text(value:sub(part.from+1,part.to))
            done=part.to
        end
        parts[#parts+1]=visible(opacity)..text(value:sub(done+1))
        if value~="" then D.label(ass,at,y,table.concat(parts),size,theme.text,opacity,nil,false,clip) end
        -- A new letter rises and grows into its place. The hidden end of the line keeps it on the same height.
        for _,part in ipairs(session.fresh) do
            local p=motion.get(part.key)
            local grown=.72+.28*p
            local own=value:sub(part.from+1,part.to)
            D.label(ass,at+measure(own)*(1-grown)/2,y+5*(1-p),hidden..text(value:sub(1,part.from))
                ..visible(p*opacity)..string.format("{\\fscx%.1f\\fscy%.1f}",grown*100,grown*100)..text(own)..hidden.."{\\fscx100\\fscy100}|",
                size,theme.text,opacity,nil,false,clip)
        end
        for i=#session.gone,1,-1 do
            local part=session.gone[i]
            if not motion.active(part.key) then motion.clear(part.key); table.remove(session.gone,i)
            else
                local p=motion.get(part.key)
                D.label(ass,first-part.shift,y-5*(1-p),hidden..text(part.line:sub(1,part.from))..visible(p*opacity)
                    ..text(part.line:sub(part.from+1,part.to)),size,theme.text,opacity,nil,false,clip)
            end
        end
        -- The caret glides after the text, and is a little shorter on the way.
        if not session.selected or value=="" then
            local away=motion.get(key("caret"))-width(session,session.cursor)
            -- Thin, but never thinner than a pixel of the window.
            D.caret(ass,at+away,mid-1.6,math.max(1.1,1/(session.scale or 1)),16-4*math.min(1,math.abs(away)/14),hidden..text(value:sub(1,session.cursor)),size,
                theme.accent,motion.get(key("caret:seen"),1)*opacity,clip)
        end
        local clear=motion.get(key("clear"))
        if clear>.01 then
            local hot=motion.get("hover:typing:clear")
            if hot>0 then D.badge(ass,item.r-20,mid,12*clear*(.8+.2*hot),theme.twin and theme.line or theme.veil or theme.text,(theme.twin and theme.alphas.press or .18)*hot*math.min(1,clear)*opacity) end
            cross(ass,item.r-20,mid,clear,hot>.5 and theme.text or theme.muted,math.min(1,clear)*opacity)
        end
    end
    return M
end
