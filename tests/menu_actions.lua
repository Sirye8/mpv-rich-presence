-- SPDX-License-Identifier: AGPL-3.0-or-later
-- Uses the panel the way a keyboard does: open it, search for a setting, press Enter, change it.
local mode=os.getenv("MPVRP_MENU_TEST")
-- What to search for, then the keys to press on the row that is found.
local steps={
    cancel={"Preset","ENTER","DOWN","ESC"},
    apply={"Preset","ENTER","DOWN","ENTER"},
    position={"Panel position","ENTER","END","ENTER"},
    ["inherit-position"]={"Panel position","ENTER","HOME","ENTER"},
    custom={"Episode titles","ENTER"},
    buttons={"Button 1","ENTER","ENTER","END","UP","ENTER"},
    template={"Headline","ENTER","ENTER","{","t","i","t","l","e","}","ENTER","END","UP","ENTER"},
    undo={"Preset","ENTER","END","ENTER","Ctrl+z"},
}
local keys={"menu"}
-- The panel opens before its data arrives. A busy machine needs a moment before the first key.
for _=1,6 do keys[#keys+1]="" end
for i,step in ipairs(steps[mode] or {}) do
    if i==1 then
        keys[#keys+1]="/"
        for letter in step:gmatch(".") do keys[#keys+1]=letter==" " and "SPACE" or letter end
        keys[#keys+1]="ENTER"
    else keys[#keys+1]=step end
end
local function press(key)
    if key=="menu" then mp.commandv("script-message-to","mpv_rich_presence","menu","Menu")
    elseif key~="" then mp.commandv("keypress",key) end
    if os.getenv("MPVRP_MENU_SHOTS") and #key~=1 then
        mp.add_timeout(.15,function() mp.commandv("screenshot-to-file",os.getenv("MPVRP_MENU_SHOTS").."/"..key.."-"..mp.get_time()..".png","window") end)
    end
end
local index=0
mp.add_timeout(.5,function()
    local timer
    timer=mp.add_periodic_timer(.18,function()
        index=index+1
        if keys[index] then press(keys[index])
        -- A busy machine needs a moment to save the last change.
        elseif index>#keys+6 then timer:kill(); mp.commandv("quit","0") end
    end)
end)
