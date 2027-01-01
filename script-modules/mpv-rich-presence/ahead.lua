-- SPDX-License-Identifier: AGPL-3.0-or-later
-- When the signs of a film start. mpv only tells about a sign once it is on the screen, which is too late to cover
-- it in time. The subtitles of the file are therefore read once, the first time something opens over them.
return function(ready)
    local utils=require "mp.utils"
    local M={}
    local floor=math.floor
    local key,running,worker
    local starts,styles={},{}

    local function seconds(text)
        local h,m,s=text:match("(%d+):(%d+):([%d.]+)")
        return h and h*3600+m*60+s
    end
    -- A few milliseconds at a time, so that the panel keeps moving.
    local function parse(text)
        local found,at,last={},1,nil
        worker=mp.add_periodic_timer(.01,function()
            local finish=mp.get_time()+.002
            repeat
                for _=1,20 do
                    at=text:find("Dialogue:",at,true)
                    if not at then break end
                    -- The tags that place a sign are at its beginning. Drawings can be very long after that.
                    local line=text:sub(at,at+500):match("^[^\r\n]*")
                    at=at+#line
                    local from,style,words=line:match("^Dialogue:[^,]*,([^,]*),[^,]*,([^,]*),(.*)$")
                    from=from and seconds(from)
                    if from and (words:find("\\pos%(") or words:find("\\move%(") or words:find("\\p%d") or words:find("\\an[4-9]")) then
                        -- One sign is often made of many lines.
                        local slot=floor(from*20)
                        local names=found[slot]
                        if not names then names={at=from}; found[slot]=names end
                        names.at=math.min(names.at,from)
                        names[style]=true
                    end
                end
            until not at or mp.get_time()>=finish
            if at then return end
            worker:kill(); worker=nil
            local slots={}
            for slot in pairs(found) do slots[#slots+1]=slot end
            table.sort(slots)
            starts,styles={},{}
            for _,slot in ipairs(slots) do
                local one=found[slot]
                -- A sign that is drawn anew with every frame is covered from its first one on.
                if not last or one.at-last>.5 then
                    starts[#starts+1]=one.at
                    one.at=nil
                    styles[#starts]=one
                    last=starts[#starts]
                else last=found[slot].at end
            end
            ready()
        end)
    end

    function M.stop()
        key,starts,styles=nil,{},{}
        if worker then worker:kill(); worker=nil end
        if running then mp.abort_async_command(running); running=nil end
    end
    -- Reads the subtitles that show now, unless that was done already.
    function M.read()
        local track=mp.get_property_native("current-tracks/sub")
        local path=type(track)=="table" and track.codec=="ass" and (track["external-filename"] or mp.get_property("path"))
        -- Nothing is loaded a second time from the internet for this.
        if not path or path:find("^%a[%w+.-]+:") then M.stop(); return end
        path=utils.join_path(mp.get_property("working-directory") or "",path)
        local wanted=path.."|"..tostring(track["ff-index"])
        if key==wanted then return end
        M.stop()
        key=wanted
        if track.external and path:lower():find("%.ass$") then
            local file=io.open(path,"rb")
            local text=file and file:read(64*1024*1024)
            if file then file:close() end
            if text then parse(text) end
            return
        end
        -- Without ffmpeg, signs are covered as soon as mpv tells about them.
        running=mp.command_native_async({name="subprocess",playback_only=true,capture_stdout=true,capture_stderr=true,capture_size=64*1024*1024,
            args={"ffmpeg","-v","error","-nostdin","-i","file:"..path,"-map","0:"..tostring(track["ff-index"] or 0),"-c:s","copy","-f","ass","-"}},
            function(ok,result)
                if key~=wanted then return end
                running=nil
                -- Stopped because the file was closed. It may be opened again.
                if result and result.killed_by_us then key=nil; return end
                if ok and result and result.status==0 then parse(result.stdout or "") end
            end)
    end
    -- The first sign after this moment, and its styles.
    function M.next(time)
        local low,high=1,#starts+1
        while low<high do
            local middle=floor((low+high)/2)
            if starts[middle]>time then high=middle else low=middle+1 end
        end
        return starts[low],styles[low]
    end
    return M
end
