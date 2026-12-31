-- SPDX-License-Identifier: AGPL-3.0-or-later
-- Asks which title a file is while recognition is unsure, and lets the user pick one at any time.
return function(stage,send,options)
    local kinds={{"anilist","Anime"},{"tmdb-movie","Film"},{"tmdb-tv","TV show"},{"musicbrainz","Music"}}
    local view
    local offer,grown,all,reach,chosen,deadline,timer
    local look={}       -- the search: provider, query, id, state, rows
    local number=0
    local saved         -- what the next "Choice saved" message is about

    local function seconds() return offer and not offer.manual and (offer.options or {}).seconds or offer and not offer.manual and 30 or 0 end
    local function hold()
        if timer then timer:kill(); timer=nil end
        deadline=nil
        local wait=seconds()
        if wait>0 and view.ui.page~="Search" then
            deadline=mp.get_time()+wait
            timer=mp.add_timeout(wait,function() timer=nil; view.finish() end)
        end
    end
    local function answer(fields)
        fields.id=offer.id
        send(fields)
    end
    -- Closes without an answer. Quiet leaves the whole series alone until mpv closes.
    local function finish(quiet)
        if not offer then return end
        answer({action="pick_dismiss",quiet=quiet or nil})
        offer=nil
        stage.close(view)
    end

    local function name_of(row) return row.name or row.title or "Unknown" end
    local function with_year(row)
        return name_of(row)..(row.year and row.year~="" and row.year~=0 and " ("..row.year..")" or "")
    end
    local function choose(candidate,for_all,message)
        saved={message=message,reach=for_all and "series" or "file"}
        answer({action="pick_choose",candidate=candidate,reach=saved.reach})
        offer=nil
        stage.close(view)
    end
    local function whole() return offer.series and (reach or "series")=="series" end
    local function take(row)
        if not row then return end
        choose({provider=row.provider,id=row.id},whole(),"Saved: "..with_year(row))
    end

    local formats={TV="TV",TV_SHORT="TV short",MOVIE="Film",SPECIAL="Special",OVA="OVA",ONA="ONA",MUSIC="Music video"}
    local function kind_of(row)
        if row.kind=="anime" then return formats[row.format] or "Anime" end
        return ({movie="Film",tv="TV show",recording="Song"})[row.kind] or "Title"
    end
    local function short(n)
        n=tonumber(n) or 0
        if n>=1e6 then return string.format("%.1fM",n/1e6) end
        if n>=1000 then return string.format("%.0fK",n/1000) end
        return string.format("%.0f",n)
    end
    local function as_list() return (offer.options or {}).view~="grid" end
    -- How many titles to show at first: every one that came close to the best score, but never only one or two
    -- when there are more. A fixed number can be set instead.
    local function count(rows)
        if all then return #rows end
        local fixed=(offer.options or {}).titles or 0
        if fixed>0 then return math.min(fixed,#rows) end
        local n=0
        for _,row in ipairs(rows) do if (tonumber(row.behind) or 99)<=20 then n=n+1 end end
        return math.min(#rows,math.max(3,math.min(n,6)))
    end
    local function card(row,index)
        local first=kind_of(row)
        if row.year and row.year~="" and row.year~=0 then first=first.." · "..row.year end
        local second
        if row.kind=="recording" then second=row.artist
        elseif row.kind=="anime" then
            local n=tonumber(row.episodes) or 0
            second=n>1 and n.." episodes" or row.english and row.english~=row.name and row.english~="" and row.english or nil
        else second=row.original end
        local facts={}
        if (tonumber(row.rating) or 0)>0 then facts[#facts+1]="★ "..string.format("%.0f",row.rating).."%" end
        if row.kind=="anime" and (tonumber(row.popularity) or 0)>0 then facts[#facts+1]="on "..short(row.popularity).." lists"
        elseif (tonumber(row.votes) or 0)>0 then facts[#facts+1]=short(row.votes)..(tonumber(row.votes)==1 and " rating" or " ratings") end
        if row.kind=="recording" and row.album and row.album~="" then facts={row.album} end
        local details={first}
        if second and second~="" then details[#details+1]=second end
        local match=tonumber(row.match)
        if match and #facts>0 then details[#details+1]=table.concat(facts," · ") end
        local cover=type(row.cover)=="string" and row.cover or nil
        return {label=name_of(row),details=details,badge=match and string.format("%.0f%%",match) or facts[1],
            aside=not match and facts[2] or match and "name match" or nil,cover=cover,
            kind=row.kind=="recording" and "square" or row.kind=="anime" and "poster" or "film",
            selected=index==chosen,tip=index==chosen and "Pick this one." or "Mark this one.",
            run=function() if index==chosen then take(row) else chosen=index; hold(); view.ui.draw() end end}
    end
    -- A row per title, or per two in the grid, so a long list can scroll.
    local function cards(list,id,rows,limit)
        local across=as_list() and 1 or 2
        for i=1,math.min(limit,#rows),across do
            local cells={}
            for n=i,math.min(i+across-1,limit,#rows) do cells[#cells+1]=card(rows[n],n) end
            list[#list+1]={id=id..i,label=cells[1].label,cards=true,list=as_list(),cells=cells}
        end
    end

    local function search()
        if not look.query or not look.query:match("%S") then look.state=nil; view.ui.draw(); return end
        number=number+1
        all=false
        look.id,look.state,look.rows="pick-"..number,"searching",{}
        answer({action="pick_search",provider=look.provider,query=look.query,request=look.id})
        view.ui.draw()
    end
    local function type_query()
        view.ui.memory.Search={focus=1,top=1,id="query"}
        view.ui.text("Search for a title",look.query or "",function(value)
            look.query=value
            chosen=1
            search()
        end)
    end
    local function open_search()
        local first=(offer.candidates or {})[1]
        if not look.provider then
            look.provider=first and first.provider or offer.video and "anilist" or "musicbrainz"
            if look.provider=="tvmaze" then look.provider="tmdb-tv" elseif look.provider=="wikidata" then look.provider="tmdb-movie" end
        end
        look.query=look.query or offer.label
        chosen,look.rows,look.state=1,{},nil
        view.ui.push("Search")
        hold()
        type_query()
    end

    local function reach_row(rows)
        if not (offer.series and offer.one) then return end
        local function set(value) reach=value; hold(); view.ui.draw() end
        rows[#rows+1]={id="reach",label="Remember for",tip="Where this answer is used again.",pick=set,
            run=function() set(whole() and "file" or "series") end,options={
                {label=offer.episodes and "Every episode" or "This title",value="series",selected=whole()},
                {label="This file",value="file",selected=not whole()}}}
    end

    local function rows(page)
        if not offer then return {} end
        local list={}
        if page=="Search" then
            list[1]={id="query",label=look.query and look.query~="" and look.query or "Search for a title",search=true,
                empty=not look.query or look.query=="",tip="Type a title and press Enter.",run=type_query}
            local cells={}
            for i,kind in ipairs(kinds) do
                cells[i]={label=kind[2],selected=look.provider==kind[1],tip="Look for "..kind[2]:lower().." titles.",run=function()
                    look.provider,chosen=kind[1],1
                    search()
                end}
            end
            list[2]={id="kind",label="Kind",cells=cells}
            if look.state=="searching" then list[3]={id="state",label="Searching…",plain=true,disabled=true}
            elseif look.state=="failed" then list[3]={id="state",label=look.error or "The search did not work. Try again.",plain=true,disabled=true}
            elseif look.state=="ready" and #look.rows==0 then list[3]={id="state",label="Nothing found.",plain=true,disabled=true}
            elseif look.state=="ready" then
                cards(list,"found",look.rows,all and 24 or as_list() and 5 or 4)
                reach_row(list)
                list[#list+1]={id="pick",label="Actions",cells={
                    {label="This one",primary=true,tip="Use the marked title.",run=function() take(look.rows[chosen]) end},
                    #look.rows>(as_list() and 5 or 4) and not all and {label="More",tip="Show the other titles that were found.",run=function() all=true; view.ui.draw() end} or nil}}
            end
            return list
        end
        local candidates=offer.candidates or {}
        list[1]={id="file",label=offer.file or "This file",plain=true,disabled=true}
        if #candidates==0 then
            list[2]={id="none",label=offer.looking and "Looking for titles…" or offer.personal and "Looks like a personal video." or "Nothing close was found.",plain=true,disabled=true}
        else
            cards(list,"title",candidates,count(candidates))
            reach_row(list)
        end
        local cells={}
        if #candidates>0 then cells[1]={label="This one",primary=true,tip="Use the marked title.",run=function() take(candidates[chosen]) end} end
        if #candidates>count(candidates) then cells[#cells+1]={label="More",tip="Show the other titles that came close.",run=function() all=true; hold(); view.ui.draw() end} end
        cells[#cells+1]={label=#candidates>0 and "None of these" or "Search",tip="Search for the right title.",run=open_search}
        if offer.one then
            cells[#cells+1]={label="Never this file",tip="Leave this file as its plain name: no cover, lookups or tracking.",
                run=function() choose("none",false,"This file stays unrecognized") end}
        end
        if offer.series then
            cells[#cells+1]={label=offer.episodes and "Never this series" or "Never this title",tip="Leave every file of "..(offer.label or "this title").." as its plain name.",
                run=function() choose("none",true,(offer.label or "This title").." stays unrecognized") end}
        end
        if offer.chosen then
            cells[#cells+1]={label="Automatic",tip="Forget the saved answer and let recognition decide.",
                run=function() choose(nil,true) end}
        end
        list[#list+1]={id="actions",label="Actions",cells=cells}
        return list
    end

    local function grow()
        grown=true
        hold()
        view.ui.draw()
    end
    view=stage.sheet({name="pick",quiet=true,rows=rows,
        width=function() return offer and not as_list() and 560 or 480 end,
        page_name=function(page) return page=="Search" and "Search for a title" or "Which one is this?" end,
        small=function()
            if not offer or grown then return end
            local first=(offer.candidates or {})[1]
            return {text=first and "Is this "..with_year(first).."?" or "Which title is this?",glyph="search",run=grow,tip="Show the other titles.",
                close=true,close_tip="Not now. This file is not asked about again.",actions=first and {
                    {label="Yes",primary=true,tip="Use this title.",run=function() take(first) end},
                    {label="Other",tip="Show the other titles.",run=grow}} or {{label="Choose",primary=true,run=grow}}}
        end,
        footer=function()
            if not offer or view.ui.page=="Search" then return "Back" end
            if offer.manual then return "Cancel" end
            return deadline and "Ignore · "..math.max(0,math.ceil(deadline-mp.get_time()-.01)).." s" or "Ignore"
        end,
        footer_run=function()
            if view.ui.page=="Search" then view.ui.back(); chosen=1; hold()
            else finish(not offer.manual) end
        end,
        footer_tip="Keep the best guess. This series is not asked about again until mpv closes.",
        close_tip="Not now. This file is not asked about again.",
        entered=function() if deadline then hold() end end,
        closed=function()
            if timer then timer:kill(); timer=nil end
            deadline=nil
            if offer then answer({action="pick_dismiss"}); offer=nil end
        end},2,function() return offer and (offer.options or {}).position or "bottom-right" end)
    view.finish=finish

    local M={}
    function M.offer(data)
        if not data.id then
            if offer then offer=nil; stage.close(view) end
            return
        end
        stage.update(data.theme,data.look)
        local again=offer and offer.session==data.session
        local by_hand=offer and offer.manual
        if offer and not again then offer=nil; stage.close(view) end
        offer=data
        if again then
            -- Asked for by hand while it was already there, or recognition learned more in the meantime.
            if data.manual and not by_hand then grown=true; view.ui.take_keys() end
            chosen=math.min(chosen,math.max(1,#(data.candidates or {})))
            hold()
            view.ui.draw()
            return
        end
        grown=data.manual or (data.options or {}).start~="small"
        all,reach,chosen,look=false,nil,1,{}
        view.ui.memory={}
        stage.show(view,"Titles")
        hold()
        if data.manual then view.ui.take_keys() end
        view.ui.draw()
    end
    function M.results(data)
        if not offer or data.id~=look.id then return end
        look.state,look.rows,look.error=data.state,data.results or {},data.error
        chosen=1
        view.ui.draw()
    end
    function M.open() send({action="pick_open"}) end
    -- The plugin says when a choice is stored. That message names the title and can take the choice back.
    function M.notice(message)
        if not saved or not (message=="Choice saved." or message=="Not recognized from now on.") then return false end
        local was=saved
        saved=nil
        return stage.message(was.message,{label="Undo",tip="Go back to automatic recognition.",run=function() send({action="pick_undo"}) end},"track")
    end
    M.view=view
    return M
end
