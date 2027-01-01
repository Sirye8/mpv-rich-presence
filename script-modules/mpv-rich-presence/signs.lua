-- SPDX-License-Identifier: AGPL-3.0-or-later
-- mpv draws subtitles after the blur of the panel, so a line or a sign behind the panel would stay sharp.
-- Where there is one, soft patches in the colours of the picture are drawn over it, below the panel itself.
-- Everywhere else the blur stays as it is and keeps moving with the film.
return function(options)
    local M={}
    local has_ffi,ffi=pcall(require,"ffi")
    local assdraw=require "mp.assdraw"
    local floor,max,min=math.floor,math.max,math.min
    local ROWS,FINE=26,8 -- rows of patches in the height of the film, and looks per patch in each direction
    local ROUND,AGAIN,FADE=2,.5,.16
    local areas,on,style=nil,false,{}
    local seen={} -- what mpv says about the subtitles
    local grid -- cols, rows and one entry per patch that is or was covered
    local blend,ticking=1,nil
    local busy,ask_again,last,wait=false,false,-9,nil
    local overlay,shown

    local function playing_line()
        if seen["sub-visibility"]==false or not seen.sid or seen.sid=="no" then return false end
        -- Subtitles that are pictures have no text, and not every kind says when it starts.
        return (seen["sub-text"] or "")~="" or seen["sub-start"]~=nil or seen.pictures==true
    end

    -- Does to a colour what the frosted shader does after its blur.
    local function graded(r,g,b)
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

    -- Compares the picture with and without subtitles. Gives the patches to draw, by their number.
    local function covered(with,without,same)
        if with.w~=without.w or with.h~=without.h or with.w<64 or with.h<64 then return end
        local rows=ROWS
        local cols=max(4,floor(rows*with.w/with.h+.5))
        local a,b=ffi.cast("const uint8_t*",with.data),ffi.cast("const uint8_t*",without.data)
        local hit,any,mean={},false,{}
        for row=0,rows-1 do
            for col=0,cols-1 do
                local red,green,blue,differs=0,0,0,false
                for j=0,FINE-1 do
                    local y=floor((row+(j+.5)/FINE)*with.h/rows)
                    for i=0,FINE-1 do
                        local x=4*floor((col+(i+.5)/FINE)*with.w/cols)
                        local p,q=y*with.stride+x,y*without.stride+x
                        local b1,g1,r1=a[p],a[p+1],a[p+2]
                        blue,green,red=blue+b1,green+g1,red+r1
                        if math.abs(b1-b[q])+math.abs(g1-b[q+1])+math.abs(r1-b[q+2])>36 then differs=true end
                    end
                end
                local n=row*cols+col
                mean[n]={red,green,blue}
                if differs then hit[n],any=true,true end
            end
        end
        local cells={}
        if not any then return cells,cols,rows end
        local whole=FINE*FINE*255
        for row=0,rows-1 do
            for col=0,cols-1 do
                local touched,r,g,b2,total=false,0,0,0,0
                for y=max(0,row-1),min(rows-1,row+1) do
                    for x=max(0,col-1),min(cols-1,col+1) do
                        local n=y*cols+x
                        local weight=(x==col and 2 or 1)*(y==row and 2 or 1)
                        local one=mean[n]
                        r,g,b2,total=r+one[1]*weight,g+one[2]*weight,b2+one[3]*weight,total+weight
                        touched=touched or hit[n]
                    end
                end
                if touched then
                    r,g,b2=r/total/whole,g/total/whole,b2/total/whole
                    -- A screenshot of a film in its own size already has the glass in it.
                    if not same then r,g,b2=graded(r,g,b2) end
                    cells[row*cols+col]={r,g,b2,1}
                end
            end
        end
        return cells,cols,rows
    end

    local function mixed(cell)
        local from,to,k=cell.from,cell.to,blend
        return from[1]+(to[1]-from[1])*k,from[2]+(to[2]-from[2])*k,from[3]+(to[3]-from[3])*k,from[4]+(to[4]-from[4])*k
    end

    local function draw()
        local d=seen["osd-dimensions"]
        local parts={}
        if on and grid and next(grid.cells) and type(d)=="table" and (d.w or 0)>0 then
            local left,top=d.ml or 0,d.mt or 0
            local w,h=(d.w-left-(d.mr or 0))/grid.cols,(d.h-top-(d.mb or 0))/grid.rows
            for _,area in pairs(areas) do
                local x1,y1,x2,y2,radius,strength=area[1]+left,area[2]+top,area[3]+left,area[4]+top,area[5],area[6]
                local straight=string.format("\\clip(%d,%d,%d,%d)",floor(x1+.5),floor(y1+.5),floor(x2+.5),floor(y2+.5))
                local round
                for n,cell in pairs(grid.cells) do
                    local col,row=n%grid.cols,floor(n/grid.cols)
                    -- Patches reach into each other, so that no seams show.
                    local l,t=floor(left+(col-.3)*w+.5),floor(top+(row-.3)*h+.5)
                    local r,b=l+floor(1.6*w+.5),t+floor(1.6*h+.5)
                    if r>x1 and l<x2 and b>y1 and t<y2 then
                        local corner=(l<x1+radius or r>x2-radius) and (t<y1+radius or b>y2-radius)
                        if corner and not round then
                            local path=assdraw.ass_new()
                            path:round_rect_cw(x1,y1,x2,y2,radius)
                            round="\\clip(4,"..path.text..")"
                        end
                        local red,green,blue,alpha=mixed(cell)
                        alpha=alpha*strength
                        if alpha>.004 then
                            parts[#parts+1]=string.format("{\\an7\\pos(%d,%d)\\bord0\\shad0\\blur%.1f%s\\1c&H%02X%02X%02X&\\1a&H%02X&\\p1}m 0 0 l %d 0 %d %d 0 %d{\\p0}",
                                l,t,.28*min(w,h),corner and round or straight,floor(blue*255+.5),floor(green*255+.5),floor(red*255+.5),
                                floor((1-alpha)*255+.5),r-l,r-l,b-t,b-t)
                        end
                    end
                end
            end
        end
        local text=table.concat(parts,"\n")
        if text==(shown or "") then return end
        overlay=overlay or mp.create_osd_overlay("ass-events")
        overlay.res_x,overlay.res_y,overlay.data,overlay.z=d and d.w or 0,d and d.h or 0,text,options.link and options.link.layer() or 0
        shown=text
        if mp.command_native_async and overlay.id then
            mp.command_native_async({name="osd-overlay",id=overlay.id,format=text=="" and "none" or "ass-events",data=text,
                res_x=overlay.res_x,res_y=overlay.res_y,z=overlay.z},function() end)
        else overlay:update() end
    end

    -- From what shows at the moment to the new patches. What is no longer covered fades away.
    local function turn_to(cells,cols,rows)
        local old=grid and grid.cols==cols and grid.rows==rows and grid.cells or {}
        local new={}
        for n,cell in pairs(old) do
            local r,g,b,a=mixed(cell)
            if a>.004 or cells[n] then new[n]={from={r,g,b,a},to=cells[n] or {r,g,b,0}} end
        end
        for n,to in pairs(cells) do
            if not new[n] then new[n]={from={to[1],to[2],to[3],0},to=to} end
        end
        grid={cols=cols,rows=rows,cells=new}
        if not next(new) then draw(); return end
        if ticking then ticking:kill(); ticking=nil end
        if options.menu_animations==false then blend=1; draw(); return end
        blend=0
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
    local function clear() if grid and next(grid.cells) then turn_to({},grid.cols,grid.rows) end end

    local look
    local function later(seconds)
        if wait then wait:kill() end
        wait=mp.add_timeout(seconds,function() wait=nil; look() end)
    end
    look=function()
        if not on then return end
        if not playing_line() then clear(); return end
        if busy then ask_again=true; return end
        local began=mp.get_time()
        -- Signs that are drawn anew with every frame must not ask that often.
        if began-last<AGAIN then later(AGAIN-(began-last)); return end
        if wait then wait:kill(); wait=nil end
        busy,last,ask_again=true,began,false
        local shots,left={},2
        -- Asked for together, both show the same frame.
        for i,flags in ipairs({"subtitles","video"}) do
            mp.command_native_async({name="screenshot-raw",flags=flags,format="bgr0"},function(ok,shot)
                shots[i]=ok and type(shot)=="table" and shot.data and shot or nil
                left=left-1
                if left>0 then return end
                busy=false
                if not on then return end
                local moved,took=false,mp.get_time()-began
                if not playing_line() then clear(); return end
                if shots[1] and shots[2] then
                    local cells,cols,rows=covered(shots[1],shots[2],style.same)
                    if cells then
                        local now=grid and grid.cells or {}
                        for n in pairs(cells) do if not now[n] or now[n].to[4]==0 then moved=true end end
                        turn_to(cells,cols,rows)
                    end
                end
                -- A sign that moves is followed more closely, and a slow computer is asked less often.
                if ask_again then later(0)
                elseif seen.pause~=true then later(max(moved and AGAIN or ROUND,min(5,took*8))) end
            end)
        end
    end

    local watched={"sub-text","sub-start","sub-visibility","sid","current-tracks/sub/codec","pause","osd-dimensions"}
    local function changed(name,value)
        if name=="current-tracks/sub/codec" then
            seen.pictures=type(value)=="string" and (value:find("pgs") or value:find("dvd") or value:find("dvb") or value:find("xsub"))~=nil
        else seen[name]=value end
        if name=="osd-dimensions" then draw() else look() end
    end
    local function seeked() last=-9; look() end

    -- Where there is glass now, in pixels of the film area. Nil when there is none.
    function M.place(list,frost,light,same)
        if not has_ffi or not mp.command_native_async or not list or not next(list) then
            if not on then return end
            on,areas,grid=false,nil,nil
            if wait then wait:kill(); wait=nil end
            if ticking then ticking:kill(); ticking=nil end
            mp.unobserve_property(changed)
            mp.unregister_event(seeked)
            draw()
            -- The pictures that were compared are large.
            if shown then mp.add_timeout(.5,function() if not on then collectgarbage() end end) end
            return
        end
        areas,style.frost,style.light,style.same=list,frost,light,same
        if on then draw(); return end
        on,last,seen=true,-9,{}
        for _,name in ipairs(watched) do mp.observe_property(name,"native",changed) end
        mp.register_event("playback-restart",seeked)
    end
    return M
end
