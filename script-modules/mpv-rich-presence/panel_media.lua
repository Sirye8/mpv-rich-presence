-- SPDX-License-Identifier: AGPL-3.0-or-later
return function(options, modules, utils)
    local pace=options.pace
    local get=pace and pace.get or function(name) return mp.get_property_native(name) end
    local send=pace and pace.send or function(command,failed)
        if not mp.commandv(unpack(command)) and failed then failed() end
    end
    -- mpv names a shader's options after its file, without the extension.
    local shaders={blur={file=utils.join_path(modules,"panel-blur.glsl"),prefix="panel-blur/"},
        frost={file=utils.join_path(modules,"panel-frost.glsl"),prefix="panel-frost/"}}
    -- The panel, both prompts and a tooltip can be glass at the same time. They share the look, not the place.
    local shape={"left","top","right","bottom","radius","shadow"}
    local slots={panel="rp_",pill="rp2_",pick="rp3_",tip="rp4_"}
    local methods={classic=0,gaussian=1,box=2,["frosted-light"]=3}
    local active,geometry=nil,nil
    local areas,owners={},{}
    local function stop_blur()
        if not active then return end
        mp.commandv("change-list","glsl-shaders","remove",active.file)
        -- All of them at once: every change of this list makes mpv set up its picture again.
        local args=mp.get_property_native("glsl-shader-opts") or {}
        for name in pairs(args) do
            if name:sub(1,#active.prefix)==active.prefix then args[name]=nil end
        end
        mp.set_property_native("glsl-shader-opts",args)
        active,geometry=nil,nil
    end
    -- Blur needs mpv's gpu-next output. Without it a see-through theme has to be darker to stay readable.
    options.blur_works=function() return get("current-vo")=="gpu-next" end
    options.backdrop=function(bounds,radius,enabled,strength,method,shadow,slot,owner)
        slot=slot or "panel"
        local d=get("osd-dimensions") or {}
        local l,t,r,b=d.ml or 0,d.mt or 0,d.mr or 0,d.mb or 0
        if not bounds or not enabled or not options.blur_works() or not d.w or not d.h
            or bounds[3]<=l or bounds[4]<=t or bounds[1]>=d.w-r or bounds[2]>=d.h-b then
            -- A prompt that is still fading out must not take the glass from the one that replaced it.
            if owners[slot]==owner then areas[slot],owners[slot]=nil,nil end
        else
            owners[slot]=owner
            areas[slot]={bounds[1]-l,bounds[2]-t,bounds[3]-l,bounds[4]-t,radius,shadow or 1,strength=strength or 6,method=method}
        end
        local lead=areas.panel or areas.pill or areas.pick or areas.tip
        if not lead then stop_blur(); return end
        local shader=(lead.method=="frosted" or lead.method=="frosted-light") and shaders.frost or shaders.blur
        if active and active~=shader then stop_blur() end
        local values={rp_strength=lead.strength,rp_method=methods[lead.method] or 0}
        local key={lead.strength,values.rp_method}
        for name,prefix in pairs(slots) do
            for i,part in ipairs(shape) do
                local value=string.format("%.2f",areas[name] and areas[name][i] or 0)
                values[prefix..part]=value
                key[#key+1]=value
            end
        end
        key=table.concat(key,",")
        if geometry==key then return end
        if active then
            local list={}
            for name,value in pairs(values) do list[#list+1]=shader.prefix..name.."="..value end
            geometry=key
            send({"change-list","glsl-shader-opts","add",table.concat(list,",")},function() geometry=nil end)
            return
        end
        local args=mp.get_property_native("glsl-shader-opts") or {}
        for name,value in pairs(values) do args[shader.prefix..name]=tostring(value) end
        if not mp.set_property_native("glsl-shader-opts",args) then return end
        if mp.commandv("change-list","glsl-shaders","append",shader.file) then active=shader
        else
            for name in pairs(values) do mp.commandv("change-list","glsl-shader-opts","remove",shader.prefix..name) end
        end
        if active then geometry=key end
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
    local first_id,pool,keep=43,15,60
    local sizes={poster={160,240},film={160,240},square={192,192}}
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
                if asked~=url or colours[url]~=nil or covers[url] then return end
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
        for _,item in ipairs(wanted) do visible[item.url]=true end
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
    local displayed={}
    local function place_covers()
        for i=1,pool do
            local item=wanted[i]
            local cover=item and covers[item.url]
            local id=first_id+i-1
            if cover and cover.ready then
                -- Only the lines that are in view are shown.
                local above,below=item.above or 0,item.below or 0
                local lines=cover.size[2]
                local first=math.min(lines-1,math.floor(lines*above/item.h))
                local count=math.max(1,math.min(lines-first,math.ceil(lines*(item.h-above-below)/item.h)))
                local key=table.concat({cover.file,cover.used,item.x,item.y,item.w,item.h,above,below},":")
                if displayed[id]~=key then
                    displayed[id]=key
                    local command={"overlay-add",id,item.x,item.y+above,cover.file,first*cover.size[1]*4,"bgra",
                        cover.size[1],count,cover.size[1]*4,item.w,math.max(1,item.h-above-below)}
                    for i,value in ipairs(command) do command[i]=tostring(value) end
                    send(command,function() displayed[id]=nil end)
                end
            elseif displayed[id] then
                send({"overlay-remove",tostring(id)})
                displayed[id]=nil
            end
        end
    end
    local function load_covers()
        -- The plugin takes the newest request first, so the top of the page is asked for last.
        for i=#wanted,1,-1 do
            local url=wanted[i].url
            local cover=covers[url]
            if not cover or not cover.ready and mp.get_time()>=cover.retry then
                clock=clock+1
                local kind=wanted[i].kind or "poster"
                cover=cover or {file=cover_file(),size=sizes[kind],kind=kind}
                cover.used,cover.retry=clock,mp.get_time()+60
                covers[url]=cover
                request_image(cover.kind,cover.file,url,function(colour) cover.ready=true; keep_colour(url,colour); place_covers() end)
            end
        end
    end
    local lists={}
    options.covers={show=function(list,owner)
        lists[owner or "panel"]=list
        wanted={}
        -- The prompt is on top, so its covers come first.
        local all={}
        for _,item in ipairs(lists.pick or {}) do all[#all+1]=item end
        for name,items in pairs(lists) do
            if name~="pick" then for _,item in ipairs(items) do all[#all+1]=item end end
        end
        for _,item in ipairs(all) do
            if #wanted<pool and type(item.url)=="string" and (item.url:match("^https://s4%.anilist%.co/")
                or (item.kind=="film" or item.kind=="square") and public(item.url)
                or item.url:match("^https://cdn%.myanimelist%.net/") or item.url:match("^https://api%-cdn%.myanimelist%.net/")) then
                wanted[#wanted+1]=item
            end
        end
        place_covers()
        load_covers()
    end}
    mp.register_event("shutdown",function()
        wanted={}
        place_covers()
        for _,cover in pairs(covers) do
            os.remove(cover.file)
        end
        if colour_file then os.remove(colour_file) end
        for _,s in ipairs(slots) do
            s.remove()
            os.remove(s.file)
        end
        stop_blur()
    end)
end
