-- SPDX-License-Identifier: AGPL-3.0-or-later
-- Exercise the same temporary bindings that mpv dispatches for a keyboard.
local mode=os.getenv("MPVRP_MENU_TEST")
local actions={"menu","DOWN","DOWN","DOWN","ENTER","DOWN","ENTER"}
if mode=="position" or mode=="inherit-position" then
    -- Appearance → Panel look → Panel position.
    actions={"menu"}
    for _=1,10 do actions[#actions+1]="DOWN" end
    actions[#actions+1]="ENTER"; actions[#actions+1]="ENTER"
    if mode=="position" then actions[#actions+1]="END"
    else actions[#actions+1]="HOME" end
    actions[#actions+1]="ENTER"
elseif mode=="apply" or mode=="reset-preset" then
    if mode=="reset-preset" then
        actions={"menu","DOWN","DOWN","DOWN","ENTER","ENTER"}
    end
    actions[#actions+1]="END"; actions[#actions+1]="ENTER"
elseif mode=="buttons" then
    -- Appearance → Buttons → Button 1 → Site → Search on Google, then Apply.
    actions={"menu"}
    for _=1,6 do actions[#actions+1]="DOWN" end
    for _,key in ipairs({"ENTER","ENTER","ENTER","END","UP","ENTER","ESC","ESC","END","ENTER"}) do actions[#actions+1]=key end
elseif mode=="template" then
    -- Appearance → Headline → Insert placeholder → {title} → Keep, then Apply.
    actions={"menu"}
    for _,key in ipairs({"DOWN","DOWN","DOWN","DOWN","ENTER"}) do actions[#actions+1]=key end
    for _=1,8 do actions[#actions+1]="DOWN" end
    for _,key in ipairs({"ENTER","DOWN","ENTER","HOME","ENTER","END","UP","ENTER","ESC","END","ENTER"}) do actions[#actions+1]=key end
elseif mode=="custom" then
    actions={"menu","DOWN","DOWN","DOWN","DOWN","ENTER","DOWN","DOWN","ENTER","ESC","END","ENTER"}
else actions[#actions+1]="ESC" end
actions[#actions+1]="ESC"
-- The panel opens before its data arrives. A busy machine needs a moment before the first key.
for _=1,6 do table.insert(actions,2,"") end
local index=0
mp.add_timeout(.5,function()
    local timer
    timer=mp.add_periodic_timer(.18,function()
        index=index+1
        local key=actions[index]
        if key=="menu" then mp.commandv("script-message-to","mpv_rich_presence","menu","Appearance")
        elseif key=="" then return
        elseif key then mp.commandv("keypress",key)
        -- A busy machine needs a moment to save the last change.
        elseif index>#actions+6 then timer:kill(); mp.commandv("quit","0") end
    end)
end)
