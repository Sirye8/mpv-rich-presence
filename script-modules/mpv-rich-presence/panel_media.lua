-- SPDX-License-Identifier: AGPL-3.0-or-later
return function(options, modules, interpreter, utils)
    local shader=utils.join_path(modules,"panel-blur.glsl")
    local parameters={"rp_left","rp_top","rp_right","rp_bottom","rp_radius","rp_strength","rp_method"}
    local methods={classic=0,gaussian=1,box=2}
    local active,geometry=false,nil
    local function stop_blur()
        if not active then return end
        active,geometry=false,nil
        mp.commandv("change-list","glsl-shaders","remove",shader)
        for _,key in ipairs(parameters) do
            mp.commandv("change-list","glsl-shader-opts","remove","panel-blur/"..key)
        end
    end
    options.backdrop=function(bounds,radius,enabled,strength,method)
        if not bounds or not enabled or mp.get_property("current-vo")~="gpu-next" then
            stop_blur()
            return
        end
        local d=mp.get_property_native("osd-dimensions") or {}
        if not d.w or not d.h then stop_blur(); return end
        local l,t,r,b=d.ml or 0,d.mt or 0,d.mr or 0,d.mb or 0
        if bounds[3]<=l or bounds[4]<=t or bounds[1]>=d.w-r or bounds[2]>=d.h-b then
            stop_blur()
            return
        end
        local values={bounds[1]-l,bounds[2]-t,bounds[3]-l,bounds[4]-t,radius,strength or 6,methods[method] or 0}
        local key=table.concat(values,",")
        if geometry==key then return end
        local args=mp.get_property_native("glsl-shader-opts") or {}
        for i,name in ipairs(parameters) do
            args["panel-blur/"..name]=string.format("%.2f",values[i])
        end
        if not mp.set_property_native("glsl-shader-opts",args) then return end
        if not active then
            active=not not mp.commandv("change-list","glsl-shaders","append",shader)
            if not active then
                for _,name in ipairs(parameters) do
                    mp.commandv("change-list","glsl-shader-opts","remove","panel-blur/"..name)
                end
            end
        end
        if active then geometry=key end
    end

    -- One overlay slot per image. Each decodes its URL once through avatar.py and is redrawn when it moves.
    local slots={}
    local function image_slot(id,mode,decode,allowed)
        -- Windows keeps these in the per-user TEMP folder. Elsewhere /tmp is shared, so a guessable
        -- name could be a link planted by another user; os.tmpname makes a new private file there.
        local windows=package.config:sub(1,1)=="\\"
        local s={file=windows and utils.join_path(os.getenv("TEMP") or ".",
            "mpv-rich-presence-"..mode.."-"..mp.get_property("pid")..".bgra") or os.tmpname()}
        slots[#slots+1]=s
        local function remove()
            if s.displayed then mp.commandv("overlay-remove",id); s.displayed=nil end
        end
        s.remove=remove
        local function show()
            if not s.rect or not s.pixels then return end
            local key=table.concat(s.rect,":")
            if s.displayed==key then return end
            local x,y,size=s.rect[1],s.rect[2],s.rect[3]
            if mp.commandv("overlay-add",id,x,y,s.file,0,"bgra",decode,decode,decode*4,size,size) then
                s.displayed=key
            end
        end
        local function load(url,x,y,size)
            if type(url)~="string" or not allowed(url) or not x then
                s.rect=nil
                remove()
                return
            end
            s.rect={x,y,size}
            if url==s.url and (s.pixels or s.job or mp.get_time()<(s.retry or 0)) then
                show()
                return
            end
            if s.job then mp.abort_async_command(s.job) end
            remove()
            s.url,s.pixels=url,nil
            s.job=mp.command_native_async({name="subprocess",args={interpreter,"-I",
                utils.join_path(modules,"avatar.py"),url,mp.get_property("pid"),mode},
                playback_only=false,capture_stdout=true,capture_stderr=true},function(_,result)
                if s.url~=url then return end
                s.job=nil
                s.retry=mp.get_time()+60
                if not result or result.status~=0 or #(result.stdout or "")~=decode*decode*4 then
                    mp.msg.verbose("Could not load a panel image. The panel can retry in 60 seconds.")
                    return
                end
                local file=io.open(s.file,"wb")
                if not file then return end
                local written=file:write(result.stdout)
                file:close()
                if written then s.pixels=true; show() end
            end)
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
    -- Starting a decoder takes longer than an image does, so each one gets a few covers.
    local batch,at_once,width,height=4,3,160,240
    local covers,wanted,loading,clock={},{},0,0
    local function cover_file()
        -- The file of the oldest cover that is off screen is used again once enough are kept.
        local count,oldest=0,nil
        local visible={}
        for _,item in ipairs(wanted) do visible[item.url]=true end
        for url,cover in pairs(covers) do
            count=count+1
            if not visible[url] and not cover.job and (not oldest or cover.used<covers[oldest].used) then oldest=url end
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
                local key=table.concat({cover.file,cover.used,item.x,item.y,item.w,item.h},":")
                if displayed[id]~=key and mp.commandv("overlay-add",id,item.x,item.y,cover.file,0,"bgra",
                    width,height,width*4,item.w,item.h) then displayed[id]=key end
            elseif displayed[id] then
                mp.commandv("overlay-remove",id)
                displayed[id]=nil
            end
        end
    end
    local load_covers
    local function save_covers(chosen,output)
        local at,size=1,width*height*4
        for _,cover in ipairs(chosen) do
            cover.job=nil
            if output:sub(at,at)=="1" and #output>=at+size then
                local file=io.open(cover.file,"wb")
                if file then cover.ready=not not file:write(output:sub(at+1,at+size)); file:close() end
                at=at+size
            end
            at=at+1
        end
    end
    function load_covers()
        while loading<at_once do
            local chosen,args={},{interpreter,"-I",utils.join_path(modules,"avatar.py"),"covers",mp.get_property("pid")}
            for _,item in ipairs(wanted) do
                local cover=covers[item.url]
                if #chosen<batch and (not cover or (not cover.ready and not cover.job and mp.get_time()>=cover.retry)) then
                    clock=clock+1
                    cover=cover or {file=cover_file()}
                    cover.used,cover.retry,cover.job=clock,mp.get_time()+60,true
                    covers[item.url]=cover
                    chosen[#chosen+1],args[#args+1]=cover,item.url
                end
            end
            if #chosen==0 then return end
            loading=loading+1
            local job=mp.command_native_async({name="subprocess",args=args,
                playback_only=false,capture_stdout=true,capture_stderr=true},function(_,result)
                loading=loading-1
                save_covers(chosen,result and result.status==0 and result.stdout or "")
                place_covers()
                load_covers()
            end)
            for _,cover in ipairs(chosen) do cover.job=job end
        end
    end
    options.covers={show=function(list)
        wanted={}
        for _,item in ipairs(list) do
            if #wanted<pool and type(item.url)=="string" and (item.url:match("^https://s4%.anilist%.co/")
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
            if cover.job then mp.abort_async_command(cover.job) end
            os.remove(cover.file)
        end
        for _,s in ipairs(slots) do
            if s.job then mp.abort_async_command(s.job) end
            s.remove()
            os.remove(s.file)
        end
        stop_blur()
    end)
end
