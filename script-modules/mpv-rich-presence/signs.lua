-- SPDX-License-Identifier: AGPL-3.0-or-later
-- mpv draws subtitles after the blur of the panel, so a line or a sign behind the panel would stay sharp.
-- Where there is one, soft patches in the colours of the picture are drawn over it, below the panel itself.
-- Everywhere else the blur stays as it is and keeps moving with the film.
-- Refresh sends the glass again, for when the shadow changes sides.
return function(options,refresh)
    local M={}
    local has_ffi,ffi=pcall(require,"ffi")
    local assdraw=require "mp.assdraw"
    local floor,max,min=math.floor,math.max,math.min
    local ROWS,FINE=26,has_ffi and 8 or 4 -- rows of patches in the height of the film, and looks per patch in each direction
    -- mpv comes with plain Lua on some systems, which reads a picture more slowly. Fewer looks make up for that.
    local pixel=has_ffi and function(data,at) return data[at],data[at+1],data[at+2] end
        or function(data,at) return data:byte(at+1,at+3) end
    local FADE=.16
    local areas,on,style=nil,false,{}
    local seen={} -- what mpv says about the subtitles
    local grid -- cols, rows and one entry per patch that is or was covered
    local blend,ticking=1,nil
    local busy,last,wait=false,-9,nil
    -- Fresh: there is a new line. Redrawn: a line began, maybe the same one again. Shifted: the last look found
    -- it in another place. Touched: when the panel last moved. Seeking: no line is known until mpv is there.
    local fresh,redrawn,shifted,touched,seeking,took=false,false,false,-9,false,0
    local hit,hit_cols -- where subtitles were at the last look
    -- The colours of the film, kept ready while the panel is open. A sign is covered with them the moment it starts,
    -- and a moment later it is known where exactly it is. Guessed: that moment isn't over yet.
    local film_colours,guessed=nil,false
    -- Until when a sign that was announced may still come.
    local AHEAD=.25
    local ahead,expected,alarm
    local habits={} -- per style of the subtitles: where its lines were behind the panel, and how often they weren't
    local overlay,shown,drawn_for
    -- Whether the shadow of the panel is drawn here. In a film with subtitles it is all the time: changing between
    -- this one and that of the shader shows as a flicker, because the two never change with the same picture.
    local shaded=false

    local function playing_line()
        if seen["sub-visibility"]==false or not seen.sid or seen.sid=="no" then return false end
        -- Subtitles that are pictures have no text, and not every kind says when it starts.
        return (seen["sub-text"] or "")~="" or seen["sub-start"]~=nil or seen.pictures==true
    end

    -- Does to a colour what the shader of the glass does after its blur.
    local function graded(r,g,b)
        local twin=style.twin
        if twin then
            local light=.2126*r+.7152*g+.0722*b
            local function pulled(c) return max(0,min(1,light+(c-light)*twin.saturation)) end
            r,g,b=pulled(r),pulled(g),pulled(b)
            light=.2126*r+.7152*g+.0722*b
            if twin.limit>0 then
                local most=1-twin.limit
                local part=max(0,min(1,(light-.6*most)/(1-.6*most)))
                local k=1+(most/max(light,.001)-1)*part*part*(3-2*part)
                return r*k,g*k,b*k
            end
            local k=max(0,min(1,(-twin.limit-light)/max(1-light,.001)))
            return r+(1-r)*k,g+(1-g)*k,b+(1-b)*k
        end
        if not style.frost then return r,g,b end
        local light=.2126*r+.7152*g+.0722*b
        r,g,b=light+(r-light)*1.35,light+(g-light)*1.35,light+(b-light)*1.35
        local function smooth(low,high,x) x=max(0,min(1,(x-low)/(high-low))); return x*x*(3-2*x) end
        if style.light then
            local k=.45*smooth(.6,0,light)
            r,g,b=r+(1-r)*k,g+(1-g)*k,b+(1-b)*k
        else
            local k=1-.2*smooth(.5,1,light)
            r,g,b=r*k,g*k,b*k
        end
        return max(0,min(1,r)),max(0,min(1,g)),max(0,min(1,b))
    end

    -- Takes the colours of the film and compares it with the picture that has subtitles, when there is one.
    local function study(without,with)
        if without.w<64 or without.h<64 or with and (with.w~=without.w or with.h~=without.h) then return false end
        local rows=ROWS
        local cols=max(4,floor(rows*without.w/without.h+.5))
        if not with and hit_cols~=cols then hit=nil end
        local film,both=without.data,with and with.data
        if has_ffi then film,both=ffi.cast("const uint8_t*",film),both and ffi.cast("const uint8_t*",both) end
        local mean={cols=cols,rows=rows}
        if with then hit,hit_cols={},cols end
        for row=0,rows-1 do
            for col=0,cols-1 do
                local red,green,blue,differs=0,0,0,false
                for j=0,FINE-1 do
                    local y=floor((row+(j+.5)/FINE)*without.h/rows)
                    for i=0,FINE-1 do
                        local x=4*floor((col+(i+.5)/FINE)*without.w/cols)
                        local p=y*without.stride+x
                        local b1,g1,r1=pixel(film,p)
                        blue,green,red=blue+b1,green+g1,red+r1
                        if both then
                            local b2,g2,r2=pixel(both,y*with.stride+x)
                            if math.abs(b1-b2)+math.abs(g1-g2)+math.abs(r1-r2)>36 then differs=true end
                        end
                    end
                end
                local n=row*cols+col
                mean[n]={red,green,blue}
                if differs then hit[n]=true end
            end
        end
        film_colours=mean
        return true
    end

    -- The patches to draw, by their number: those that wanted says yes to, in the colours of the film around them.
    local function patches(wanted)
        local cols,rows,cells=film_colours.cols,film_colours.rows,{}
        local whole=FINE*FINE*255
        for row=0,rows-1 do
            for col=0,cols-1 do
                if wanted(col,row) then
                    local r,g,b,total=0,0,0,0
                    for y=max(0,row-1),min(rows-1,row+1) do
                        for x=max(0,col-1),min(cols-1,col+1) do
                            local one,weight=film_colours[y*cols+x],(x==col and 2 or 1)*(y==row and 2 or 1)
                            r,g,b,total=r+one[1]*weight,g+one[2]*weight,b+one[3]*weight,total+weight
                        end
                    end
                    cells[row*cols+col]={r/total/whole,g/total/whole,b/total/whole,1}
                end
            end
        end
        return cells,cols,rows
    end
    local function beside_hit(col,row)
        local cols,rows=film_colours.cols,film_colours.rows
        for y=max(0,row-1),min(rows-1,row+1) do
            for x=max(0,col-1),min(cols-1,col+1) do if hit[y*cols+x] then return true end end
        end
        return false
    end

    local function mixed(cell)
        local from,to,k=cell.from,cell.to,blend
        return from[1]+(to[1]-from[1])*k,from[2]+(to[2]-from[2])*k,from[3]+(to[3]-from[3])*k,from[4]+(to[4]-from[4])*k
    end

    local function draw()
        local d=seen["osd-dimensions"]
        local parts={}
        local covered=grid and next(grid.cells)
        if on and (covered or shaded and style.depth) and type(d)=="table" and (d.w or 0)>0 then
            local left,top=d.ml or 0,d.mt or 0
            local w,h=1,1
            if covered then w,h=(d.w-left-(d.mr or 0))/grid.cols,(d.h-top-(d.mb or 0))/grid.rows end
            local key={d.w,d.h,left,top,shaded and style.depth or 0,style.look}
            for name,area in pairs(areas) do
                key[#key+1]=name
                for i=1,6 do key[#key+1]=string.format("%.1f",area[i]) end
            end
            key=table.concat(key,",")
            -- The panel draws itself often without going anywhere, as when a page scrolls.
            if blend==1 and key==drawn_for then return end
            drawn_for=blend==1 and key or nil
            for _,area in pairs(areas) do
                local x1,y1,x2,y2,radius,strength=area[1]+left,area[2]+top,area[3]+left,area[4]+top,area[5],area[6]
                local straight=string.format("\\clip(%d,%d,%d,%d)",floor(x1+.5),floor(y1+.5),floor(x2+.5),floor(y2+.5))
                local round
                local function path(shift,grow)
                    local shape=assdraw.ass_new()
                    shape:round_rect_cw(x1-grow,y1+shift-grow,x2+grow,y2+shift+grow,radius+grow)
                    return shape.text
                end
                if shaded and style.depth then
                    -- The same shadow as in the shader.
                    parts[#parts+1]=string.format("{\\an7\\pos(0,0)\\bord0\\shad0\\blur%.1f\\iclip(4,%s)\\1c&H000000&\\1a&H%02X&\\p4}%s{\\p0}",
                        .447*radius,path(0,0),floor((1-.42*style.depth*strength)*255+.5),path(.35*radius,.68*radius))
                end
                -- Patches reach into each other, so that no seams show. A row is two lines for mpv, each with every
                -- other patch, because mpv needs a while for every single line, again with each picture of the panel.
                local wide,high=floor(1.3*w+.5),floor(1.3*h+.5)
                local function square(width,height) return string.format("m 0 0 l %d 0 %d %d 0 %d",width*8,width*8,height*8,height*8) end
                local shape,gap=square(wide,high),string.format("{\\1a&HFF&}m 0 0 l %.0f 0 %.0f 8 0 8",(2*w-wide)*8,(2*w-wide)*8)
                local from,to=max(0,floor((x1-left)/w-1.3)),covered and min(grid.cols-1,floor((x2-left)/w+.3)) or -1
                for row=max(0,floor((y1-top)/h-1.3)),covered and min(grid.rows-1,floor((y2-top)/h+.3)) or -1 do
                    local t=floor(top+(row-.15)*h+.5)
                    for odd=0,1 do
                        local line
                        for col=from+odd,to,2 do
                            local cell=grid.cells[row*grid.cols+col]
                            local red,green,blue,alpha
                            if cell then red,green,blue,alpha=mixed(cell); alpha=alpha*strength end
                            if cell and alpha>.004 then
                                -- Only now, so that the patches change together with the glass when it gets another look.
                                -- A screenshot of a film in its own size already has the glass in it.
                                if not style.same then red,green,blue=graded(red,green,blue) end
                                if line then line[#line+1]=gap
                                else
                                    local corner=t<y1+radius or t+high>y2-radius
                                    if corner and not round then round="\\clip(4,"..path(0,0)..")" end
                                    line={string.format("{\\an7\\q2\\pos(%.1f,%d)\\bord0\\shad0\\blur%.1f%s\\p4}",
                                        left+(col-.15)*w,t,.15*min(w,h),corner and round or straight)}
                                end
                                line[#line+1]=string.format("{\\1c&H%02X%02X%02X&\\1a&H%02X&}%s",
                                    floor(blue*255+.5),floor(green*255+.5),floor(red*255+.5),floor((1-alpha)*255+.5),shape)
                            elseif line then parts[#parts+1]=table.concat(line); line=nil end
                        end
                        if line then parts[#parts+1]=table.concat(line) end
                    end
                end
            end
        end
        local text=table.concat(parts,"\n")
        if text=="" then drawn_for=nil end
        if text==(shown or "") then return end
        overlay=overlay or mp.create_osd_overlay("ass-events")
        overlay.res_x,overlay.res_y,overlay.data,overlay.z=d and d.w or 0,d and d.h or 0,text,options.link and options.link.layer() or 0
        shown=text
        if mp.command_native_async and overlay.id then
            mp.command_native_async({name="osd-overlay",id=overlay.id,format="ass-events",data=text,
                res_x=overlay.res_x,res_y=overlay.res_y,z=overlay.z},function() end)
        else overlay:update() end
    end

    -- Whether a patch is behind the panel or in its shadow.
    local function behind(cols,rows)
        local d=seen["osd-dimensions"]
        if type(d)~="table" then return function() return false end end
        local w,h=(d.w-(d.ml or 0)-(d.mr or 0))/cols,(d.h-(d.mt or 0)-(d.mb or 0))/rows
        return function(col,row)
            for _,area in pairs(areas) do
                local reach=2*area[5]
                if col*w<area[3]+reach and (col+1)*w>area[1]-reach and row*h<area[4]+reach and (row+1)*h>area[2]-reach then return true end
            end
            return false
        end
    end

    -- From what shows at the moment to the new patches. A new one is there at once, since the sign
    -- below it is as well. What is no longer covered fades away.
    local function turn_to(cells,cols,rows)
        local old=grid and grid.cols==cols and grid.rows==rows and grid.cells or {}
        local new={}
        for n,cell in pairs(old) do
            local r,g,b,a=mixed(cell)
            if a>.004 or cells[n] then new[n]={from={r,g,b,a},to=cells[n] or {r,g,b,0}} end
        end
        for n,to in pairs(cells) do
            if not new[n] then new[n]={from=to,to=to} end
        end
        grid,drawn_for={cols=cols,rows=rows,cells=new},nil
        if ticking then ticking:kill(); ticking=nil end
        blend=options.menu_animations~=false and next(new) and 0 or 1
        draw()
        if blend==1 then return end
        local began=mp.get_time()
        ticking=mp.add_periodic_timer(1/60,function()
            blend=min(1,(mp.get_time()-began)/FADE)
            if blend==1 then
                ticking:kill(); ticking=nil
                for n,cell in pairs(grid.cells) do if cell.to[4]==0 then grid.cells[n]=nil end end
            end
            draw()
        end)
    end
    local function clear()
        hit,fresh,redrawn,shifted,guessed=nil,false,false,false,false
        if grid and next(grid.cells) then turn_to({},grid.cols,grid.rows) end
    end

    -- The styles of the lines on the screen. Those that are put somewhere with a tag count as signs.
    local function lines()
        local list={}
        if seen.pictures then list["*"]="line" end
        for line in (seen["sub-text/ass-full"] or ""):gmatch("[^\r\n]+") do
            local name,text=line:match("^%a+:[^,]*,[^,]*,[^,]*,([^,]*),(.*)$")
            if name then
                local put=text:find("\\pos%(") or text:find("\\move%(") or text:find("\\p%d") or text:find("\\an[4-9]")
                list[put and name.."*" or name]=put and "sign" or "line"
            end
        end
        return list
    end
    -- Covers what a new line probably covers. Signs can be anywhere, other lines mostly where the last ones were.
    local function guess(announced)
        if not film_colours or guessed then return end
        local cols,rows=film_colours.cols,film_colours.rows
        local near,everywhere,places=behind(cols,rows),announced==true,{}
        for name,kind in pairs(lines()) do
            local habit=habits[name]
            if kind=="sign" and (not habit or habit.missed<2) then everywhere=true end
            if habit and habit.cols==cols then for n in pairs(habit.places) do places[n]=true end end
        end
        if not everywhere and not next(places) then return end
        local now=grid and grid.cols==cols and grid.cells or {}
        guessed=true
        turn_to(patches(function(col,row)
            local n=row*cols+col
            return places[n] or now[n] and now[n].to[4]>0 or everywhere and near(col,row)
        end))
    end
    local function learn(cells,cols,rows)
        local near,places=behind(cols,rows),{}
        for n in pairs(cells) do if near(n%cols,floor(n/cols)) then places[n]=true end end
        for name in pairs(lines()) do
            local habit=habits[name]
            if not habit or habit.cols~=cols then habit={cols=cols,places={},missed=0}; habits[name]=habit end
            if next(places) then habit.missed=0; if not name:find("%*$") or name=="*" then habit.places=places end
            else habit.missed=habit.missed+1 end
        end
    end

    local look
    local function later(seconds)
        if wait then wait:kill() end
        wait=mp.add_timeout(seconds,function() wait=nil; look() end)
    end
    look=function()
        if not on or seeking then return end
        local line=playing_line()
        if not line and expected then return end
        if not line then
            clear()
            if not (seen.styled or seen.pictures) then return end
        elseif fresh then guess() end
        if busy then return end
        local began=mp.get_time()
        -- mpv draws all subtitles once more for a look, which can hold up the panel. So it looks soon only for a
        -- new line, and seldom while the panel moves.
        local gap=line and fresh and (guessed and 0 or .5) or math.max(began-touched<.15 and 4 or shifted and 1 or 2,min(5,took*8))
        if not film_colours then gap=min(gap,.5) end
        local left=gap-(began-last)
        if left>0 then later(min(.25,left)); return end
        if wait then wait:kill(); wait=nil end
        local wanted=line and (fresh or redrawn or shifted or not hit) and {"video","subtitles"} or {"video"}
        busy,last=true,began
        if line then fresh,redrawn=false,false end
        local shots,missing={},#wanted
        -- Asked for together, both show the same frame.
        for i,flags in ipairs(wanted) do
            mp.command_native_async({name="screenshot-raw",flags=flags,format="bgr0"},function(ok,shot)
                shots[i]=ok and type(shot)=="table" and shot.data and shot or nil
                missing=missing-1
                if missing>0 then return end
                busy,took=false,mp.get_time()-began
                if not on or seeking then return end
                local good=shots[1] and shots[#wanted] and study(shots[1],shots[2])
                if not playing_line() then if not expected then clear() end
                elseif good and hit and not (fresh and #wanted==1) then
                    local cells,cols,rows=patches(beside_hit)
                    local now=grid and grid.cells or {}
                    -- After a guess it isn't known whether the sign moves.
                    shifted=guessed
                    for n in pairs(cells) do if not now[n] or now[n].to[4]==0 then shifted=true end end
                    if #wanted==2 then guessed=false; learn(cells,cols,rows) end
                    turn_to(cells,cols,rows)
                end
                if fresh then look()
                -- While it is paused nothing changes by itself.
                elseif shifted or seen.pause~=true then later(.1) end
            end)
        end
    end

    -- Shortly before a sign starts, everything behind the panel is covered in the colours it has then.
    local function plan()
        if alarm then alarm:kill(); alarm=nil end
        if expected then expected:kill(); expected=nil; if not playing_line() then clear() end end
        if not on or not ahead or seeking or seen.pause==true or seen["sub-visibility"]==false then return end
        local time,speed=mp.get_property_number("time-pos"),mp.get_property_number("speed") or 1
        local stretch=mp.get_property_number("sub-speed") or 1
        if not time or stretch<=0 then return end
        -- The time in the subtitle file, which runs slower or faster than the film when it was stretched.
        time=(time-(mp.get_property_number("sub-delay") or 0))/stretch
        local start,names=ahead.next(time+.05)
        if not start then return end
        local left=(start-time)*stretch/speed
        alarm=mp.add_timeout(math.max(0,left-AHEAD),function()
            alarm=nil
            local comes=false
            for name in pairs(names) do local habit=habits[name.."*"]; comes=comes or not habit or habit.missed<2 end
            -- Afterwards the next one. A sign that did not come gives the glass back.
            expected=mp.add_timeout(math.min(left,AHEAD)+.15,function() expected=nil; plan(); look() end)
            if not comes then return end
            mp.command_native_async({name="screenshot-raw",flags="video",format="bgr0"},function(ok,shot)
                if on and expected and not seeking and ok and type(shot)=="table" and shot.data and study(shot) then
                    guessed=false; guess(true)
                end
            end)
        end)
    end
    if mp.get_property_native then ahead=dofile((debug.getinfo(1,"S").source:sub(2):gsub("[^/\\]+$","ahead.lua")))(plan) end

    local watched={"sub-text/ass-full","sub-text","sub-start","sub-visibility","sid","current-tracks/sub/codec","pause","osd-dimensions",
        "speed","sub-delay","sub-speed"}
    local function changed(name,value)
        if name=="current-tracks/sub/codec" then
            seen.pictures=type(value)=="string" and (value:find("pgs") or value:find("dvd") or value:find("dvb") or value:find("xsub"))~=nil
            seen.styled=value=="ass"
            fresh,habits=true,{}
            if shaded~=(value~=nil) then shaded=value~=nil; if refresh and style.depth then refresh() end end
        else
            if name=="sub-text" and (value or "")~="" and value~=seen[name] then fresh=true end
            if name=="sid" or name=="sub-visibility" then fresh=true end
            if name=="sub-start" and value~=nil then
                -- A sign can begin anew with every frame, a subtitle that is a picture does not.
                redrawn=true
                if seen[name]==nil or seen.pictures then fresh=true end
            end
            seen[name]=value
        end
        if ahead and (name=="sid" or name=="current-tracks/sub/codec") then ahead.read(); plan()
        elseif ahead and (name=="pause" or name=="sub-visibility" or name=="speed" or name=="sub-delay" or name=="sub-speed") then plan() end
        if name=="osd-dimensions" then draw() elseif name~="sub-text/ass-full" then look() end
    end
    -- A sign stays covered until mpv is at the new place.
    local function seek() seeking=true; if alarm then alarm:kill(); alarm=nil end end
    local function seeked() seeking,fresh,guessed,last=false,true,false,-9
        if ahead then ahead.read(); plan() end
        look()
    end

    -- Where there is glass now, in pixels of the film area. Nil when there is none. Depth is that of the shadow in
    -- the frosted shader. True when the shadow is drawn here.
    function M.place(list,depth,light,same,twin)
        if not mp.command_native_async or not list or not next(list) then
            if not on then return end
            on,areas,grid,hit,shaded,seeking,film_colours,guessed=false,nil,nil,nil,false,false,nil,false
            if wait then wait:kill(); wait=nil end
            if alarm then alarm:kill(); alarm=nil end
            if expected then expected:kill(); expected=nil end
            if ticking then ticking:kill(); ticking=nil end
            mp.unobserve_property(changed)
            mp.unregister_event(seeked); mp.unregister_event(seek)
            draw()
            -- The pictures that were compared are large.
            if shown then mp.add_timeout(.5,function() if not on then collectgarbage() end end) end
            return
        end
        areas,touched=list,mp.get_time()
        style.frost,style.depth,style.light,style.same,style.twin=depth and true,depth or nil,light,same,twin or nil
        local now=twin and "twin,"..twin.saturation..","..twin.limit or tostring(depth and true)..","..tostring(light)
        local other=style.look~=now
        style.look=now
        if on then
            -- With the glass in the screenshot only another screenshot has the new look, once it has settled.
            if other and same and hit and playing_line() then redrawn,last=true,-9; later(.2) end
            draw()
            return shaded and depth
        end
        on,last,seen,fresh,took=true,-9,{},true,0
        -- Known before the panel shows, so that nothing has to change after that.
        shaded=options.pace~=nil and options.pace.get("current-tracks/sub/codec")~=nil
        seen["osd-dimensions"]=options.pace and options.pace.get("osd-dimensions") or nil
        for _,name in ipairs(watched) do mp.observe_property(name,"native",changed) end
        mp.register_event("playback-restart",seeked); mp.register_event("seek",seek)
        draw()
        return shaded and depth
    end
    return M
end
