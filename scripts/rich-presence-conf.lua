-- This file is part of mpv-rich-presence.
-- Copyright (c) 2026 Alden Wu.
-- Copyright (c) 2026 Youssef M. (Sirye8).
--
-- mpv-rich-presence is free software: you can redistribute it and/or modify it
-- under the terms of the GNU Affero General Public License as published by the
-- Free Software Foundation, either version 3 of the License, or (at your
-- option) any later version.
--
-- mpv-rich-presence is distributed in the hope that it will be useful, but
-- WITHOUT ANY WARRANTY; without even the implied warranty of MERCHANTABILITY or
-- FITNESS FOR A PARTICULAR PURPOSE. See the GNU Affero General Public License
-- for more details.
--
-- You should have received a copy of the GNU Affero General Public License
-- along with mpv-rich-presence. If not, see <https://www.gnu.org/licenses/>.

local mp_msg = require("mp.msg")
local mp_options = require("mp.options")

local utils = require("mp.utils")
local options = {
    appearance_preset = "original",
    menu_key = "Alt+p",
    pick_key = "Alt+i",
    menu_scale = 1,
    menu_animations = true,
    panel_blur = true,
    catalog_cache_hours = 24,
    panel_position = "top-left",
    anilist_personal_client = false,
    anilist_exchange_url = "",
    anilist_client_id = "55822",
    python = "",
    tmdb_key = "",
    acoustid_key = "",
    -- The same values the bundled rich-presence.conf sets, so deleting a line keeps the documented default.
    application_id = "1462038267183628308",
    on = true,
    folder_filter_mode = "disabled",
    folder_list = "",
    recognition_source = "auto",
    pause_timeout = 1800,
}
mp_options.read_options(options, "rich-presence")

local base = mp.command_native({"expand-path", "~~home/"})
local directory = utils.join_path(base, "scripts/mpv-rich-presence")
local database = utils.join_path(directory, "data.sqlite3")
local legacy_database = utils.join_path(base, "rich-presence/data.sqlite3")
local modules = utils.join_path(directory, "modules")
local config = utils.join_path(base, "script-opts/rich-presence.conf")
-- The plugin reads provider keys from this file only, never from --script-opts, so keys stay out of
-- process arguments. Show the key the plugin actually uses, read the same way it reads it.
local function conf_key(name)
    local file=io.open(config,"r")
    if not file then return "" end
    local value=""
    for line in file:lines() do
        local key,rest=line:gsub("^\239\187\191",""):match("^([^=]*)=(.*)$")
        if key and key:match("^%s*(.-)%s*$")==name then
            value=rest:match("^%s*(.-)%s*$"):gsub('^"+',""):gsub('"+$',"")
        end
    end
    file:close()
    return value
end
options.tmdb_key=conf_key("tmdb_key")
options.settings_export_path=utils.join_path(base,"rich-presence-settings.json")
local windows = package.config:sub(1,1) == "\\"
local bundled = windows and utils.join_path(directory, "runtime/python.exe")
do
    -- Release details written by tools/package.py, shown in Diagnostics.
    local file = io.open(utils.join_path(directory, "build-info.json"), "r")
    if file then
        options.build_info = utils.parse_json(file:read("*a") or "")
        file:close()
    end
end
options.bundled_fpcalc = utils.file_info(utils.join_path(directory, windows and "runtime/fpcalc.exe" or "runtime/fpcalc")) ~= nil
local interpreter = options.python
if interpreter=="" then
    interpreter = bundled and utils.file_info(bundled) and bundled or (windows and "python" or "python3")
end
local function panel(req)
    local encoded = utils.format_json(req)
    if encoded then mp.commandv("script-message-to","rich_presence","panel",encoded) end
end

function pong()
    mp_msg.info("Ponging rich_presence with config data...")
    mp.commandv("script-message-to", "rich_presence", "application_id", options.application_id)

    if options.on then
        mp.commandv("script-message-to", "rich_presence", "on")
    else
        mp.commandv("script-message-to", "rich_presence", "off")
    end

    mp.commandv("script-message-to", "rich_presence", "folder_filter_mode", options.folder_filter_mode)
    mp.commandv("script-message-to", "rich_presence", "folder_list", options.folder_list)
    mp.commandv("script-message-to", "rich_presence", "pause_timeout", tostring(options.pause_timeout))
    panel({action="setup",database=database,legacy_database=legacy_database,
        preset=options.appearance_preset,source=options.recognition_source,
        catalog_cache_hours=math.floor(options.catalog_cache_hours)})
    mp.commandv("script-message-to", "rich_presence", "config_complete")
end

mp.register_script_message("ping", pong)
pong()


local worker, restart
local worker_status="Not started"
local stopping, failures=false,0
options.helper_status=function() return worker_status end
local function start_worker(instance)
    if worker or restart or stopping then return end
    -- These settings are public. Tokens and provider keys never pass through argv.
    -- mpv does not reliably feed subprocess stdin on Windows.
    local settings = utils.format_json({broker=options.anilist_exchange_url,
        personal=options.anilist_personal_client,client_id=options.anilist_client_id,
        catalog_cache_hours=math.max(0,math.min(168,math.floor(options.catalog_cache_hours)))})
    local args = {interpreter, "-I", utils.join_path(modules,"backend.py"), database, instance, settings,
        mp.get_property("pid")}
    local started=mp.get_time()
    worker_status="Running"
    worker = mp.command_native_async({name="subprocess",args=args,playback_only=false,
        capture_stderr=true}, function(_,result)
        worker=nil
        if stopping then return end
        if mp.get_time()-started>=60 then failures=0 end
        failures=failures+1
        local delay=({1,3,10,30})[failures]
        worker_status=delay and ("Restarting in "..delay.." s") or "Unavailable"
        local failure = result and (result.stderr or ""):match("([%a]+Error):")
        mp.msg.warn("Account helper exited ("..tostring(result and result.status or "launch failed")..
            (failure and ", "..failure or "").."). "..worker_status..".")
        if delay then restart=mp.add_timeout(delay,function()
            restart=nil
            start_worker(instance)
        end) end
    end)
