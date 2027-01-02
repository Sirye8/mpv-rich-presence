-- SPDX-License-Identifier: AGPL-3.0-or-later
-- The panel's first page: search, the current file, quick switches and the sections.
return function(menu)
    local glyphs={AniList="list",["Last.fm"]="music",Appearance="look",["Recognition & folders"]="search",
        ["Privacy & windows"]="shield",["Panel look"]="sliders",["Saved data"]="data",Updates="update",Diagnostics="pulse"}
    -- Pages search looks through, besides the sections. The path is opened on the way, so Back works as usual.
    local inner={Accounts={"AniList"},["Pending updates"]={"AniList"},["Recent scrobbles"]={"Last.fm"},
        ["Card text"]={"Appearance"},["Artwork & badge"]={"Appearance"},["Card buttons"]={"Appearance"},
        ["Timer & pause"]={"Appearance"},["Card links"]={"Appearance"},["Card preview"]={"Appearance"},
        Providers={"Recognition & folders"},["Not-sure prompt"]={"Recognition & folders"},["Personal videos"]={"Recognition & folders"},["Match evidence"]={"Now playing"},["Now playing"]={},
        ["Settings transfer"]={"Saved data"},["Saved profiles"]={"Saved data"},["Saved matches"]={"Saved data"},
        ["Saved AniList data"]={"Saved data"},["Saved Last.fm data"]={"Saved data"},["Saved MyAnimeList data"]={"Saved data"}}
    -- These read folders or an account to fill themselves, so only their names are searched.
    local names_only={["Folder filters"]={"Privacy & windows"},["My list"]={"AniList"},["Saved choices"]={"Recognition & folders"}}
    local query,index="",nil
    local wanted -- what a switch should show next, to notice when a narrower rule keeps it as it was
    local home={}
    local blocks={"Now playing","Quick switches","Sections"}
    local switches={"Sharing","Tracking","Scrobbling","Hide for 1 hour","Hide this file","This window"}
    local groups={block=blocks,switch=switches,section=menu.sections}
    local carried -- the order while something is being dragged, saved when it is let go
    local next_size={small="medium",medium="large",large="small"}
    local size_names={small="Small",medium="Medium",large="Large"}

    local function look() return menu.snap().panel_options or {} end
    local function hidden(name)
        for _,other in ipairs(look().home_hidden or {}) do if other==name then return true end end
        return false
    end
    local function size_of(name) return (look().home_sizes or {})[name] or "medium" end
    -- What was moved by hand comes in the saved order. Anything the saved order does not know, such as
    -- something a newer version added, stays behind the one it follows by default.
    local function arranged(group)
        local known,placed,list={},{},{}
        for _,name in ipairs(groups[group]) do known[name]=true end
        for _,name in ipairs(carried or look().home_order or {}) do
            if known[name] and not placed[name] then placed[name]=true; list[#list+1]=name end
        end
        for i,name in ipairs(groups[group]) do
            if not placed[name] then
                local at=1
                for n,other in ipairs(list) do if i>1 and other==groups[group][i-1] then at=n+1 end end
                table.insert(list,at,name)
                placed[name]=true
            end
        end
        return list
    end
    -- Puts something where another of its kind is. The ones between them move up.
    local function reorder(group,name,to)
        local order={}
        for _,kind in ipairs({"block","switch","section"}) do
            local list=arranged(kind)
            if kind==group then
                for i,other in ipairs(list) do if other==name then table.remove(list,i); break end end
                table.insert(list,math.max(1,math.min(to,#list+1)),name)
            end
            for _,other in ipairs(list) do order[#order+1]=other end
        end
        carried=order
    end
    local function save_order()
        if carried then menu.keep_look({home_order=carried}) end
        carried=nil
    end
    local function place_of(group,name)
        for i,other in ipairs(arranged(group)) do if other==name then return i end end
    end

    local function plain(text) return (tostring(text or ""):lower():gsub("[%p%s]+"," ")) end

    local function build_index()
        index={}
        local function read(page,path)
            local shown=menu.page_name(page)
            index[#index+1]={page=page,path=path,label=shown,where=path[1] and menu.page_name(path[1]) or "Page",
                key=" "..plain(shown),rest=""}
            if names_only[page] then return end
            for _,row in ipairs(menu.rows(page)) do
                if not row.heading and not row.plain and not row.fixed and row.label~="Cancel" and row.id then
                    local label=row.label:match("^(.-)   ") or row.label
                    if label~=shown then
                        local tip=type(row.tip)=="string" and row.tip or menu.help(label) or ""
                        index[#index+1]={page=page,path=path,id=row.id,label=label,where=shown,
                            key=" "..plain(label),rest=" "..plain(shown).." "..plain(tip),quiet=not row.run}
                    end
                end
            end
        end
        for _,page in ipairs(menu.sections) do read(page,{}) end
        for _,pages in ipairs({inner,names_only}) do
            local list={}
            for page in pairs(pages) do list[#list+1]=page end
            table.sort(list)
            for _,page in ipairs(list) do read(page,pages[page]) end
        end
    end

    -- Every word has to be somewhere. The start of a name counts most, then the start of a word in it.
    local function results()
        if not index then build_index() end
        local words,found={},{}
        for word in plain(query):gmatch("%S+") do words[#words+1]=word end
        for order,item in ipairs(index) do
            local score=#words>0 and 0 or nil
            for i,word in ipairs(words) do
                if not score then break end
                if i==1 and item.key:sub(2,#word+1)==word then score=score+12
                elseif item.key:find(" "..word,1,true) then score=score+8
                elseif item.key:find(word,1,true) then score=score+4
                elseif item.rest:find(" "..word,1,true) then score=score+1
                else score=nil end
            end
            if score then
                found[#found+1]={score=score-(item.quiet and 2 or 0)-(item.id and 0 or -1)-#item.key/100,order=order,item=item}
            end
        end
        table.sort(found,function(a,b) return a.score==b.score and a.order<b.order or a.score>b.score end)
        return found
    end

    local function open_result(item)
        menu.pick(item.path[1] or item.page)
        if item.path[1] then menu.ui().push(item.page) end
        if item.id then
            menu.ui().memory[item.page]={focus=1,top=1,id=item.id,reveal=true}
            menu.ui().draw()
        end
    end

    function home.search()
        index=nil
        local ui=menu.ui()
        ui.memory.Menu={focus=1,top=1,id="Search settings"}
        ui.text("Search settings",query,function(value)
            query=value
            local first=results()[1]
            if first and query~="" then open_result(first.item) end
        end,function(value) query=value end)
    end
    -- Back empties the search before it closes the panel.
    function home.clear()
        if query=="" then return false end
        query=""
        menu.ui().memory.Menu=nil
        return true
    end

    -- A switch works on the setting for all media. Says so when a folder or file has its own.
    local function switch(name,page,on,run)
        wanted={name=name,page=page,on=on,time=mp.get_time()}
        run()
    end

    local function all_tiles(snap)
        local saved=snap.panel_options or {}
        local privacy=(snap.privacy or {}).mode or "full"
        -- By a key, or in the configuration file.
        local off=snap.reason=="Sharing off"
        local tracking=(snap.tracking or {}).mode or "off"
        local mode_names={manual="Manual",ask="Ask",auto="Auto"}
        local hidden=tonumber(snap.hidden_seconds) or 0
        local lists=(snap.account or {}).id~=nil
        local lastfm=((snap.lastfm or {}).account or {}).name~=nil
        local scrobbling=(snap.scrobbling or {}).enabled==true
        return {
            {id="Sharing",glyph="share",on=not off and privacy~="hidden",sub=off and "Turned off" or ({full="Full card",generic="Generic card"})[privacy] or "Hidden",run=function()
                if off then mp.commandv("script-message-to","rich_presence","on"); return end
                switch("Sharing","Privacy & windows",privacy=="hidden",function()
                    -- Comes back as what it was. A generic card never turns into a full one here.
                    if privacy~="hidden" then menu.save_options({sharing_mode=privacy}) end
                    menu.apply("privacy",{mode=privacy=="hidden" and (saved.sharing_mode or "full") or "hidden"})
                end)
            end},
            {id="Tracking",glyph="track",on=lists and tracking~="off",sub=not lists and "Not connected" or mode_names[tracking] or "Off",run=function()
                if not lists then menu.pick("AniList"); menu.ui().push("Accounts"); return end
                switch("Tracking","AniList",tracking=="off",function()
                    if tracking~="off" then menu.save_options({tracking_mode=tracking}) end
                    menu.apply("tracking",{mode=tracking=="off" and (saved.tracking_mode or "ask") or "off"})
                end)
            end},
            {id="Scrobbling",glyph="music",on=lastfm and scrobbling,sub=not lastfm and "Not connected" or scrobbling and "Last.fm" or "Off",run=function()
                if not lastfm then menu.pick("Last.fm"); return end
                switch("Scrobbling","Last.fm",not scrobbling,function() menu.apply("scrobbling",{enabled=not scrobbling}) end)
            end},
            {id="Hide for 1 hour",glyph="clock",on=hidden>0,sub=hidden>0 and "Until "..os.date("%H:%M",os.time()+hidden) or "Off",run=function()
                menu.request("hide_minutes",{minutes=hidden>0 and 0 or 60})
            end},
            {id="Hide this file",glyph="hide",on=snap.hidden_file==true or snap.private_elsewhere==true,
                sub=snap.private_elsewhere and "In mpv-aura-osd" or snap.hidden_file and "Hidden" or "Off",
                run=snap.has_file~=false and function()
                    -- What was made private over there can only be undone there.
                    if snap.private_elsewhere and not snap.hidden_file then menu.notice("This file is private in mpv-aura-osd. Turn that off there.")
                    else menu.request("hide_file") end
                end or nil},
            {id="This window",glyph="window",on=snap.owner==true,sub=snap.owner and "On Discord" or "Not on Discord",
                run=function() menu.request("claim") end},
        }
    end
    -- In the order and size that were chosen, without the hidden ones.
    local function tiles(snap,all)
        local by_name,list={},{}
        for _,tile in ipairs(all_tiles(snap)) do by_name[tile.id]=tile end
        for _,name in ipairs(arranged("switch")) do
            if all or not hidden(name) then list[#list+1]=by_name[name]; by_name[name].size=size_of(name) end
        end
        return list
    end

    local function section_value(page,snap)
        local lastfm=(snap.lastfm or {}).account or {}
        if page=="AniList" then
            local names={}
            for _,account in ipairs({snap.anilist or snap.account or {},(snap.mal or {}).account or {}}) do
                if account.name then names[#names+1]=account.name end
            end
            if #(snap.pending or {})>0 then return #snap.pending..(#snap.pending==1 and " update waiting" or " updates waiting") end
            return names[1]==names[2] and names[1] or #names>0 and table.concat(names," · ") or "Not connected"
        elseif page=="Last.fm" then return lastfm.expired and "Needs reconnecting" or lastfm.name or "Not connected"
        elseif page=="Panel look" then return menu.theme_name()
        elseif page=="Updates" then return menu.update_state()
        elseif page=="Privacy & windows" then return snap.private and "Private session" or snap.private_elsewhere and "Private file" or nil end
    end

    -- What plays now, in the words of the file's own match.
    local function current(snap,playing)
        local card=snap.card or {}
        if playing then
            playing.id="Now playing"
            playing.label="Now playing"
            playing.run=function() menu.pick("Now playing") end
            local episode=not snap.film and snap.episode and snap.episode~="" and "Episode "..snap.episode or snap.film and "Film"
            playing.media.extra=episode and episode.." · Discord: "..(snap.reason or "Waiting") or nil
            return playing
        end
        -- A card without a match is headed by the player's name. The file says more here.
        local title=(snap.match or 0)>0 and snap.title or card.name~="mpv" and card.name or card.details or card.name
        local parts={}
        if (snap.match or 0)>0 and snap.episode and snap.episode~="" and not snap.film then parts[1]="Episode "..snap.episode
        else
            for _,part in ipairs({card.details,card.state}) do
                if part and part~="" and part~=title then parts[#parts+1]=part end
            end
        end
        if not snap.has_file and not title then title,parts="Nothing is playing",{"Open a file to see it here"} end
        local image=type(card.large_image)=="string" and card.large_image:match("^https://") and card.large_image or nil
        return {id="Now playing",label="Now playing",run=function() menu.pick("Now playing") end,opens=true,span=2,
            media={title=title or "Waiting for mpv",detail=table.concat(parts," · "),cover=image,
                kind=card.type=="Listening" and "square" or "film",extra="Discord: "..(snap.reason or "Waiting for mpv")}}
    end

    function home.rows(list,row,opens,heading,playing)
        local snap=menu.snap()
        local search=row(query~="" and query or "Search settings",home.search,false,nil,"Search settings")
        search.search,search.empty=true,query==""
        if query~="" then
            local found=results()
            for i=1,math.min(#found,12) do
                local item=found[i].item
                local shown=opens(row(item.label.."   "..item.where,function() open_result(item) end,false,nil,"Result "..i))
                shown.tip=item.id and menu.help(item.label) or "Open this page."
            end
            if #found==0 then row("Nothing found",nil,false,nil,"Nothing found") end
            return
        end
        local build={}
        build["Now playing"]=function()
        local size=size_of("Now playing")
        local file=current(snap,playing)
        file.span,file.media.large=size=="small" and 1.7 or size=="large" and 3.6 or 2.75,size~="small"
        file.tip=menu.help("Now playing")
        list[#list+1]=file
        if size=="small" then return end
        list[#list+1]={id="Current file",label="Current file",inside=true,cells={
            {id="Pick the title",label="Pick the title",run=snap.has_file and menu.pick_title or nil,tip=menu.help("Pick the title")},
            {id="Correct match",label="Correct match",run=function() menu.pick("Recognition & folders") end,tip=menu.help("Correct match")},
            {id="Why this match?",label="Why this match?",run=function() menu.pick("Now playing"); menu.ui().push("Match evidence") end,
                tip=menu.help("Why this match?")},
        }}
        end
        build["Quick switches"]=function()
            local cells=tiles(snap)
            for _,cell in ipairs(cells) do cell.label,cell.tip=cell.id,menu.help("Switch: "..cell.id) end
            if #cells>0 then list[#list+1]={id="Quick switches",label="Quick switches",quick=true,cells=cells} end
        end
        build.Sections=function()
            local size,cells=size_of("Sections"),{}
            for _,page in ipairs(arranged("section")) do
                if not hidden(page) then
                    local name,value=menu.page_name(page),section_value(page,snap)
                    if size=="small" then
                        cells[#cells+1]={id=page,label=name,glyph=glyphs[page],sub=value,size="large",tip=menu.help(page),
                            run=function() menu.pick(page) end}
                    else
                        local item=opens(row(name..(value and "   "..value or ""),function() menu.pick(page) end,false,nil,page))
                        item.glyph,item.span=glyphs[page],size=="large" and 1.35 or nil
                    end
                end
            end
            if #cells>0 then list[#list+1]={id="Sections",label="Sections",quick=true,cells=cells} end
        end
        for _,name in ipairs(arranged("block")) do if not hidden(name) then build[name]() end end
    end

    -- The page where the home page is arranged. Everything on it can be dragged.
    home.arrange={}
    local function locked() return look().lock_layout or look().lock_all end
    local function grab(group,name)
        if locked() then return {name=name,group=group} end
        return {name=name,group=group,
            over=function(other) reorder(group,name,place_of(group,other)) end,
            drop=save_order}
    end
    local function nothing() end -- clicking selects, which the panel does by itself
    function home.edit_rows(list,row)
        local snap=menu.snap()
        local function state(name) return hidden(name) and "Hidden" or size_names[size_of(name)] end
        for _,block in ipairs(arranged("block")) do
            local head=row(block.."   "..state(block),nothing,false,nil,"Block "..block)
            head.glyph,head.grab,head.head,head.tip="grab",grab("block",block),true,menu.help("Arrange")
            if hidden(block) then head.dim=true
            elseif block=="Now playing" then
                local file=current(snap)
                local size=size_of(block)
                file.id,file.run,file.opens,file.grab,file.tip="Card",nothing,nil,grab("block",block),menu.help("Arrange")
                file.span,file.media.large=size=="small" and 1.7 or size=="large" and 3.6 or 2.75,size~="small"
                list[#list+1]=file
            elseif block=="Quick switches" then
                local cells=tiles(snap,true)
                for _,cell in ipairs(cells) do
                    cell.label,cell.tip,cell.run,cell.on=cell.id,menu.help("Arrange"),nothing,false
                    cell.sub,cell.dim,cell.grab=state(cell.id),hidden(cell.id),grab("switch",cell.id)
                end
                list[#list+1]={id=block,label=block,quick=true,cells=cells}
            else
                local cells,size={},size_of(block)
                for _,page in ipairs(arranged("section")) do
                    if size=="small" then
                        cells[#cells+1]={id=page,label=menu.page_name(page),glyph=glyphs[page],sub=hidden(page) and "Hidden" or nil,size="large",
                            dim=hidden(page),run=nothing,grab=grab("section",page),tip=menu.help("Arrange")}
                    else
                        local item=row(menu.page_name(page)..(hidden(page) and "   Hidden" or ""),nothing,false,nil,page)
                        item.glyph,item.grab,item.dim,item.tip=glyphs[page],grab("section",page),hidden(page),menu.help("Arrange")
                        item.span=size=="large" and 1.35 or nil
                    end
                end
                if #cells>0 then list[#list+1]={id=block,label=block,quick=true,cells=cells} end
            end
        end
    end

    local function selected()
        local ui=menu.ui()
        local mem=ui.memory[ui.page]
        local row=mem and menu.rows(ui.page)[mem.focus]
        if row and row.cells then row=row.cells[ui.cell(row)] end
        return row and row.grab,mem
    end
    function home.arrange.active(page) return page=="Edit home" end
    -- Moves the selected thing one place, for the keyboard.
    function home.arrange.move(delta)
        local grab,mem=selected()
        if not grab or locked() then return end
        local to=place_of(grab.group,grab.name)+delta
        if to<1 or to>#groups[grab.group] then return end
        reorder(grab.group,grab.name,to)
        save_order()
        for i,row in ipairs(menu.rows("Edit home")) do
            if row.grab and row.grab.name==grab.name and (row.head or grab.group~="block") then mem.focus,mem.id=i,nil end
            for n,cell in ipairs(row.cells or {}) do
                if cell.grab.name==grab.name then mem.cells=mem.cells or {}; mem.cells[row.id]=n end
            end
        end
        mem.reveal=true
        menu.ui().draw()
    end
    function home.arrange.hide()
        local grab=selected()
        if not grab or locked() then return end
        local list={}
        for _,name in ipairs(look().home_hidden or {}) do if name~=grab.name then list[#list+1]=name end end
        if not hidden(grab.name) then list[#list+1]=grab.name end
        if #list>0 then menu.keep_look({home_hidden=list}) else menu.reset_look("home_hidden") end
        menu.ui().draw()
    end
    -- Sections share one size, so the size of one is the size of the list.
    local function sized(grab) return grab.group=="section" and "Sections" or grab.name end
    function home.arrange.size()
        local grab=selected()
        if not grab or locked() then return end
        local sizes={}
        for name,size in pairs(look().home_sizes or {}) do sizes[name]=size end
        sizes[sized(grab)]=next_size[size_of(sized(grab))]
        menu.keep_look({home_sizes=sizes})
        menu.ui().draw()
    end
    -- The buttons at the bottom work on what is selected.
    function home.arrange.foot()
        local grab=selected()
        if locked() then
            return {
                {label="Unlock",run=function()
                    menu.keep_look({lock_layout=false})
                    if look().lock_all then menu.keep_look({lock_all=false}) end
                    menu.ui().draw()
                end,tip=look().lock_all and "Turn off Lock everything, so the panel and this page can be changed again." or "Allow changes to this page again."},
                {label="Done",run=function() menu.ui().back() end,primary=true,tip="Return to the previous page."},
            }
        end
        local changed=look().home_order or look().home_hidden or look().home_sizes
        return {
            {label=grab and hidden(grab.name) and "Show" or "Hide",run=grab and home.arrange.hide,tip="Hide the selected item from the home page, or bring it back. Search still finds everything. Key: Delete."},
            {label=grab and "Size: "..size_names[size_of(sized(grab))] or "Size",run=grab and home.arrange.size,tip="Change the size of the selected item: small, medium or large. Key: plus."},
            {label="Reset",run=changed and function() menu.reset_look("home_order","home_hidden","home_sizes"); menu.ui().draw() end or nil,tip="Bring back the original home page."},
            {label="Lock",run=function() menu.keep_look({lock_layout=true}); menu.ui().draw() end,tip="Keep this page as it is, so nothing is dragged by accident."},
            {label="Done",run=function() menu.ui().back() end,primary=true,tip="Return to the previous page. Changes are already saved."},
        }
    end

    function home.update(snap)
        if not wanted then return end
        local target=wanted
        for _,tile in ipairs(all_tiles(snap)) do
            if tile.id==target.name then
                if tile.on==target.on then wanted=nil
                elseif mp.get_time()-target.time>.6 then
                    wanted=nil
                    menu.notice(target.name.." has its own setting for this file or folder. Change it in "..menu.page_name(target.page)..".")
                end
            end
        end
    end
    return home
end
