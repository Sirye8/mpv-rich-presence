-- SPDX-License-Identifier: AGPL-3.0-or-later
return function(options, modules, utils)
    local pace=options.pace
    local get=pace and pace.get or function(name) return mp.get_property_native(name) end
    local send=pace and pace.send or function(command,failed,done)
        if not mp.commandv(unpack(command)) and failed then failed() end
        if done then done() end
    end
    -- mpv names a shader's options after its file, without the extension.
    local shaders={blur={file=utils.join_path(modules,"panel-blur.glsl"),prefix="panel-blur/"},
        frost={file=utils.join_path(modules,"panel-frost.glsl"),prefix="panel-frost/"},
        glass={file=utils.join_path(modules,"panel-glass.glsl"),prefix="panel-glass/"}}
    -- The panel, both prompts and a tooltip can be glass at the same time. They share the look, not the place.
    local shape={"left","top","right","bottom","radius","shadow"}
    local slots={panel="rp_",pill="rp2_",pick="rp3_",tip="rp4_"}
    local methods={classic=0,gaussian=1,box=2,["frosted-light"]=3}
    local active,geometry,waiting_glass=nil,nil,nil
    local refresh
    local live=dofile(utils.join_path(modules,"live.lua"))(options)
    -- Whether mpv draws subtitles or signs at the moment.
    local function lines() return get("sub-visibility")~=false and (get("current-tracks/sub/codec") or get("current-tracks/sub2/codec"))~=nil end
    local areas,owners={},{}
    -- Plain text may stand on the black bars, where there is no picture to lay it into. Moved into the film it would jump
    -- each time something opens, so it stays where it is.
    local styled={ass=true,hdmv_pgs_subtitle=true,dvd_subtitle=true,dvb_subtitle=true,xsub=true}
    local function beside_film()
        local d=get("osd-dimensions") or {}
        if (d.mt or 0)<=1 and (d.mb or 0)<=1 or live.blending()~="no" then return false end
        for _,track in ipairs({"sub","sub2"}) do
            local codec=get("current-tracks/"..track.."/codec")
            if codec and not styled[codec] then return true end
        end
        return false
    end
    local function below() return live.possible() and not beside_film() end
    local function forget_options()
        if active then return end
        local args,found=mp.get_property_native("glsl-shader-opts") or {},nil
        for name in pairs(args) do
            for _,shader in pairs(shaders) do
                if name:sub(1,#shader.prefix)==shader.prefix then args[name],found=nil,true end
            end
        end
        -- All of them at once: every change of this list makes mpv set up its picture again.
        if found then mp.set_property_native("glsl-shader-opts",args) end
    end
    local function stop_blur(now)
        if not active then return end
        send({"change-list","glsl-shaders","remove",active.file})
        active,geometry,waiting_glass=nil,nil,nil
        if now then forget_options() else mp.add_timeout(.5,forget_options) end
    end
    -- The shader leaves a picture of this size alone, because that is a screenshot. When the window shows the film
    -- at that very size they can't be told apart, so then the size is only given while a screenshot is taken.
    local aside=false
    local function film()
        local size,d=get("video-out-params") or get("video-params"),get("osd-dimensions")
        if type(size)~="table" or type(d)~="table" or not size.dw or not size.dh or not d.w then return 0,0,false end
        local w,h=size.dw,size.dh
        if (tonumber(size.rotate) or 0)%180==90 then w,h=h,w end
        local same=math.abs(d.w-(d.ml or 0)-(d.mr or 0)-w)<1 and math.abs(d.h-(d.mt or 0)-(d.mb or 0)-h)<1
        if same and not aside then return 0,0,true end
        return w,h,same
    end
    local function send_film()
        if not active then return end
        local w,h=film()
        send({"change-list","glsl-shader-opts","add",active.prefix.."rp_film_w="..w..","..active.prefix.."rp_film_h="..h})
        geometry=nil
    end
    -- The keys that take a screenshot, each with what it did plus the glass out of the way.
    -- One that takes the window as it is keeps the glass.
    options.screenshot_keys=function()
        local top,found={},{}
        for _,bound in ipairs(mp.get_property_native("input-bindings") or {}) do
            local before=top[bound.key]
            if (bound.priority or 0)>=0 and (not before or bound.priority>before.priority) then top[bound.key]=bound end
        end
        for key,bound in pairs(top) do
            local command=bound.cmd or ""
            if command:find("%f[%w]screenshot%f[^%w]") and not command:find("window",1,true) and not command:find("each-frame",1,true) then
                found[key]=function()
                    local _,_,same=film()
                    if not active or not same or aside then mp.command(command); return end
                    aside=true
                    send_film()
                    -- The glass is gone with the next picture on the screen. The screenshot is then taken on another
                    -- thread of mpv, and mpv-aura-osd waits a little first. The log of mpv says when it is done.
                    local limit
                    local function told(event)
                        local text=event and event.text or ""
                        if event and not text:match("^Screenshot: ") and not text:match("^Error writing screenshot") then return end
                        if not aside then return end
                        aside=false
                        limit:kill()
                        mp.unregister_event(told)
                        mp.enable_messages("no")
                        send_film()
                    end
                    mp.register_event("log-message",told)
                    mp.enable_messages("info")
                    limit=mp.add_timeout(2,function() told() end)
                    mp.add_timeout(.07,function() mp.command(command) end)
                end
            end
        end
        return found
    end
    -- Blur needs mpv's gpu-next output. Without it a see-through theme has to be darker to stay readable.
    -- Without a picture, as in a song or with no file open, mpv runs no shaders either.
    -- From one film to the next there is no picture for a moment. The glass waits for it, so that an open panel
    -- doesn't change twice.
    local picture,gone
    options.blur_works=function()
        -- Lines that can't go below the glass need a dense ground, or they would mix with the words of the panel.
        if lines() and not below() then return false end
        if picture==nil then return get("current-vo")=="gpu-next" and type(get("current-tracks/video"))=="table" end
        return picture and get("current-vo")=="gpu-next"
    end
    local function drawn_again() if options.redraw then options.redraw() end end
    for _,name in ipairs({"sub-visibility","current-tracks/sub/codec","current-tracks/sub2/codec"}) do
        mp.observe_property(name,"native",function(_,now)
            if pace then pace.set(name,now) end
            if next(areas) then refresh(); if not below() then drawn_again() end end
        end)
    end
    mp.observe_property("current-tracks/video","native",function(_,now)
        if pace then pace.set("current-tracks/video",now) end
        if gone then gone:kill(); gone=nil end
        local has=type(now)=="table"
        if has==picture then return end
        if has then picture=true; drawn_again()
        elseif picture==nil then picture=false
        else gone=mp.add_timeout(1,function() gone=nil; picture=false; drawn_again() end) end
    end)
    -- A profile for the next film, or a key, can set the whole list of shaders and leave out the glass. Commands run in
    -- order, so by the time mpv answers, the glass is in the list if it was only on its way.
    local missing
    mp.observe_property("glsl-shaders","native",function(_,now)
        if pace then pace.set("glsl-shaders",now) end
        if not active or missing then return end
        local function there(list) for _,file in ipairs(list or {}) do if file==active.file then return true end end end
        if there(now) then return end
        missing=mp.add_timeout(.02,function()
            missing=nil
            if active and not there(mp.get_property_native("glsl-shaders")) then
                send({"change-list","glsl-shaders","append",active.file},function() active,geometry=nil,nil end)
            end
        end)
    end)
    -- The glass has to change in the same frame as what is drawn on it, so it is only sent together with that.
    -- True when there was something to send.
    options.glass=function(done)
        local go=waiting_glass
        waiting_glass=nil
        if go then go(done) end
        return go~=nil
    end
    options.backdrop=function(bounds,radius,enabled,strength,method,shadow,slot,owner,depth)
        slot=slot or "panel"
        local d=get("osd-dimensions") or {}
        local l,t,r,b=d.ml or 0,d.mt or 0,d.mr or 0,d.mb or 0
        if not bounds or not enabled or not options.blur_works() or not d.w or not d.h
            or bounds[3]<=l or bounds[4]<=t or bounds[1]>=d.w-r or bounds[2]>=d.h-b then
            -- A prompt that is still fading out must not take the glass from the one that replaced it.
            if owners[slot]==owner then areas[slot],owners[slot]=nil,nil end
        else
            owners[slot]=owner
            areas[slot]={bounds[1]-l,bounds[2]-t,bounds[3]-l,bounds[4]-t,radius,shadow or 1,strength=strength or 6,method=method,depth=depth or 1}
        end
        refresh()
    end
    refresh=function()
        local lead=areas.panel or areas.pill or areas.pick or areas.tip
        live.show(lead and lines() and below())
        if not lead then stop_blur(); return end
        local shader=(lead.method=="frosted" or lead.method=="frosted-light") and shaders.frost
            or lead.method=="aura" and shaders.glass or shaders.blur
        if active and active~=shader then stop_blur() end
        local g=shader==shaders.glass and lead.strength
        local values=g and {rp_scale=g.scale,rp_blur=g.blur,rp_sat=g.saturation,rp_limit=g.limit,rp_bend=g.bend,rp_fringe=g.fringe,rp_depth=g.shadow,rp_soft=g.soft}
            or {rp_strength=lead.strength,rp_method=methods[lead.method] or 0,rp_depth=lead.depth}
        values.rp_film_w,values.rp_film_h=film()
        local key=g and {"glass",g.scale,g.blur,g.saturation,g.limit,g.bend,g.fringe,g.shadow,g.soft,values.rp_film_w,values.rp_film_h}
            or {lead.strength,values.rp_method,values.rp_depth,values.rp_film_w,values.rp_film_h}
        for name,prefix in pairs(slots) do
            for i,part in ipairs(shape) do
                local value=string.format("%.2f",areas[name] and areas[name][i] or 0)
                values[prefix..part]=value
                key[#key+1]=value
            end
        end
        key=table.concat(key,",")
        if geometry==key then return end
        local list={}
        for name,value in pairs(values) do list[#list+1]=shader.prefix..name.."="..value end
        geometry=key
        if not waiting_glass then mp.add_timeout(0,function() options.glass() end) end
        waiting_glass=function(done)
            send({"change-list","glsl-shader-opts","add",table.concat(list,",")},function() geometry=nil end,done)
            if not active then
                active=shader
                send({"change-list","glsl-shaders","append",shader.file},function() active,geometry=nil,nil end)
            end
        end
    end

    if pace and options.panel_blur~=false then
        -- Every place in the shader is empty by default, so nothing shows.
        pace.rehearse=function()
            if active or not options.blur_works() then return false end
            active=options.link and options.link.present() and shaders.glass or shaders.frost
            send({"change-list","glsl-shaders","append",active.file},function() active=nil end)
            mp.add_timeout(.3,function() if not next(areas) then stop_blur() end end)
            return true
        end
    end

    -- The plugin downloads and decodes images on its own threads, writes the pixels to the file and says when.
    local waiting={}
    local function request_image(mode,file,url,ready)
        waiting[file]={url=url,ready=ready}
        mp.commandv("script-message-to","rich_presence","image",mp.get_script_name(),mode,file,url)
    end
    mp.register_script_message("panel-image",function(url,file,result,colour)
        local request=waiting[file]
        if not request or request.url~=url then return end
        waiting[file]=nil
        if result=="yes" then request.ready(colour)
        else mp.msg.verbose("Could not load a panel image. The panel can retry in 60 seconds.") end
    end)

    -- One overlay slot per image. Each URL is loaded once and redrawn when it moves.
    local slots={}
    local function image_slot(id,mode,decode,allowed)
        -- Windows keeps these in the per-user TEMP folder. Elsewhere /tmp is shared, so a guessable
        -- name could be a link planted by another user; os.tmpname makes a new private file there.
        local windows=package.config:sub(1,1)=="\\"
        local s={file=windows and utils.join_path(os.getenv("TEMP") or ".",
            "mpv-rich-presence-"..mode.."-"..mp.get_property("pid")..".bgra") or os.tmpname()}
        slots[#slots+1]=s
        local function remove()
            if s.displayed then send({"overlay-remove",tostring(id)}); s.displayed=nil end
        end
        s.remove=remove
        local function show()
            if not s.rect or not s.pixels then return end
            local key=table.concat(s.rect,":")
            if s.displayed==key then return end
            local x,y,size=s.rect[1],s.rect[2],s.rect[3]
            s.displayed=key
            send({"overlay-add",tostring(id),tostring(x),tostring(y),s.file,"0","bgra",tostring(decode),tostring(decode),
                tostring(decode*4),tostring(size),tostring(size)},function() s.displayed=nil end)
        end
        local function load(url,x,y,size)
            if type(url)~="string" or not allowed(url) or not x then
                s.rect=nil
                remove()
                return
            end
            s.rect={x,y,size}
            if url==s.url and (s.pixels or mp.get_time()<s.retry) then
                show()
                return
            end
            remove()
            s.url,s.pixels,s.retry=url,nil,mp.get_time()+60
            request_image(mode,s.file,url,function() s.pixels=true; show() end)
        end
        return load,function(url) return url==s.url and s.pixels==true end
    end

    options.avatar=image_slot(58,"avatar",64,function(url)
        return url:match("^https://s4%.anilist%.co/") or url:match("^https://lastfm%-img%.freetls%.fastly%.net/")
    end)
    local public=function(url) return url:match("^https://[%w%.%-]+/") ~= nil end
    local large,large_ready=image_slot(59,"cover",128,public)
    local small,small_ready=image_slot(60,"badge",64,public)
    options.card_images={large_ready=large_ready,small_ready=small_ready,
        show=function(large_url,x,y,size,small_url,bx,by,bsize)
            large(large_url,x,y,size)
            small(small_url,bx,by,bsize)
        end}

    -- Anime covers in My list. A cover is decoded once and kept while the panel shows other parts of the list.
    -- Overlay ids 43 to 57 are free in mpv's own scripts and in thumbfast.
    local first_id,pool,keep=43,15,90
    local ahead=48 -- how many covers of a page are loaded, the visible ones first
    local sizes={poster={160,240},film={160,240},square={192,192},
        ["poster-small"]={80,120},["film-small"]={80,120},["square-small"]={96,96}}
    local covers,wanted,clock={},{},0
    -- The colour of a cover, for the accent. False means the cover has none, such as a black and white one.
    local colours,colour_count,colour_file,asked,again,last={},0,nil,nil,0,nil
    local function keep_colour(url,colour)
        if type(colour)~="string" then return end
        if colours[url]==nil then
            if colour_count>=200 then colours,colour_count={},0 end
            colour_count=colour_count+1
        end
        colours[url]=colour:match("^%x%x%x%x%x%x$") or false
        if url==asked and options.redraw then options.redraw() end
    end
    -- Until the colour of a new cover is known, the last one stays.
    options.cover_colour=function(url)
        if type(url)~="string" or not public(url) then asked,last=nil,nil; return end
        if colours[url]~=nil then asked,last=url,colours[url] or nil; return last end
        if asked~=url or mp.get_time()>=again then
            asked,again=url,mp.get_time()+60
            -- The panel usually shows this cover as well, and then it is loaded only once.
            mp.add_timeout(.3,function()
                if asked~=url or colours[url]~=nil or covers[url] or covers[url.."#small"] then return end
                colour_file=colour_file or package.config:sub(1,1)=="\\" and utils.join_path(os.getenv("TEMP") or ".",
                    "mpv-rich-presence-colour-"..mp.get_property("pid")..".bgra") or os.tmpname()
                request_image("film",colour_file,url,function(colour) keep_colour(url,colour) end)
            end)
        end
        return last
    end
    local function cover_file()
        -- The file of the oldest cover that is off screen is used again once enough are kept.
        local count,oldest=0,nil
        local visible={}
        for _,item in ipairs(wanted) do visible[item.id]=true end
        for url,cover in pairs(covers) do
            count=count+1
            if not visible[url] and (not oldest or cover.used<covers[oldest].used) then oldest=url end
        end
        if count>=keep and oldest then
            local file=covers[oldest].file
            covers[oldest]=nil
            return file
        end
        return package.config:sub(1,1)=="\\" and utils.join_path(os.getenv("TEMP") or ".",
            "mpv-rich-presence-list-"..mp.get_property("pid").."-"..(count+1)..".bgra") or os.tmpname()
    end
    -- mpv copies every picture again when one of them moves, which is too slow for a page of covers.
    -- So covers of the same size are joined into one picture, and scrolling shows another part of it.
    local sheets,free,later={},{},nil
    local function cover_data(cover)
        if not cover.data then
            local file=io.open(cover.file,"rb")
            cover.data=file and file:read("*a") or ""
            if file then file:close() end
        end
        return #cover.data==cover.size[1]*cover.size[2]*4 and cover.data
    end
    local function place_key(item) return item.url.."@"..item.x..","..item.y end
    local function join(sheet,items)
        local size=sizes[items[1].mode]
        local wide,tall=size[1],size[2]
        local to_x,to_y=wide/items[1].w,tall/items[1].h
        table.sort(items,function(a,b) if a.y~=b.y then return a.y<b.y end return a.x<b.x end)
        local left,top,right=math.huge,items[1].y,0
        for _,item in ipairs(items) do left,right=math.min(left,item.x),math.max(right,item.x) end
        -- Rows of a multiple of 256 bytes are copied to the graphics card much faster.
        local width=math.ceil((math.floor((right-left)*to_x+.5)+wide)/64)*64
        local parts,line,out={},0,{}
        local i=1
        while i<=#items do
            local row={}
            local y=items[i].y
            while items[i] and items[i].y==y do row[#row+1]=items[i]; i=i+1 end
            local start=math.floor((y-top)*to_y+.5)
            if start>=line then
                if start>line then out[#out+1]=("\0"):rep((start-line)*width*4) end
                local pixels,gaps,at={},{},0
                for n,item in ipairs(row) do
                    local x=math.floor((item.x-left)*to_x+.5)
                    pixels[n]=cover_data(covers[item.id])
                    gaps[n]=("\0"):rep(math.max(0,x-at)*4)
                    at=x+wide
                    parts[place_key(item)]=item
                end
                local rest=("\0"):rep(math.max(0,width-at)*4)
                for n=1,#row do if not pixels[n] then pixels[n]=("\0"):rep(wide*tall*4) end end
                if #row==1 and gaps[1]=="" and rest=="" then out[#out+1]=pixels[1]
                else
                    for l=0,tall-1 do
                        for n=1,#row do out[#out+1]=gaps[n]; out[#out+1]=pixels[n]:sub(l*wide*4+1,(l+1)*wide*4) end
                        out[#out+1]=rest
                    end
                end
                line=start+tall
            end
        end
        -- mpv may still have to read the last file, so they take turns.
        local name=table.remove(sheet.files,1) or table.remove(free) or package.config:sub(1,1)=="\\"
            and utils.join_path(os.getenv("TEMP") or ".","mpv-rich-presence-page-"..mp.get_property("pid").."-"..tostring(sheet):match("%w+$").."-"..clock..".bgra")
            or os.tmpname()
        if sheet.file then sheet.files[#sheet.files+1]=sheet.file end
        clock=clock+1
        local file=io.open(name,"wb")
        local written=file and file:write(table.concat(out))
        if file then file:close() end
        if not written then free[#free+1]=name; return end
        sheet.file,sheet.parts,sheet.x,sheet.y=name,parts,left,top
        sheet.width,sheet.lines,sheet.to_x,sheet.to_y=width,line,to_x,to_y
        sheet.version=clock
        sheet.built=mp.get_time()
    end
    local place_covers
    local function wait_to_place(seconds)
        if not later then later=mp.add_timeout(seconds,function() later=nil; place_covers() end) end
    end
    function place_covers()
        local groups,order={},{}
        for _,item in ipairs(wanted) do
            local key=table.concat({item.owner,item.mode,item.w,item.h},":")
            if not groups[key] then groups[key]={}; order[#order+1]=key end
            table.insert(groups[key],item)
        end
        for key,sheet in pairs(sheets) do
            if not groups[key] then
                if sheet.shown then send({"overlay-remove",tostring(sheet.id)}) end
                for _,name in ipairs(sheet.files) do free[#free+1]=name end
                if sheet.file then free[#free+1]=sheet.file end
                sheets[key]=nil
            end
        end
        for _,key in ipairs(order) do
            local group,sheet=groups[key],sheets[key]
            if not sheet then
                local used={}
                for _,other in pairs(sheets) do used[other.id]=true end
                for id=first_id,first_id+pool-1 do if not used[id] then sheet={id=id,files={},parts={}} break end end
                if not sheet then break end
                sheets[key]=sheet
            end
            local first=group[1]
            local ready,here,missing,soon,now={},{},nil,nil,nil
            for _,item in ipairs(group) do
                local name=place_key(item)
                here[name]=true
                if covers[item.id] and covers[item.id].ready then
                    ready[#ready+1]=item
                    if not sheet.parts[name] then if item.away then missing=true else soon=true end end
                end
            end
            local function screen(y) return (y+first.move_y)*first.scale end
            -- Something that is not there anymore has to go at once, unless it is out of view anyway.
            for name,item in pairs(sheet.parts) do
                if not here[name] and (not first.clip or screen(item.y+item.h)>first.clip.top and screen(item.y)<first.clip.bottom) then now=true end
            end
            if #ready==0 then
                if sheet.shown then send({"overlay-remove",tostring(sheet.id)}); sheet.shown=nil end
                sheet.parts={}
            else
                -- Covers that arrive one after the other are added a few at a time.
                local wait=(soon and .05 or .15)-(mp.get_time()-(sheet.built or -1))
                if now or (soon or missing) and wait<=0 then join(sheet,ready)
                elseif soon or missing then wait_to_place(wait) end
            end
            if #ready>0 and sheet.file then
                local x,y=math.floor((sheet.x+first.move_x)*first.scale),math.floor(screen(sheet.y))
                local w=math.max(1,math.floor(sheet.width/sheet.to_x*first.scale))
                local h=math.max(1,math.floor(sheet.lines/sheet.to_y*first.scale))
                local top,bottom=y,y+h
                if first.clip then top,bottom=math.max(top,first.clip.top),math.min(bottom,first.clip.bottom) end
                local start=math.max(0,math.min(sheet.lines-1,math.floor((top-y)*sheet.lines/h+.5)))
                local count=math.max(1,math.min(sheet.lines-start,math.floor((bottom-top)*sheet.lines/h+.5)))
                local state=table.concat({sheet.version,x,top,w,bottom,start,count},":")
                if bottom-top<1 then
                    if sheet.shown then send({"overlay-remove",tostring(sheet.id)}); sheet.shown=nil end
                elseif sheet.shown~=state then
                    sheet.shown=state
                    local command={"overlay-add",sheet.id,x,top,sheet.file,start*sheet.width*4,"bgra",sheet.width,count,sheet.width*4,w,bottom-top}
                    for i,value in ipairs(command) do command[i]=tostring(value) end
                    send(command,function() sheet.shown=nil end)
                end
            end
        end
    end
    local function load_covers()
        -- The plugin takes the newest request first, so the top of the page is asked for last.
        for i=#wanted,1,-1 do
            local url,id=wanted[i].url,wanted[i].id
            local cover=covers[id]
            if not cover or not cover.ready and mp.get_time()>=cover.retry then
                clock=clock+1
                local kind=wanted[i].mode
                cover=cover or {file=cover_file(),size=sizes[kind],kind=kind}
                cover.used,cover.retry=clock,mp.get_time()+60
                covers[id]=cover
                request_image(cover.kind,cover.file,url,function(colour) cover.ready,cover.data=true,nil; keep_colour(url,colour); place_covers() end)
            end
        end
    end
    local lists={}
    options.covers={show=function(list,owner)
        owner=owner or "panel"
        for _,item in ipairs(list) do item.owner=owner end
        lists[owner]=list
        wanted={}
        -- The prompt is on top, so its covers come first.
        local all={}
        for _,item in ipairs(lists.pick or {}) do all[#all+1]=item end
        for name,items in pairs(lists) do
            if name~="pick" then for _,item in ipairs(items) do all[#all+1]=item end end
        end
        -- What is on screen comes before what may be scrolled to, and that the nearest first.
        for i,item in ipairs(all) do item.order=i end
        table.sort(all,function(a,b)
            if (a.away or 0)~=(b.away or 0) then return (a.away or 0)<(b.away or 0) end
            return a.order<b.order
        end)
        for _,item in ipairs(all) do
            if #wanted<ahead and type(item.url)=="string" and (item.url:match("^https://s4%.anilist%.co/")
                or (item.kind=="film" or item.kind=="square") and public(item.url)
                or item.url:match("^https://cdn%.myanimelist%.net/") or item.url:match("^https://api%-cdn%.myanimelist%.net/")) then
                -- Small ones are a quarter of the work to move.
                item.mode=(item.kind or "poster")..(item.w*(item.zoom or item.scale)<=80 and "-small" or "")
                item.id=item.url..(item.mode:find("small",1,true) and "#small" or "")
                wanted[#wanted+1]=item
            end
        end
        place_covers()
        load_covers()
        -- The pixels are only kept in memory for what is on the page.
        local near={}
        for _,item in ipairs(wanted) do near[item.id]=true end
        for id,cover in pairs(covers) do if not near[id] then cover.data=nil end end
    end}
    mp.register_event("shutdown",function()
        wanted={}
        place_covers()
        for _,cover in pairs(covers) do
            os.remove(cover.file)
        end
        for _,name in ipairs(free) do os.remove(name) end
        if colour_file then os.remove(colour_file) end
        for _,s in ipairs(slots) do
            s.remove()
            os.remove(s.file)
        end
        stop_blur(true)
    end)
end