end
mp.register_script_message("start-service",function(instance)
    if worker_status=="Unavailable" then failures=0 end
    start_worker(instance)
end)
mp.register_event("shutdown",function()
    stopping=true
    if restart then restart:kill() end
    if worker then mp.abort_async_command(worker) end
end)

local menu, ask, pick, stage
options.open_url = function(url)
    local host = type(url)=="string" and url:match("^https?://([^/?#]+)")
    if not host or host:find("@",1,true) or url:find('[%s%c\\"]') then return end
    local args = windows and {interpreter,"-I","-c","import os, sys; os.startfile(sys.argv[1])",url}
        or {"xdg-open",url}
    mp.command_native_async({name="subprocess",args=args,playback_only=false,
        capture_stdout=true,capture_stderr=true},function(_,result)
        if not result or result.status~=0 then menu.toast("Could not open the default browser.") end
    end)
end
local ok
ok, menu = pcall(function()
    options.pace=dofile(utils.join_path(modules,"pace.lua"))(options)
    dofile(utils.join_path(modules,"panel_media.lua"))(options,modules,utils)
    options.link=dofile(utils.join_path(modules,"link.lua"))(options)
    local windowless=bundled and utils.join_path(directory,"runtime/pythonw.exe")
    options.updates=dofile(utils.join_path(modules,"updates.lua"))(options,utils,
        {interpreter,"-I",utils.join_path(modules,"updates.py")},directory,
        windowless and interpreter==bundled and utils.file_info(windowless) and windowless or nil)
    local sheet = dofile(utils.join_path(modules,"sheet.lua"))
    local help = dofile(utils.join_path(modules,"menu_help.lua"))
    options.save_look=function(values)
        if menu then menu.moved="Pill position" end
        panel({action="apply",category="panel-options",scope="global",values=values})
    end
    stage = dofile(utils.join_path(modules,"pill.lua"))(sheet,options)
    pick = dofile(utils.join_path(modules,"pick.lua"))(stage,panel)
    ask = dofile(utils.join_path(modules,"ask.lua"))(stage,panel,function(id)
        options.open_url("https://anilist.co/anime/"..id)
    end)
    options.prompt_bounds,options.message=stage.bounds,stage.message
    options.pick_title=pick.open
    local panel_sheet=dofile(utils.join_path(modules,"menu.lua"))(sheet,panel,options,help)
    options.panel_bounds=panel_sheet.bounds
    options.boxes=function()
        local all=stage.boxes()
        all[#all+1]=panel_sheet.box()
        return all
    end
    options.repaint=function()
        panel_sheet.repaint()
        stage.repaint()
    end
    options.redraw=function()
        if panel_sheet.open then panel_sheet.draw() end
        stage.redraw()
    end
    return panel_sheet
end)
if ok then
    mp.add_key_binding(options.menu_key,"rich-presence-menu",function() menu.show() end)
    if options.pick_key~="" then mp.add_key_binding(options.pick_key,"rich-presence-pick",pick.open) end
    mp.register_script_message("pick",pick.open)
    mp.register_script_message("pick-offer",function(raw)
        local data=utils.parse_json(raw)
        if data then pick.offer(data) end
    end)
    mp.register_script_message("pick-results",function(raw)
        local data=utils.parse_json(raw)
        if data then pick.results(data) end
    end)
    mp.register_script_message("look",function(raw)
        local data=utils.parse_json(raw)
        if data then stage.update(data.theme,data.look,{system=data.system,cover=data.cover}); stage.redraw() end
    end)
    mp.register_script_message("saved",function(raw)
        local data=utils.parse_json(raw)
        if data then menu.saved(data.undone) end
    end)
    -- Caller is the script whose own menu opened this page. It hears about it when the user goes back to it.
    mp.register_script_message("menu",function(page,caller)
        menu.show(page~="" and page or nil,nil,caller and caller~="" and function()
            mp.commandv("script-message-to",caller,"menu-back")
        end or nil)
    end)
    mp.register_script_message("notice",function(message,page)
        if page=="AniList update" then ask.notice(message)
        elseif pick.notice(message) or not menu.open and stage.message(message) then return
        else menu.toast(message,page) end
    end)
    mp.register_script_message("ask-review",function(raw)
        local data=utils.parse_json(raw)
        if data then ask.offer(data) end
    end)
    mp.register_script_message("review-before",ask.leave)
    mp.register_event("playback-restart",ask.playback_restart)
    mp.observe_property("eof-reached","bool",ask.end_changed)
    mp.register_event("end-file",ask.reset)
    mp.add_timeout(0,function()
        local ok,err=pcall(dofile(utils.join_path(modules,"osc_navigation.lua")),mp_options.read_options)
        if not ok then mp_msg.warn("Could not connect OSC playlist controls: "..tostring(err)) end
    end)
    mp.register_script_message("snapshot",function(raw)
        local data=utils.parse_json(raw)
        if data then stage.update(data.panel_theme,data.panel_options); menu.update(data) end
    end)
else
    mp.msg.warn("Could not load the Rich Presence menu: "..tostring(menu))
end
