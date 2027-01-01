-- SPDX-License-Identifier: AGPL-3.0-or-later
-- Runs updates.py and keeps what it found for the panel. It looks once a day, asks in a small prompt, and hands the
-- prepared files over when mpv closes.
return function(options,utils,program,directory,windowless)
    local M={info={},busy=nil}
    local releases="https://github.com/Sirye8/mpv-rich-presence/releases/"
    local plan=utils.join_path(directory,"updates/staged.json")
    local scripts=utils.split_path((directory:gsub("[/\\]+$","")))
    local words={check="Checking…",install="Downloading…",cancel="Cancelling…",companion="Looking…",["get-companion"]="Downloading…"}

    local function arguments(command,interpreter)
        local args={}
        for i,part in ipairs(program) do args[i]=part end
        args[1]=interpreter or args[1]
        args[#args+1]=command; args[#args+1]=directory
        return args
    end
    local function say(text,actions,glyph,tries)
        -- It waits for a prompt that is open, here or in mpv-aura-osd, so that two never cover each other.
        local others=mp.get_property_native("user-data/mpv-aura-osd/boxes")
        if type(others)=="table" and #others>0 or not options.message or not options.message(text,actions,glyph) then
            if (tries or 0)<20 then mp.add_timeout(15,function() say(text,actions,glyph,(tries or 0)+1) end) end
        end
    end
    local function notes(version)
        return {label="What's new",tip="Open the release notes in your browser.",run=function() M.notes(version) end}
    end
    function M.notes(version) options.open_url(releases.."tag/v"..version) end

    function M.run(command,done)
        if M.busy then return end
        M.busy,M.doing=words[command] or "Working…",command
        if options.redraw then options.redraw() end
        mp.command_native_async({name="subprocess",args=arguments(command),playback_only=false,
            capture_stdout=true,capture_stderr=true},function(_,result)
            M.busy,M.doing=nil,nil
            local answer=result and result.status==0 and utils.parse_json(result.stdout or "")
            if type(answer)=="table" then M.info=answer
            else M.info.error=command~="status" and "The updater could not run." or nil end
            if done then done(M.info) end
            if options.redraw then options.redraw() end
        end)
    end
    function M.install()
        M.run("install",function(info)
            if info.ready and info.ready~="" then
                say("v"..info.ready.." is installed when you close mpv",{notes(info.ready)},"update")
            elseif info.error then say(info.error,nil,"update") end
        end)
    end
    function M.start()
        M.run("auto",function(info)
            if info.tell=="updated" then say("Updated to v"..info.version,{notes(info.version)},"update")
            elseif info.tell=="failed" then
                say("v"..info.failed.." could not be installed. Your version was kept",nil,"update")
            elseif info.news and info.ready~="" then
                say("v"..info.ready.." is installed when you close mpv",{notes(info.ready)},"update")
            elseif info.news and info.latest~="" then
                say("v"..info.latest.." is out",{{label="Install",tip="Download it now. It is installed when you close mpv.",run=M.install},
                    notes(info.latest),{label="Later",tip="Ask again tomorrow.",run=function() end}},"update")
            end
        end)
    end

    function M.companion_missing()
        return not (options.link and options.link.present()) and not utils.file_info(utils.join_path(scripts,"aura"))
    end

    mp.add_timeout(20,M.start)
    mp.register_event("shutdown",function()
        -- mpv is still open here. The program waits until the last window is gone.
        if utils.file_info(plan) then
            mp.command_native({name="subprocess",args=arguments("apply",windowless),playback_only=false,detach=true})
        end
    end)
    return M
end
