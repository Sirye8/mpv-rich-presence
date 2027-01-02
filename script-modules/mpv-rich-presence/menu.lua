-- SPDX-License-Identifier: AGPL-3.0-or-later
local here=debug.getinfo(1,"S").source:match("^@(.*[/\\])") or ""
local make_home,make_theme,make_shared=dofile(here.."home.lua"),dofile(here.."theme.lua"),dofile(here.."shared_look.lua")

return function(make_sheet, send, options, help)
    local sections={"AniList","Last.fm","Appearance","Recognition & folders","Privacy & windows","Panel look","Saved data","Updates","Diagnostics"}
    local home
    -- The page holds both sites. Its key stays "AniList", because saved settings and older releases use it.
    local function page_name(page) return page=="AniList" and "Anime lists" or page=="Match evidence" and "Why this match" or page end
    local sources={
        {"auto","Automatic"},{"anime","Anime"},{"movie-tv","Movies & TV"},{"movie","Movies"},{"tv","TV"},
        {"original","Original"},{"local","Local only"},{"tmdb-movie","TMDB movies"},{"tmdb-tv","TMDB TV"},{"tvmaze","TVmaze"},
        {"wikidata","Wikidata"},{"musicbrainz","MusicBrainz"},{"acoustid","AcoustID"},{"stream","Stream metadata"},
    }
    local snap, pending = {}, nil
    local fresh={} -- card edits that were just saved, until the next snapshot has them
    local scopes={}
    local layout = "all"
    local ui
    local themes=make_theme(options)
    local theme_names=themes.names
    local accent_names={cover="Cover, whole panel",card="Cover, now playing only",windows="Windows",theme="Theme",custom="Own color"}
    local motion_names={springy="Springy",calm="Calm",off="Off"}
    local speed_names={relaxed="Relaxed",normal="Normal",fast="Fast"}
    local blur_names={frosted="Frosted",classic="Classic",gaussian="Gaussian",box="Box"}
    local layout_names={all="All media",anime="Anime",audio="Audio",video="Video",movie="Movies",
        tv="TV",recording="Music recordings",stream="Streams"}
    local source_help={inherit="Use the inherited recognition settings.",auto="Match anime, movies, TV or music automatically.",
        anime="Use AniList for anime.",["movie-tv"]="Look for movies and TV episodes.",movie="Look for movies only.",tv="Look for TV only.",
        original="Use the original local card and AniList matching.",["local"]="Use local metadata without a new provider search.",
        ["tmdb-movie"]="Look for movies with TMDB.",["tmdb-tv"]="Look for TV with TMDB.",tvmaze="Look for TV with TVmaze.",
        wikidata="Look for movies with Wikidata.",musicbrainz="Use MusicBrainz for music tags.",acoustid="Use AcoustID for local audio fingerprints.",
        stream="Use public metadata from supported streams."}
    local layout_help={all="Use the defaults for every media type.",anime="Override the card for recognized anime.",
        audio="Override the card for local audio without a recording match.",video="Override the card for local or unmatched video.",
        movie="Override the card for recognized movies.",tv="Override the card for recognized TV episodes.",
        recording="Override the card for matched music recordings.",stream="Override the card for supported streams."}
    local appearance_edit
    local button_sites={off="Off",provider="Matched provider",custom="Custom link",anilist="AniList",
        myanimelist="MyAnimeList",tmdb="TMDB",imdb="IMDb",tvmaze="TVmaze",wikidata="Wikidata",musicbrainz="MusicBrainz",
        lastfm="Last.fm",stream="Stream page",["search-youtube"]="Search on YouTube",["search-google"]="Search on Google",
        ["anilist-profile"]="My AniList profile",["lastfm-profile"]="My Last.fm profile",
        ["myanimelist-profile"]="My MyAnimeList profile"}
    local button_site_help={off="No button in this position.",
        provider="Link to the entry that recognition matched: AniList, TMDB, TVmaze, Wikidata, MusicBrainz or the stream page.",
        custom="Your own label and public https link. Placeholders in the link are URL-encoded.",
        anilist="The matched AniList anime page.",myanimelist="The MyAnimeList page linked from the AniList entry.",
        tmdb="The matched TMDB movie or show.",imdb="The IMDb title linked from the TMDB match.",
        tvmaze="The matched TVmaze show.",wikidata="The matched Wikidata film.",musicbrainz="The matched MusicBrainz recording or release.",
        lastfm="The Last.fm track page, built from the recognized artist and title.",stream="The public YouTube or Twitch page.",
        ["search-youtube"]="A YouTube search for the title, even without a match.",["search-google"]="A Google search for the title, even without a match.",
        ["anilist-profile"]="Your connected AniList profile, for any media. Your account name becomes public on the card. Left off while AniList is not connected.",
        ["myanimelist-profile"]="Your connected MyAnimeList profile, for any media. Your account name becomes public on the card. Left off while MyAnimeList is not connected.",
        ["lastfm-profile"]="Your connected Last.fm profile, for any media. Your account name becomes public on the card. Left off while Last.fm is not connected."}
    local layout_sites={all={"anilist","myanimelist","tmdb","imdb","tvmaze","wikidata","lastfm","musicbrainz","stream"},
        anime={"anilist","myanimelist"},movie={"tmdb","imdb","wikidata"},tv={"tmdb","imdb","tvmaze"},
        recording={"lastfm","musicbrainz"},audio={"lastfm"},video={},stream={"stream"}}
    local function button_values(with_custom)
        local values={"off","provider"}
        for _,site in ipairs(layout_sites[layout] or {}) do values[#values+1]=site end
        values[#values+1]="anilist-profile"; values[#values+1]="myanimelist-profile"; values[#values+1]="lastfm-profile"
        values[#values+1]="search-youtube"; values[#values+1]="search-google"
        if with_custom then values[#values+1]="custom" end
        return values
    end
    -- Mirrors default_buttons in activity.cpp, including older button settings.
    local function button_slots(opts)
        if type(opts.button_slots)=="table" then return opts.button_slots end
        if opts.button_slots==false then opts={} end
        if opts.buttons then
            local slots={}
            for _,b in ipairs(opts.buttons) do slots[#slots+1]={site="custom",label=b.label,url=b.url} end
            return slots
        end
        if opts.button==false then return {} end
        if layout=="recording" then return {{site="lastfm",fallback="provider"}} end
        return {{site="provider"}}
    end
    local function appearance_opts()
        local opts={}
        for k,v in pairs(snap.appearance or {}) do opts[k]=v end
        local saved=opts[layout.."_layout"] or {}
        if saved.preset then opts={} end
        for k,v in pairs(saved) do opts[k]=v end
        if fresh.preset then opts={} end
        for k,v in pairs(fresh) do opts[k]=v end
        return opts
    end
    -- Placeholders that the card can fill for each media layout (see format_activity in activity.cpp).
    local layout_fields={all={"title","artist","album","episode","original","group","channel","year","plays","loved","details","state"},
        anime={"title","episode","original","group","details","state"},audio={"title","artist","album","plays","loved","details","state"},
        recording={"title","artist","album","year","plays","loved","details","state"},video={"title","details","state"},
        movie={"title","year","details","state"},tv={"title","year","details","state"},stream={"title","channel","details","state"}}
    local field_help={title="Title of the anime, film, show, song or stream.",artist="Track artist.",album="Album or release.",
        episode="Episode number used for AniList.",original="Episode number from the filename.",group="Release group.",
        channel="Stream channel.",year="Release year.",details="The card's first text line before templates.",
        state="The card's second text line before templates.",status="Playback status, such as Playing or Paused (01:23).",
        plays="Your Last.fm play count for this track. Needs a connected Last.fm account.",loved="Shows Loved when you loved this track on Last.fm.",site="Name of the site the button links to."}
    -- Pages that edit the card or show how it looks.
    local card_pages={Appearance=true,["Card preview"]=true,["Card buttons"]=true,["Button 1"]=true,["Button 2"]=true,
        ["Edit text"]=true,["Card text"]=true,["Artwork & badge"]=true,["Timer & pause"]=true,["Card links"]=true}
    local timer_names={progress="Progress",remaining="Remaining",session="Session",off="Off"}
    local text_target, search_provider
    local search_names={anilist="AniList",["tmdb-movie"]="TMDB movies",["tmdb-tv"]="TMDB TV",tvmaze="TVmaze",musicbrainz="MusicBrainz",
        myanimelist="MyAnimeList"}
    local search_help={anilist="Anime titles. Choosing a result pins its AniList ID.",
        ["tmdb-movie"]="Films from TMDB.",["tmdb-tv"]="TV shows from TMDB. A result is saved for this file.",
        tvmaze="TV shows from TVmaze, including air-date episodes.",musicbrainz="Recordings from MusicBrainz, using the file's artist tag when present."}
    local large_image_names={cover="Cover or album art",still="Episode still",mpv="mpv logo",custom="Custom image",off="Off"}
    local large_image_help={cover="The matched anime, film, show or album artwork.",
        still="The TV episode's still image from TMDB or TVmaze. Other media use the cover.",
        mpv="The mpv logo, for a card that does not show artwork from the file.",
        custom="Your own public https image link. Placeholders are URL-encoded.",off="No large image."}
    local small_image_names={status="Play and pause",provider="Matched site",off="Off"}
    local small_image_help={status="A play or pause icon that follows playback.",
        provider="The icon of the site that matched this file, such as AniList or TMDB. Unmatched files show the play or pause icon.",
        off="No small badge or badge hover text."}
    local function unknown_fields(text,extra)
        local allowed={}
        for _,name in ipairs(layout_fields[layout] or layout_fields.all) do allowed[name]=true end
        for _,name in ipairs(extra or {}) do allowed[name]=true end
        local unknown={}
        for name in (text or ""):gmatch("{([%a_][%w_]*)}") do
            if not allowed[name] then unknown[#unknown+1]="{"..name.."}" end
        end
        return unknown
    end
    -- Opens the shared text editor with a placeholder list and a check before the value is kept.
    local function edit_text(target)
        text_target=target
        ui.push("Edit text")
    end
    local function button_summary(slot)
        if not slot or slot.site=="off" then return "Off" end
        local text=button_sites[slot.site] or slot.site
        if slot.fallback and slot.fallback~="off" then text=text.." → "..(button_sites[slot.fallback] or slot.fallback) end
        return text
    end
    local edit_key
    -- Unsaved list edits, by AniList id. An anime can be playing and open from My list at once, and shares its edits.
    local drafts={}
    local function draft_of(media)
        local found=drafts[media]
        if not found then found={fields={}}; drafts[media]=found end
        return found
    end
    -- My list: what it shows, the anime that is open in the editor, and which answers are still on their way.
    local library={status="CURRENT",sort="updated",page=1,query=""}
    local picked, picked_media, library_asked, picked_asked, more_open
    local status, status_timer, search
    local search_number=0
    local filter=""
    local pending_filter=""
    local last_read
    local record
    local saved_groups={
        {"Saved profiles",{"appearance","privacy","exclude","sources","tracking","scrobbling","panel","panel-theme","panel-options","folder-filter","recognition-options","recognition-prompt","personal-videos","save-scopes","watch-retention","anilist-updates"}},
        {"Saved matches",{"choice","match","provider","tv-rule"}},
        {"Saved caches",{"cache"}},
        {"Saved AniList data",{"watch","pending","skipped","history","entry"}},
        {"Saved Last.fm data",{"lastfm-queue","lastfm-history"}},
        {"Saved MyAnimeList data",{"mal-queue"}},
    }
    local saved_categories={
        appearance={"Appearance profiles","Card appearance saved for all files, a folder, or a file. Removing a profile restores the inherited layout."},
        privacy={"Sharing profiles","Full, generic, or hidden Discord settings saved for a scope. Removing a restriction keeps currently open files protected."},
        exclude={"Exclusions","Folders or files blocked from sharing, lookup and tracking. Removing a rule keeps currently open files protected."},
        sources={"Recognition rules","Media type or provider choices saved for a file, folder or all files."},
        tracking={"Tracking preferences","AniList mode, threshold and Ask preferences saved for each scope. Watch history has its own category."},
        panel={"Panel settings","The saved panel position and optional Discord pin handoff. Clearing this record uses the default for each."},
        ["panel-theme"]={"Panel theme","The saved panel palette, opacity and blur. Clearing this record restores Frosted glass."},
        ["panel-options"]={"Panel options","Density, size, place, motion and the order of the first page. Clearing this record restores the defaults."},
        ["save-scopes"]={"Saved scope selections","The Save for choice remembered separately by each settings page. Clearing it restores each page's initial choice."},
        ["anilist-updates"]={"AniList update settings","Whether progress jumps are sent one episode at a time, whether start and finish dates are filled in, whether completion asks for a score, which list is tracked, the score format, and how Review now handles updates already on AniList or changed there. Clearing it restores the defaults."},
        ["watch-retention"]={"Watch retention settings","The number of months local watch records are kept without playback activity. Clearing it restores the three-month default."},
        ["folder-filter"]={"Folder filter override","The saved folder filter mode or list. Removing it restores both values from rich-presence.conf."},
        ["recognition-options"]={"Optional recognition settings","Clear the switches for conditional TV folder rules and local metadata files. Saved rules and the sidecar files stay available."},
        ["recognition-prompt"]={"Not-sure prompt settings","When and where the prompt asks which title a file is. Clearing it restores the defaults."},
        ["personal-videos"]={"Personal video settings","What happens with personal videos, and the folders you marked as personal. Clearing it restores the defaults."},
        choice={"Saved choices","Titles you picked for a file or a series, and names you chose to leave unrecognized."},
        ["tv-rule"]={"TV folder rules","Saved series identities and approved filename titles for an exact folder. Removing a folder record removes its rules. File-specific matches stay available."},
        match={"AniList corrections","Pinned AniList IDs, episode offsets and non-anime flags. Open a record to remove individual fields."},
        provider={"Other provider matches","Pinned movie, TV and music metadata. Clearing a match returns the scope to automatic lookup or its chosen provider."},
        cache={"Metadata cache","Temporary provider responses. Clearing them makes the player fetch metadata again when needed."},
        watch={"Episode timers","Real playback time for each episode and viewing cycle. Clearing a timer also clears its pending and skipped updates."},
        pending={"Pending proposals","Eligible episode updates waiting for review. Clearing these removes local proposals."},
        skipped={"Skipped episodes","Local decisions to skip an episode's update. Clearing a skip lets the episode qualify again."},
        history={"Completed updates","Local records of progress already accounted for. Your remote AniList progress is stored separately."},
        scrobbling={"Scrobbling preferences","Last.fm scrobbling choices saved for all files, a folder or a file."},
        ["mal-queue"]={"Waiting MyAnimeList updates","Progress waiting to reach MyAnimeList, for example while offline. Clearing it means those updates are never sent."},
        ["lastfm-queue"]={"Queued scrobbles","Scrobbles waiting to reach Last.fm, for example while offline. Clearing them means those plays are never sent."},
        ["lastfm-history"]={"Recent scrobbles","The local list of the last 20 scrobbles and their status. Your Last.fm profile is not changed."},
        entry={"Cached list entries","The last local copy of AniList progress and status. The player refreshes it from AniList when needed."},
    }
    local function category_for(page)
        if page=="Saved choices" or page=="Saved choice" then return "choice" end
        for key,category in pairs(saved_categories) do
            if page=="Saved: "..category[1] then return key end
        end
    end
    -- Why this match, in plain words.
    local compared={index=1}
    local reasons={matched="The name and what is known about the file fit best",isrc="The recording code in its tags",
        ["nothing found"]="No service knows a title like this name",["best guess too weak"]="Titles were found, but none fits well enough",
        ["two different titles fit equally well"]="Two different titles fit equally well",extra="A special or extra",
        ["film or show"]="A film or show with this name fits",["fits better than the anime"]="It fits better than the anime with this name",
        ["several artists have this song"]="Several artists have a song with this name",
        ["you picked it"]="You picked it",["extra or clip"]="An extra or a clip, not the title itself"}
    -- What a point stands for: when it helps, and when it counts against the title.
    local point_words={title={"The name fits","The name does not fit"},rank={"High in the search results","Low in the search results"},
        known={"Many people know it","Hardly anyone knows it"},popularity={"Popular","Not popular"},
        year={"The year fits","The year is different"},length={"The length fits","The length does not fit"},
        episode={"The episode title fits","It has no such episode"},artist={"The artist fits","The artist is different"},
        album={"The album fits","The album is different"},version={"The version fits","Another version, such as live or a remix"},
        others={"All artists fit","Only one of several artists fits"},kind={"The kind of title fits","The kind of title does not fit"},
        signs={"The symbols in the name fit","The symbols in the name differ"},format={"The format in the name fits","Another format than the name says"},
        unreleased={"Already out","Not out yet"},season={"The season fits","Another season"},
        words={"All words are in its name","Some words are missing from its name"},
        style={"Named like an anime release","Named like a film or show release"}}
    local function text_or(value) return type(value)=="string" and value~="" and value or nil end
    local function title_name(title)
        local name=text_or(title.name) or text_or(title.title) or "Unknown title"
        if title.kind=="recording" and text_or(title.artist) then name=title.artist.." - "..name end
        local year=tostring(title.year or "")
        return year:match("^%d%d%d%d$") and name.." ("..year..")" or name
    end
    local function cover_kind(title) return title.kind=="recording" and "square" or title.kind~="anime" and "film" or nil end
    -- What a saved choice covers.
    local function choice_reach(scope)
        if scope:match("^file:") then return "This file only" end
        if scope:match("^song:") then return "This song" end
        if scope:match("^title:") then return "This title in any folder" end
        local season=scope:match("|(%d+)$")
        return season and scope:match("|[^|]*|%d+$") and "Season "..season or "Every episode"
    end
    local function absolute(path) return path:match("^%a:[/\\]") or path:match("^%a:$") or path:match("^[/\\][/\\]") or path:sub(1,1)=="/" end
    local panel_positions={"config","top-left","top-center","top-right","bottom-left","bottom-center","bottom-right"}
    local config_position="top-left"
    for _,position in ipairs(panel_positions) do
        if position~="config" and position==options.panel_position then config_position=position end
    end
    local function clock_time(ms)
        return ms and ms>0 and os.date("%d %b, %H:%M:%S",math.floor(ms/1000)) or "Not recorded"
    end
    local function duration(seconds)
        local n=math.floor(seconds)
        if n<3600 then return string.format("%02d:%02d",math.floor(n/60),n%60) end
        return string.format("%d:%02d:%02d",math.floor(n/3600),math.floor(n/60)%60,n%60)
    end
    local list_status_labels={CURRENT="Watching",PLANNING="Planning",PAUSED="Paused",DROPPED="Dropped",
        COMPLETED="Completed",REPEATING="Rewatching"}
    -- A Tracking list of MyAnimeList alone uses its names for the same statuses.
    local mal_status_labels={CURRENT="Watching",PLANNING="Plan to watch",PAUSED="On hold",DROPPED="Dropped",
        COMPLETED="Completed",REPEATING="Rewatching"}
    local list_names={anilist="AniList",myanimelist="MyAnimeList",both="Both"}
    local score_formats={account="Same as my AniList account",POINT_100="100 points",POINT_10_DECIMAL="10 points with decimals",
        POINT_10="10 points",POINT_5="5 stars",POINT_3="3 smileys"}
    local smileys={"Sad :(","Neutral :|","Happy :)"}
    local priorities={[0]="Low","Medium","High"}
    local function score_text(format,value)
        if not value or value==0 then return "Not scored" end
        if format=="POINT_100" then return value.." / 100" end
        if format=="POINT_10_DECIMAL" then return string.format("%.1f / 10",value) end
        if format=="POINT_5" then return value==1 and "1 star" or value.." stars" end
        if format=="POINT_3" then return smileys[value] or tostring(value) end
        return value.." / 10"
    end
    -- Mirrors to_raw and mal_score in listsync.py, to show what MyAnimeList will get.
    local function mal_score(format,value)
        if value==0 then return 0 end
        local raw=format=="POINT_100" and value or format=="POINT_5" and value*20
            or format=="POINT_3" and ({35,60,85})[value] or value*10
        return math.max(1,math.floor(raw/10+.5))
    end
    -- Progress in words. A slash with two numbers reads like a date.
    local function progress_text(progress,total)
        progress,total=progress or 0,total or 0
        if total<=0 then return progress==0 and "Not started" or progress.." watched" end
        if progress>=total then return total==1 and "Watched" or "All "..total.." episodes" end
        return progress.." of "..total
    end
    local undo_names={progress="episodes",status="status",["repeat"]="rewatches",raw="score",startedAt="start date",
        completedAt="finish date",notes="notes",private="private",hiddenFromStatusLists="status lists",favourite="favourite",
        priority="priority",tags="tags"}
    local function undo_text(change,labels)
        if change.removed then return "Removed "..change.title end
        if change.added then return "Added "..change.title end
        -- Names come first, so the text ends with a new value when there is one.
        local parts,moves={},{}
        for _,key in ipairs({"progress","status","raw","repeat","startedAt","completedAt","notes","private","hiddenFromStatusLists",
            "favourite","priority","tags"}) do
            local was,now=(change.before or {})[key],(change.after or {})[key]
            if was~=nil then
                if key=="progress" then moves[#moves+1]="episode "..was.." → "..tostring(now)
                elseif key=="status" then moves[#moves+1]=(labels[was] or "?").." → "..(labels[now] or "?")
                else parts[#parts+1]=undo_names[key] end
            end
        end
        for _,key in ipairs(change.names or {}) do parts[#parts+1]=undo_names[key] end
        for _,move in ipairs(moves) do parts[#parts+1]=move end
        return change.title.." · "..table.concat(parts,", ")
    end
    local function mal_alone() return (snap.account or {}).site=="myanimelist" end
    -- With MyAnimeList as the only list, its pages say MyAnimeList instead of AniList.
    local list_pages={AniList=true,["My list"]=true,["Edit entry"]=true,["Pending updates"]=true,["Now playing"]=true,["Disconnect account"]=true,Menu=true}
    local function site_words(value)
        if type(value)=="string" then return (value:gsub("AniList","MyAnimeList")) end
        if type(value)~="table" then return value end
        local result={}
        for k,v in pairs(value) do result[k]=site_words(v) end
        return result
    end
    local tracking_mode_labels={off="Off",manual="Manual",ask="Ask",auto="Auto"}
    local ask_timing_labels={threshold="At threshold",["end"]="End of episode",leave="Before leaving"}
    local ask_positions={"top-right","top-center","top-left","bottom-right","bottom-center","bottom-left"}
    local leave_positions={"center","top-right","top-center","top-left","bottom-right","bottom-center","bottom-left"}
    local function copy(t) local r={}; for k,v in pairs(t or {}) do r[k]=v end; return r end
    -- Where colours outside the saved theme come from: Windows, and the artwork on the card.
    local function around()
        local image=(snap.card or {}).large_image
        return {system=snap.system,cover=type(image)=="string" and image or nil}
    end
    local function panel_theme() return themes.colors(snap.panel_theme,snap.panel_options,around()) end
    options.panel_theme=function(saved,look,beside) return themes.colors(saved,look,beside,"prompts") end
    -- How the panel and the prompts move, from the saved options.
    options.motion_of=function(saved)
        local given=options.link and options.link.look(saved)
        local whole=given and given.whole
        if whole then
            return {style=given.motion,speed=given.speed,springs=whole.springs,magnetic=saved.magnetic,
                lift=whole.pointer~="off",lean=whole.pointer=="full"}
        end
        return {style=given and given.motion or saved.motion,speed=given and given.speed or saved.speed,magnetic=saved.magnetic,lift=saved.lift}
    end
    local function request(action,fields)
        local r=fields or {}; r.action=action; r.session=snap.session; send(r)
    end
    local reset_look,keep_look
    local function save_options(values) request("apply",{category="panel-options",values=values}) end
    -- What was changed, in the words of the row that changed it.
    local function changed_name(page)
        if page=="Edit home" then return "Home page" end
        local mem=ui.memory and ui.memory[ui.page]
        local id=mem and tostring(mem.id or "") or ""
        return id~="" and page~="Confirm" and not id:match("^Confirmation") and id:gsub(" #%d+$","") or page_name(page)
    end
    local function refresh()
        request("snapshot",{nonce="menu",page=ui.page,records=category_for(ui.page)})
    end
    local function service(op,args)
        args=args or {}; args.op=op
        args.account=(snap.account or {}).generation
        args.notice_page=args.notice_page or ui.page
        request("service",{job=args})
    end
    local function read_library(changes)
        for key,value in pairs(changes or {}) do library[key]=value end
        if changes and not changes.page then library.page=1 end
        library_asked=true
        service("list-read",{status=library.status,sort=library.sort,page=library.page,query=library.query,
            refresh=changes and changes.refresh or nil,notice_page="My list"})
        library.refresh=nil
    end
    local function open_entry(key)
        picked,picked_media,picked_asked,more_open=key,nil,key~=nil,false
        if ui.memory then ui.memory["Edit entry"]=nil end
        ui.push("Edit entry")
        if key then service("list-open",{key=key}) end
    end
    local function start_search(provider,query,scope,identifier,saved_choice)
        search_number=search_number+1
        search={id=tostring(search_number),provider=provider,query=query,session=snap.session,scope=scope,identifier=identifier,choice=saved_choice}
        service("search",{provider=provider,query=query,identifier=identifier,request=search.id,notice_page="Search results"})
        if ui.page~="Search results" then ui.push("Search results") else ui.draw() end
    end
    local function clear_notice()
        if status_timer then status_timer:kill(); status_timer=nil end
        status=nil
    end
    local function notice(message,page)
        if page and page~="" and page~=ui.page then return end
        clear_notice()
        status=message
        status_timer=mp.add_timeout(3.5,function()
            status,status_timer=nil,nil
            ui.draw()
        end)
        ui.draw()
    end
    local function confirm(label,fn)
        pending={label=label,run=fn,session=snap.session,account=(snap.account or {}).generation}
        ui.push("Confirm")
    end
    local function scope_available(scope)
        return scope=="global" or (scope=="folder" and snap.has_local_folder)
            or (scope=="file" and snap.has_file)
    end
    local function get_scope(page)
        if page=="Search results" then return search and search.scope or "file" end
        return scopes[page] or (snap.save_scopes or {})[page]
            or (page=="Recognition & folders" and snap.has_file and "file" or "global")
    end
    local function require_scope(scope)
        if scope_available(scope) then return true end
        notice(scope=="folder" and "Open a local file to use the Folder scope." or "Open media to use the File scope.")
    end
    -- Folder previews count media below the folder once, up to a limit, and reuse the result.
    local folder_counts={}
    local media_extensions={}
    for ext in ("mkv mp4 avi webm mov m4v ts m2ts wmv flv mpg mpeg ogv flac mp3 m4a ogg opus wav aac wma alac ape wv"):gmatch("%S+") do media_extensions[ext]=true end
    -- The walk runs on the player thread, so it stops after 1,000 media files or 300 folders and
    -- reports a lower bound. A network share or a huge library would otherwise freeze playback.
    local function media_files(folder)
        local known=folder_counts[folder]
        if known then return known[1],known[2] end
        local utils=require("mp.utils")
        local count,read,pending=0,0,{{folder,0}}
        while #pending>0 and count<1000 and read<300 do
            local entry=table.remove(pending)
            local dir,level=entry[1],entry[2]
            read=read+1
            for _,name in ipairs(utils.readdir(dir,"files") or {}) do
                local ext=name:match("%.([^.]+)$")
                if ext and media_extensions[ext:lower()] then count=count+1 end
            end
            if level<4 then
                for _,name in ipairs(utils.readdir(dir,"dirs") or {}) do pending[#pending+1]={utils.join_path(dir,name),level+1} end
            end
        end
        local partial=#pending>0 or count>=1000
        folder_counts[folder]={math.min(count,1000),partial}
        return math.min(count,1000),partial
    end
    -- Where the active setting came from, in plain words.
    local function rule_from(scope)
        return scope=="file override" and "This file" or scope=="folder profile" and "This folder"
            or scope=="global" and "All media" or "rich-presence.conf"
    end
    -- Sharing works, needs fixing, or is waiting. Other reasons, such as a private session, are choices.
    local function sharing_state(reason)
        reason=reason or "Waiting"
        if reason=="Sharing" then return "ok" end
        if reason:match("^Saved data") or reason:match("application ID") then return "error" end
        if reason:match("^Waiting") then return "warn" end
    end
    -- Card edits are saved as they are made, like every other setting.
    local function save_card(values,replace)
        local target=get_scope("Appearance")
        if not require_scope(target) then return false end
        for key,value in pairs(values) do fresh[key]=value end
        request("apply",{category="appearance",scope=target,replace=replace and layout=="all",
            values=layout=="all" and values or {[layout.."_layout"]=values}})
        return true
    end
    appearance_edit=function(key,value) return save_card({[key]=value,custom=true}) end
    local function pick(page) ui.push(page) end
    local function rows(page)
        local list={}
        local scope=get_scope(page)
        local function apply(cat,values,target)
            target=target or scope
            if not require_scope(target) then return false end
            request("apply",{category=cat,values=values,scope=target})
            refresh()
            return true
        end
        local function row(label,fn,primary,adjust,id)
            list[#list+1]={label=label,run=fn,primary=primary,adjust=adjust,disabled=not fn,
                id=id or label:match("^(.-)   ") or label,tip=help(label,page,fn~=nil,nil,nil,id)}
            return list[#list]
        end
        -- Rows that open another page get a chevron. Other runnable rows read as actions.
        local function opens(item) item.opens=true; return item end
        -- A small group label. More space above it than between rows separates the groups.
        local function heading(text) list[#list+1]={heading=true,label=text,disabled=true} end
        -- Read-only values with a meaning get a colored dot: ok, warn or error.
        local function state_row(label,value,state,id)
            local item=row(label.."   "..value,nil,false,nil,id or label)
            item.status=state
            return item
        end
        local function link(label,url,description,detail,id)
            local item=row(label.."   "..(detail or url),function() options.open_url(url) end,false,nil,id)
            item.link=true
            item.tip=description.." Click or press Enter to open "..(detail and url.." " or "").."in your default browser."
        end
        local function choice(label,values,current,fn,display,names,available,descriptions)
            local tip=help(label,page,true,values,current)
            local entries={}
            for i,value in ipairs(values) do
                local option=tip.options[i]
                local name=(names or {})[value] or option.label
                local disabled=available and not available(value)
                local detail=(descriptions or {})[value] or option.detail
                if disabled then detail=detail..(value=="folder" and " Open a local file to use this scope." or " Open media to use this scope.") end
                entries[i]={label=name:sub(1,1):upper()..name:sub(2),value=value,selected=value==current,
                    detail=detail,disabled=disabled}
                option.label,option.detail=entries[i].label,detail
            end
            local item=row(label.."   "..(display or (names or {})[current] or tostring(current)),
                function() ui.choose(label,entries,fn) end)
            item.dropdown,item.tip=true,tip
            -- The panel shows a few short choices side by side, unless the current one has a name of its own.
            if not display or display==(names or {})[current] then item.options,item.pick=entries,fn end
            return item
        end
        local function switch(label,v,fn)
            local value=v and "On" or "Off"
            local item=row(label.."   "..value,fn)
            item.toggle=v
            item.tip=help(label,page,true,{"On","Off"},value)
            return item
        end
        -- Shown while progress is sent one episode at a time, with a way to stop after the current one.
        local function step_rows()
            local steps=snap.step_progress or {}
            if not steps.target then return end
            local name=(steps.title and steps.title~="") and steps.title.." · " or ""
            row("Updating AniList   "..name.."episode "..steps.step.." of "..steps.target,nil,false,nil,"Updating AniList")
            row("Cancel update",function() request("cancel_steps"); refresh() end)
        end
        local function scope_row()
            heading("Saved settings")
            choice("Save for",{"global","folder","file"},scope,function(v)
                scopes[page]=v
                request("apply",{category="save-scopes",values={[page]=v},scope="global"})
                refresh()
            end, nil, {global="Global",folder="Folder",file="File"},scope_available)
        end
        local function toggle(label,key,default)
            local v=fresh[key]
            local opts=snap.appearance or {}
            if v==nil and layout~="all" then v=(opts[layout.."_layout"] or {})[key] end
            if v==nil then v=opts[key] end
            if v==nil then v=default end
            switch(label,v,function() appearance_edit(key,not v); refresh() end)
        end
        local account=snap.account or {}
        local answer=snap.service or {}
        if (answer.context and answer.context~=snap.session) or (answer.generation and answer.generation~=account.generation) then answer={} end
        local entry=answer.entry
        local valid_entry=entry and entry.media==snap.match and entry.viewer==account.id and entry.session==snap.session
        local function submit_progress(target)
            local message=account.name.." · "..snap.title.." · "..entry.progress.." → "..target
            if not entry.id then message="Create entry · "..message end
            if target>entry.progress+1 then message="Episode gap · "..message end
            local base=copy(entry)
            confirm(message,function() service("write",{base=base,target=target}) end)
        end
        local card=snap.card or {}
        local tracking=snap.tracking or {}
        local updates=snap.anilist_updates or {}
        local function save_update(values) request("apply",{category="anilist-updates",values=values,scope="global"}); refresh() end
        local alone=mal_alone()
        local site=alone and "MyAnimeList" or "AniList"
        local list_status_labels=alone and mal_status_labels or list_status_labels
        local mal_account=(snap.mal or {}).account or {}
        local both=not alone and account.id and mal_account.name and updates.list~="anilist"
        local details=valid_entry and type(answer.details)=="table" and answer.details.media==snap.match and answer.details or nil
        local other=both and valid_entry and type(answer.other)=="table" and answer.other or nil
        local score_format=alone and "POINT_10" or updates.score_format~="account" and updates.score_format
            or account.score_format or "POINT_10"
        -- Covers come from the list sites, so a card image that was chosen for Discord is not used here.
        local function playing_cover()
            local image=type(card.large_image)=="string" and card.large_image or ""
            return details and details.cover or image:match("^https://s4%.anilist%.co/") and image
                or image:match("^https://cdn%.myanimelist%.net/") and image or nil
        end
        -- An anime as a cover, its title and how far it is. Its button records the next episode.
        local function media_row(id,item,open,step)
            local detail=progress_text(item.progress,item.total)..(item.note and " · "..item.note or "")
            local found=row(id.."   "..detail,open,false,nil,id)
            found.media={cover=item.cover,title=item.title,detail=detail,progress=item.progress,total=item.total,
                step=step,step_tip=step and "Record episode "..(item.progress+1).." on your list now. Undo takes it back."}
            found.span,found.opens=2,open~=nil
            return found
        end
        local function can_step(item)
            local left=(item.total or 0)==0 or item.progress<item.total
            return left and item.status and not (item.status=="REPEATING" and item.total>0 and item.progress+1>=item.total)
        end
        local function playing_row()
            local item={title=snap.title,progress=entry.progress,total=snap.total or 0,status=entry.status,cover=playing_cover(),
                note=(entry.id and (list_status_labels[entry.status] or entry.status) or "Not on your list")..(answer.offline and " · Offline" or "")}
            if not entry.id then item.progress=0 end
            return media_row("List entry",item,function() open_entry() end,entry.id and can_step(item) and function()
                service("list-step",{base=copy(entry),progress=entry.progress})
            end or nil)
        end
        local change=type(answer.undo)=="table" and answer.undo or nil
        local function undo_change()
            local where=both and "AniList and MyAnimeList" or site
            local function run() service("undo",{change=change.id}) end
            if change.removed then
                confirm("Put "..change.title.." back on "..where.."? Its progress, score, dates and notes return. Custom lists and advanced scores do not.",run)
            elseif change.added then confirm("Take "..change.title.." off "..where.." again?",run)
            else run() end
        end
        local function undo_row()
            if not change then return end
            local text=undo_text(change,list_status_labels)
            row("Undo last change   "..text,undo_change).change=text:find(" → ",1,true)~=nil
        end
        local function review_update(prop,from_list)
            local base=prop.base or {}
            local episode=tostring(prop.episode)
            local progress=tostring(prop.before).." → "..episode
            local action="Update episode "..episode
            if prop.repeat_count then action=prop.start_rewatch and "Record completed rewatch" or "Finish rewatch"
            elseif prop.start_rewatch then action="Start rewatch and record episode "..episode
            elseif prop.status=="REPEATING" then action="Resume rewatch and update"
            elseif prop.status=="COMPLETED" then action="Mark as completed"
            elseif prop.status=="CURRENT" then action=base.id and "Update and switch to Watching" or "Add to Watching and update" end
            local function submit(keep)
                local message=(account.name or site).." · "..((prop.title and prop.title~="") and prop.title or snap.title or "Anime")
                    .." · "..progress
                if prop.status and not keep then
                    message=message.." · "..(list_status_labels[base.status] or "Not on your list")
                        .." → "..list_status_labels[prop.status]
                elseif keep then
                    message=message.." · Keep "..(list_status_labels[base.status] or base.status).." for later updates"
                end
                if prop.repeat_count then
                    message=message.." · Rewatches "..(base["repeat"] or 0).." → "..prop.repeat_count
                end
                if prop.start_rewatch and prop.episode<prop.before then message=message.." · Reset progress for a new rewatch"
                elseif prop.episode>prop.before+1 then
                    message=message..((snap.anilist_updates or {}).step==false and " · Episode gap"
                        or " · Records episodes "..(prop.before+1).." to "..prop.episode.." one at a time")
                end
                confirm(message,function()
                    if from_list then service("apply-pending",{proposal=prop.key,revision=prop.revision,keep_status=keep})
                    else service("accept",{proposal=prop.key,keep_status=keep}) end
                end)
            end
            row(action.."   "..progress,function() submit(false) end,true).change=true
            if prop.status=="CURRENT" and base.id then
                row("Update progress only   "..progress,function() submit(true) end).change=true
            end
        end
        if page=="Menu" then
            local playing=snap.match and snap.match>0 and valid_entry and account.name and playing_row() or nil
            if playing then list[#list]=nil end
            home.rows(list,row,opens,heading,playing)
        elseif page=="Edit home" then home.edit_rows(list,row)
        elseif page=="Confirm" then
            -- Keep the entire target visible, including long folder names and titles.
            local text=pending and pending.label or "Action expired"
            local width=ui.text_columns()
            local line,units,index="",0,0
            local function add_line()
                index=index+1
                row(line,nil,false,nil,"Confirmation "..index).plain=true
                line,units="",0
            end
            for word in text:gmatch("%S+") do
                local length=0
                for ch in word:gmatch("[%z\1-\127\194-\244][\128-\191]*") do length=length+(#ch>2 and 2 or 1) end
                if units>0 and units+length+1>width then add_line() end
                if units>0 then line=line.." "; units=units+1 end
                if length<=width then line=line..word; units=units+length
                else
                    for ch in word:gmatch("[%z\1-\127\194-\244][\128-\191]*") do
                        local size=#ch>2 and 2 or 1
                        if units+size>width then add_line() end
                        line=line..ch; units=units+size
                    end
                end
            end
            if line~="" then add_line() end
            row("Confirm",function()
                local p=pending; pending=nil; ui.back()
                if p and p.session==snap.session and p.account==account.generation then p.run() else notice("Context changed. Review the action again.") end
            end,true)
            row("Cancel",ui.back)
        elseif page=="Now playing" then
            row("Discord   "..(snap.reason or "Waiting for mpv"))
            step_rows()
            row("Activity   "..(card.type or "").." "..(card.name or ""))
            if card.details and card.details~=card.name then row("Details   "..card.details) end
            if card.state and card.state~=card.name then row("State   "..card.state) end
            if snap.match and snap.match>0 and valid_entry and account.name then
                playing_row()
                if entry.id and snap.watch_episode and tonumber(snap.episode) and tonumber(snap.episode)>entry.progress+1 then
                    row(snap.film and "Mark film watched" or "Mark current episode watched",function() submit_progress(tonumber(snap.episode)) end)
                end
            end
            if #(snap.pending or {})>0 then
                opens(row("Pending updates   "..#snap.pending,function() pick("AniList"); ui.push("Pending updates") end))
            end
            local lastfm_now=snap.lastfm or {}
            local listen_now=lastfm_now.listen or {}
            if listen_now.track and (listen_now.identity or {})[1]==snap.session then
                local progress=listen_now.scrobbled and "Scrobbled" or listen_now.point and
                    (duration(listen_now.credited or 0).." of "..duration(listen_now.point)) or "Too short to scrobble"
                opens(row("Last.fm   "..progress,function() pick("Last.fm") end,false,nil,"Last.fm status"))
            end
            opens(row("Why this match?",function() ui.push("Match evidence") end))
            if snap.fingerprint_available then
                row("Fingerprint this file",function() start_search("acoustid") end)
            end
            opens(row("View outgoing card",function() ui.push("Card preview") end))
            row("Pick the title",snap.has_file and options.pick_title or nil)
            opens(row("Correct match",function() pick("Recognition & folders") end))
            if snap.allowed and (snap.match or 0)>0 then
                row("Correct episode",function()
                    local id, session, total=snap.match, snap.session, snap.total or 0
                    ui.text("Episode number on this AniList entry",snap.episode or "",function(s)
                        if session~=snap.session or id~=snap.match then return end
                        local number=tonumber(s)
                        if not number or number~=math.floor(number) or number<1 or number>9999 or
                            (total>0 and number>total) then
                            return notice("Enter a whole episode number within the AniList entry.")
                        end
                        confirm("Use AniList episode "..number.." for this file? Saved watch time stays with its original episode.",function()
                            if snap.match==id then apply("match",{id=id,episode=number,not_anime=false},"file") end
                        end)
                    end)
                end)
            end
            local lastfm_state=snap.lastfm or {}
            local listening=(lastfm_state.listen or {}).track
            if (lastfm_state.account or {}).name and listening and ((lastfm_state.listen or {}).identity or {})[1]==snap.session then
                local loved=(lastfm_state.track or {}).loved
                row(loved and "Remove love on Last.fm" or "Love on Last.fm",function()
                    service(loved and "lastfm-unlove" or "lastfm-love"); refresh()
                end,false,nil,"Love on Last.fm")
            end
            if (tonumber(snap.hidden_seconds) or 0)>0 then
                row("Resume Discord now",function() request("hide_minutes",{minutes=0}); refresh() end)
            elseif not snap.hidden_until_exit then
                row("Hide Discord for 1 hour",function() request("hide_minutes",{minutes=60}); refresh() end)
            end
            row(snap.hidden_file and "Share this file" or "Hide this file",function() request("hide_file"); refresh() end)
            row("Use this window for Discord",function() request("claim"); refresh() end)
            if snap.match and snap.match>0 and not valid_entry then opens(row("View AniList progress",function() pick("AniList") end)) end
        elseif page=="Match evidence" then
            local why=snap.why or {}
            local titles=why.candidates or {}
            if why.reason and why.reason~="" then
                local reason=reasons[why.reason] or why.reason:gsub(", shown but not counted$",". Shown, but not counted on your list"):gsub("^%l",string.upper)
                row("Reason   "..reason,nil,false,nil,"Reason").tip=reason
                if #titles>0 and not why.chosen then
                    row("How sure   "..(({[0]="Sure","Real doubt","Some doubt","A little doubt"})[why.doubt or 0] or "Sure"),nil,false,nil,"How sure").tip=
                        "How close the other titles came. The Not-sure prompt settings decide from which level on you are asked."
                end
            end
            if #titles>0 then
                if compared.session~=snap.session or not titles[compared.index] then compared={session=snap.session,index=1} end
                heading("Titles that were compared")
                for i,title in ipairs(titles) do
                    local behind=tonumber(title.behind) or 0
                    local detail=(title.match and string.format("Name fits %.0f%% · ",title.match) or "")
                        ..(i==1 and "best" or behind<.5 and "just as good" or string.format("%.0f",behind)..(math.floor(behind+.5)==1 and " point" or " points").." behind")
                    local item=row(title_name(title).."   "..detail,function() compared.index=i; ui.draw() end,false,nil,"Title "..i)
                    item.media={cover=text_or(title.cover),title=title_name(title),detail=detail,kind=cover_kind(title)}
                    item.span,item.tip=2,"Show what spoke for and against this title."
                end
                local title=titles[compared.index]
                heading("Points for "..title_name(title))
                local points,sum=copy(title.points or {}),0
                table.sort(points,function(a,b) return math.abs(a.points)>math.abs(b.points) end)
                for _,point in ipairs(points) do
                    sum=sum+point.points
                    local words=point_words[point.name] or {point.name,point.name}
                    local item=row((point.points<0 and words[2] or words[1]).."   "..string.format("%+.0f",point.points),nil,false,nil,"Point "..point.name)
                    item.status=point.points<0 and "warn" or "ok"
                    item.tip="Read only. "..(point.points<0 and "Points taken off this title." or "Points given to this title.")
                end
                if #points==0 then row("Reached through another season or a saved id",nil,false,nil,"No points")
                else row("Together   "..string.format("%.0f",sum),nil,false,nil,"Together").tip="Read only. The title with the most points is used." end
            end
            heading("Rules")
            row("Recognition   "..(snap.recognition_status or "Waiting"))
            row("Provider   "..(snap.provider or "local"))
            row("Recognition set by   "..rule_from(snap.source_scope))
            row("Match set by   "..(why.chosen and "Your saved choice" or (snap.match_scope or "configuration")=="configuration" and "Automatic recognition" or rule_from(snap.match_scope)))
            if snap.episode_review and snap.episode_review~="" then row("Review reason   "..snap.episode_review) end
            local names={kind="Media kind",title="Title",year="Year",season="Season",episode="Episode",tmdb="TMDB ID",imdb="IMDb ID"}
            for _,key in ipairs({"kind","title","year","season","episode","tmdb","imdb"}) do
                local file=(snap.metadata_origin or {})[key]
                if file then row(names[key].."   from "..file,nil,false,nil,"Metadata "..key).tip="Read only. This field came from a local metadata file beside the media." end
            end
        elseif page=="Card preview" then
            row("Activity   "..(card.type or "").." "..(card.name or ""))
            for _,field in ipairs({{"Details","details"},{"State","state"},{"Artwork","large_image"},{"Artwork tooltip","large_text"},
                {"Badge","small_image"},{"Badge tooltip","small_text"},{"Compact status","compact"},
                {"Artwork link","large_url"},{"Details link","details_url"},{"State link","state_url"}}) do
                local value=card[field[2]]
                if value then
                    if type(value)=="string" and value:match("^https?://") then
                        link(field[1],value,"This URL is part of the outgoing Discord card.")
                    else row(field[1].."   "..value) end
                end
            end
            for i,button in ipairs(card.buttons or {}) do
                link(button.label,button.url,"This button label and URL appear on the Discord card.",nil,"Public button "..i)
            end
        elseif page=="Card buttons" then
            local slots=button_slots(appearance_opts())
            for i=1,2 do
                local n=i
                opens(row("Button "..n.."   "..button_summary(slots[n]),function() ui.push("Button "..n) end))
            end
            row("Restore default buttons",function()
                appearance_edit("button_slots",false); refresh(); ui.back()
            end)
        elseif page=="Button 1" or page=="Button 2" then
            local n=tonumber(page:sub(-1))
            local slots=button_slots(appearance_opts())
            local slot=copy(slots[n] or {site="off"})
            local function store(changes)
                local list={copy(slots[1] or {site="off"}),copy(slots[2] or {site="off"})}
                for k,v in pairs(changes) do slot[k]=v end
                if slot.label=="" then slot.label=nil end
                if slot.site~="custom" then slot.url=nil end
                if slot.fallback=="off" then slot.fallback=nil end
                list[n]=slot
                if list[2].site=="off" then list[2]=nil end
                appearance_edit("button_slots",list)
                refresh()
            end
            choice("Site",button_values(true),slot.site or "off",function(v) store({site=v}) end,nil,button_sites,nil,button_site_help)
            if slot.site~="off" then
                local default=slot.site and slot.site:match("^search%-") and "Search on {site}"
                    or slot.site and slot.site:match("%-profile$") and "My {site}" or "View on {site}"
                row("Label   "..(slot.label or default),function()
                    edit_text({label="Label",value=slot.label or default,limit=32,extra={"site"},
                        save=function(v) store({label=v~=default and v or ""}) end})
                end)
            end
            if slot.site=="custom" then
                row("Custom link   "..(slot.url or "Not set"),function()
                    edit_text({label="Custom link",value=slot.url or "",limit=512,save=function(v)
                        if not v:match("^https://[%w%-%.]+%.%a%a+") then
                            notice("Enter a public link that starts with https://."); return false
                        end
                        store({url=v})
                    end})
                end)
            elseif slot.site~="off" then
                local values=button_values(false)
                choice("Fallback",values,slot.fallback or "off",function(v) store({fallback=v}) end,nil,button_sites,nil,button_site_help)
            end
        elseif page=="Edit text" then
            local t=text_target
            if not t then row("Nothing to edit") else
                local value=t.value or ""
                row(t.label.."   "..(value~="" and value or "Empty"),function()
                    ui.text(t.label,value,function(v) t.value=v; ui.draw() end)
                end,false,nil,t.label)
                local fields=copy(layout_fields[layout] or layout_fields.all)
                for _,name in ipairs(t.extra or {}) do fields[#fields+1]=name end
                local names,descriptions={},{}
                for _,name in ipairs(fields) do names[name]="{"..name.."}"; descriptions[name]=field_help[name] end
                choice("Insert placeholder",fields,"",function(name) t.value=value.."{"..name.."}"; ui.draw() end,
                    "Choose",names,nil,descriptions)
                local unknown=unknown_fields(value,t.extra)
                row("Check   "..(#unknown==0 and "Ready" or ("Unknown "..table.concat(unknown,", "))),nil,false,nil,"Check")
                row("Discord limit   "..t.limit.." characters",nil,false,nil,"Discord limit")
                row("Keep",function()
                    if #unknown>0 then return notice("Remove "..table.concat(unknown,", ").." or choose a listed placeholder.") end
                    if t.save(value)==false then return end
                    text_target=nil; ui.back(); refresh()
                end,true)
                row("Cancel",function() text_target=nil; ui.back() end)
            end
        elseif page=="Appearance" then
            local opts=appearance_opts()
            opens(row("Preview   "..(card.name or "mpv").." · "..(card.state or card.details or ""),function() ui.push("Card preview") end))
            scope_row()
            choice("Media layout",{"all","anime","audio","video","movie","tv","recording","stream"},layout,function(v)
                layout,fresh=v,{}; refresh()
            end,nil,layout_names,nil,layout_help)
            choice("Preset",{"original","clean","detailed","private"},opts.preset or "original",function(v)
                fresh={}; save_card({preset=v},true)
                refresh()
            end,opts.custom and "Custom" or nil)
            local private=opts.preset=="private"
            local large=opts.large_image or ((opts.art==false or private) and "off" or "cover")
            local slots=button_slots(opts)
            opens(row("Text   "..(opts.headline or opts.details_template or opts.state_template or "Preset layout"),
                function() ui.push("Card text") end,false,nil,"Text"))
            opens(row("Artwork & badge   "..large_image_names[large],function() ui.push("Artwork & badge") end,false,nil,"Artwork & badge"))
            opens(row("Buttons   "..button_summary(slots[1])..(slots[2] and (" · "..button_summary(slots[2])) or ""),
                function() ui.push("Card buttons") end,false,nil,"Buttons"))
            opens(row("Timer & pause   "..(timer_names[opts.timer or (private and "off" or "progress")] or opts.timer),
                function() ui.push("Timer & pause") end,false,nil,"Timer & pause"))
            opens(row("Links   "..((opts.large_url or opts.details_url or opts.state_url) and "Set" or "None"),
                function() ui.push("Card links") end,false,nil,"Links"))
            row("Reset saved appearance",function()
                if not require_scope(scope) then return end
                confirm("Clear appearance overrides for "..scope.." and show the inherited card",function()
                    request("clear",{category="appearance",scope=scope}); refresh()
                end)
            end)
            opens(row("Panel look",function() ui.push("Panel look") end))
        elseif page=="Last.fm" then
            local lastfm_state=snap.lastfm or {}
            local profile=lastfm_state.account or {}
            if profile.name then
                link("Account",profile.url or ("https://www.last.fm/user/"..profile.name),"Open the connected Last.fm profile.",profile.name)
                if profile.avatar and profile.avatar~="" then list[#list].avatar=profile.avatar end
                local item=row("Connection   "..(profile.expired and "Needs reconnecting" or profile.persistent and "Saved on this device" or "This session only"))
                item.tip="Read only. Saved connections use the operating system's credential store. Session-only connections end when mpv closes."
            else
                row("Account   Not connected")
            end
            if answer.lastfm_signin then
                row("Cancel browser sign-in",function() request("lastfm_cancel"); refresh() end,false,nil,"Cancel Last.fm sign-in")
                link("Approval page",answer.lastfm_signin,"Approve mpv-rich-presence on Last.fm if the browser did not open.","Open again")
            else
                row(profile.name and (profile.expired and "Reconnect Last.fm" or "Switch Last.fm account") or "Connect Last.fm",
                    function() service("lastfm-connect") end,not profile.name,nil,"Connect Last.fm")
                if not profile.name then
                    row("Connect for this session",function() service("lastfm-connect",{session_only=true}) end,false,nil,"Connect Last.fm for this session")
                end
            end
            if profile.name then row("Disconnect",function() ui.push("Disconnect Last.fm") end,false,nil,"Disconnect Last.fm") end
            local listen=lastfm_state.listen or {}
            if listen.track and (listen.identity or {})[1]==snap.session then
                row("Now listening   "..listen.track.artist.." – "..listen.track.track,nil,false,nil,"Now listening")
                local progress=listen.scrobbled and "Scrobbled" or listen.point and
                    (duration(listen.credited or 0).." of "..duration(listen.point)) or "Too short to scrobble"
                row("Scrobble progress   "..progress,nil,false,nil,"Scrobble progress")
                if profile.name then
                    local loved=(lastfm_state.track or {}).loved
                    row(loved and "Remove love on Last.fm" or "Love on Last.fm",function()
                        service(loved and "lastfm-unlove" or "lastfm-love"); refresh()
                    end,false,nil,"Love on Last.fm")
                end
            else
                row("Now listening   "..(snap.scrobble_allowed and "Waiting for an artist and title" or "Scrobbling is off here"),nil,false,nil,"Now listening")
            end
            local queued=tonumber(lastfm_state.queued) or 0
            row("Queued scrobbles   "..queued,profile.name and queued>0 and function() service("lastfm-send"); refresh() end or nil,
                false,nil,"Queued scrobbles")
            local status=lastfm_state.status or {}
            if status.error then row("Last problem   "..status.error,nil,false,nil,"Last problem") end
            opens(row("Recent scrobbles",function() ui.push("Recent scrobbles") end))
            scope_row()
            local settings=snap.scrobbling or {}
            switch("Scrobbling",settings.enabled==true,function() apply("scrobbling",{enabled=not settings.enabled}) end)
            choice("Scrobble point",{"0","25","50","75","90"},tostring(settings.threshold or 0),function(v)
                apply("scrobbling",{threshold=tonumber(v)})
            end,nil,{["0"]="Last.fm default",["25"]="25% of the track",["50"]="Half the track",["75"]="75% of the track",["90"]="90% of the track"},nil,
                {["0"]="Half the track or four minutes, whichever comes first, as Last.fm recommends.",
                ["25"]="Count a play after a quarter of the track, but never before Last.fm's minimum of half the track or four minutes.",["50"]="Count a play after half of the track, however long it is.",
                ["75"]="Count a play after three quarters of the track.",["90"]="Count a play only when nearly the whole track was heard."})
            switch("Now Playing updates",settings.now_playing~=false,function() apply("scrobbling",{now_playing=settings.now_playing==false}) end)
            switch("Scrobble while hidden",settings.while_hidden==true,function() apply("scrobbling",{while_hidden=not settings.while_hidden}) end)
            switch("Scrobble music videos",settings.videos==true,function() apply("scrobbling",{videos=not settings.videos}) end)
        elseif page=="Recent scrobbles" then
            local tracks=((snap.lastfm or {}).history or {}).tracks or {}
            if #tracks==0 then row("No scrobbles yet",nil,false,nil,"No scrobbles yet") end
            for i,track in ipairs(tracks) do
                row(os.date("%d %b %H:%M",math.floor(track.timestamp)).."   "..track.artist.." – "..track.track.." · "..track.status,
                    nil,false,nil,"Recent scrobble "..i)
            end
        elseif page=="Disconnect Last.fm" then
            local name=((snap.lastfm or {}).account or {}).name or "Last.fm"
            row("Disconnect "..name.." and keep queued scrobbles",function()
                service("lastfm-disconnect"); ui.back(); refresh()
            end,false,nil,"Disconnect and keep queue")
            row("Disconnect and clear queued scrobbles",function()
                confirm("Disconnect "..name.." and clear queued and recent scrobbles on this device?",function()
                    service("lastfm-disconnect",{forget_queue=true}); refresh()
                end)
            end,false,nil,"Disconnect and clear queue")
            row("Cancel",ui.back)
        elseif page=="Card text" then
            local opts=appearance_opts()
            for _,item in ipairs({{"Title language","language",{"original","english","romaji","native"}},
                {"Episode numbering","numbering",{"relative","original","both"}}}) do
                local key=item[2]
                choice(item[1],item[3],opts[key] or item[3][1],function(v) appearance_edit(key,v); refresh() end)
            end
            for _,item in ipairs({{"Release group","group"},{"Episode","episode"},{"Details","details"},{"State","state"}}) do
                toggle(item[1],item[2],not (item[2]=="group" and opts.preset=="clean"))
            end
            choice("Compact status",{"name","details","state"},opts.compact or "name",function(v) appearance_edit("compact",v); refresh() end)
            toggle("Episode titles","spoilers",false)
            for _,item in ipairs({{"Headline","headline"},{"Details template","details_template"},{"State template","state_template"}}) do
                local label,key=item[1],item[2]
                row(label.."   "..(opts[key] or "Preset default"),function()
                    edit_text({label=label,value=opts[key] or "",limit=128,save=function(v) appearance_edit(key,v) end})
                end,false,nil,label)
            end
            if layout=="stream" or layout=="all" then
                toggle("Stream channel","stream_channel",true)
                toggle("Stream title","stream_title",true)
                toggle("Stream link","stream_link",true)
            end
        elseif page=="Artwork & badge" then
            local opts=appearance_opts()
            local private=opts.preset=="private"
            local large=opts.large_image or ((opts.art==false or private) and "off" or "cover")
            choice("Large image",{"cover","still","mpv","custom","off"},large,function(v) appearance_edit("large_image",v); refresh() end,
                nil,large_image_names,nil,large_image_help)
            if large=="custom" then
                row("Large image link   "..(opts.large_image_url or "Not set"),function()
                    edit_text({label="Large image link",value=opts.large_image_url or "",limit=512,save=function(v)
                        if not v:match("^https://[%w%-%.]+%.%a%a+/") then
                            notice("Enter a public image link that starts with https://."); return false
                        end
                        appearance_edit("large_image_url",v)
                    end})
                end,false,nil,"Large image link")
            end
            local small=opts.small_image or ((opts.badge==false or private) and "off" or "status")
            choice("Small badge",{"status","provider","off"},small,function(v) appearance_edit("small_image",v); refresh() end,
                nil,small_image_names,nil,small_image_help)
            toggle("Tooltip","tooltip",true)
            for _,item in ipairs({{"Large hover text","large_text_template",{}},{"Badge hover text","small_text_template",{"status"}}}) do
                local label,key,extra=item[1],item[2],item[3]
                row(label.."   "..(opts[key] or "Default"),function()
                    edit_text({label=label,value=opts[key] or "",limit=128,extra=extra,save=function(v) appearance_edit(key,v) end})
                end,false,nil,label)
            end
        elseif page=="Timer & pause" then
            local opts=appearance_opts()
            choice("Timer",{"progress","remaining","session","off"},opts.timer or (opts.preset=="private" and "off" or "progress"),
                function(v) appearance_edit("timer",v); refresh() end)
            choice("While paused",{"keep","generic","hide"},opts.while_paused or "keep",function(v)
                appearance_edit("while_paused",v); refresh()
            end,nil,{keep="Keep the card",generic="Show a generic card",hide="Hide the card"},nil,
                {keep="Keep the full card until the pause timeout.",generic="Switch to a generic mpv card while paused. Playing again restores the full card.",
                hide="Hide the card as soon as playback pauses."})
            local conf_timeout=math.floor((tonumber(options.pause_timeout) or 1800)/60)
            row("Pause timeout   "..(opts.pause_timeout and (opts.pause_timeout==0 and "Never" or opts.pause_timeout.." min")
                or ("Conf default · "..conf_timeout.." min")),function()
                ui.text("Minutes before a paused card hides (0 never hides)",tostring(opts.pause_timeout or conf_timeout),function(v)
                    local minutes=tonumber(v)
                    if not minutes or minutes~=math.floor(minutes) or minutes<0 or minutes>1440 then
                        return notice("Enter whole minutes from 0 to 1440.")
                    end
                    appearance_edit("pause_timeout",minutes); refresh()
                end)
            end,false,nil,"Pause timeout")
        elseif page=="Card links" then
            local opts=appearance_opts()
            for _,item in ipairs({{"Artwork link","large_url"},{"Details link","details_url"},{"State link","state_url"}}) do
                local label,key=item[1],item[2]
                row(label.."   "..(opts[key] or "None"),function() ui.text(label,opts[key] or "",function(v) appearance_edit(key,v); refresh() end) end,false,nil,label)
            end
        elseif page=="Panel look" then
            local position=snap.panel_position
            if not position or position=="" then position="config" end
            choice("Panel position",panel_positions,position,function(v)
                reset_look("x","y")
                if v=="config" then request("clear",{category="panel",scope="global",field="position"}); refresh()
                else apply("panel",{position=v},"global") end
            end,(snap.panel_options or {}).x and (snap.panel_options or {}).remember~=false and "Moved by hand" or position=="config" and "Config · "..config_position or nil)
            local look=snap.panel_options or {}
            -- Only there while mpv-aura-osd runs as well.
            local following=options.link and options.link.look(look)
            if options.link and options.link.present() then
                switch("Follow mpv-aura-osd's look",following~=nil,function() keep_look({follow_aura=following==nil}); refresh() end)
            end
            local shared=following and following.whole and make_shared({choice=choice,notice=notice,
                row=function(label,fn,adjust) return row(label,fn,false,adjust) end,
                text=function(label,value,fn) ui.text(label,value,function(text) fn(text); ui.draw() end) end},
                options.link,following,(snap.system or {}).accent)
            if shared then
                heading("Shared with mpv-aura-osd")
                shared.looks()
            elseif not following then
                local config=themes.settings(snap.panel_theme)
                local function save(values,reset)
                    -- Without a saved theme the accent comes from the cover. Changing something else keeps it that way.
                    if not look.accent and not next(snap.panel_theme or {}) then save_options({accent="cover"}) end
                    request("apply",{category="panel-theme",values=values,replace=reset})
                    refresh()
                end
                local function customize(key,value)
                    config[key]=value
                    config.preset="custom"
                    save(config,true)
                end
                local preset=config.preset
                choice("Panel theme preset",{"frosted","light","glass","midnight","graphite","contrast","custom"},preset,function(v)
                    if v=="custom" then config.preset=v; save(config,true)
                    else save({preset=v},true) end
                end,theme_names[preset],theme_names)
                local windows=(snap.system or {}).light~=nil
                if windows then
                    switch("Follow Windows light and dark",look.scheme=="windows",function()
                        save_options({scheme=look.scheme=="windows" and "theme" or "windows"}); refresh()
                    end)
                end
                local function color(name,value,done)
                    row(name.."   #"..value,function()
                        ui.text(name.." (hex RGB)","#"..value,function(text)
                            local rgb=text:match("^#?(%x%x%x%x%x%x)$")
                            if not rgb then return notice("Enter six hex digits, for example #030405.") end
                            done(rgb:upper())
                        end)
                    end)
                end
                color("Background color",config.background,function(rgb) customize("background",rgb) end)
                local source=themes.source(snap.panel_theme,look)
                choice("Accent from",(snap.system or {}).accent and {"cover","card","windows","theme","custom"} or {"cover","card","theme","custom"},source,function(v)
                    save_options({accent=v,accent_color=v=="custom" and not look.accent_color and config.accent or nil}); refresh()
                end,nil,accent_names)
                if source=="custom" then color("Accent color",look.accent_color or config.accent,function(rgb) save_options({accent_color=rgb}); refresh() end)
                elseif source=="theme" then color("Accent color",config.accent,function(rgb) customize("accent",rgb) end) end
                local function amount(name,key,low,high,suffix)
                    row(name.."   "..config[key]..suffix,function()
                        ui.text(name.." ("..low.." to "..high..")",config[key],function(value)
                            local n=tonumber(value)
                            if not n or n~=math.floor(n) or n<low or n>high then
                                return notice("Enter a whole number from "..low.." to "..high..".")
                            end
                            customize(key,n)
                        end)
                    end)
                end
                amount("Panel opacity","opacity",40,100,"%")
                switch("Background blur",config.blur,function() customize("blur",not config.blur) end)
                if config.blur then
                    choice("Blur method",{"frosted","classic","gaussian","box"},config.method or "classic",
                        function(v) customize("method",v) end,nil,blur_names)
                    amount("Blur strength","strength",2,32," px")
                end
            end
            heading("Motion")
            if options.menu_animations==false then
                row("Motion   Off in rich-presence.conf",nil,false,nil,"Motion")
            elseif shared then shared.motion()
            else
                local style=following and following.motion or look.motion or "springy"
                if not following then
                    choice("Motion",{"springy","calm","off"},style,function(v) save_options({motion=v}); refresh() end,nil,motion_names)
                end
                if style~="off" then
                    if not following then
                        choice("Speed",{"relaxed","normal","fast"},look.speed or "fast",function(v) save_options({speed=v}); refresh() end,nil,speed_names)
                    end
                    switch("Rise under the pointer",look.lift~=false,function() save_options({lift=look.lift==false}); refresh() end)
                end
            end
            if options.menu_animations~=false and options.pace then
                switch("Set video shaders aside",look.light_video==true,function() save_options({light_video=look.light_video~=true}); refresh() end)
            end
            switch("Magnetic",look.magnetic~=false,function() save_options({magnetic=look.magnetic==false}); refresh() end)
            heading("Layout")
            choice("Density",{"comfortable","compact"},(snap.panel_options or {}).density or "comfortable",function(v) save_options({density=v}); refresh() end)
            choice("Card preview size",{"small","medium","large"},look.card_size or "medium",function(v) save_options({card_size=v}); refresh() end)
            local resume=(snap.panel_options or {}).resume==true
            opens(row("Edit home page",function() ui.push("Edit home") end))
            switch("Open on last page",resume,function() save_options({resume=not resume}); refresh() end)
            heading("Size and place")
            local placed=snap.panel_options or {}
            local function measure(name,key,low,high,suffix,standard)
                row(name.."   "..(placed[key] and placed[key]..suffix or standard),function()
                    ui.text(name.." ("..low.." to "..high..", empty for the default)",placed[key] or "",function(value)
                        if not value:match("%S") then reset_look(key); refresh(); return end
                        local n=tonumber(value)
                        if not n or n~=math.floor(n) or n<low or n>high then
                            return notice("Enter a whole number from "..low.." to "..high..".")
                        end
                        keep_look({[key]=n}); refresh()
                    end)
                end)
            end
            measure("Zoom","zoom",60,200,"%","100%")
            measure("Panel width","width",280,1200,"","Automatic")
            measure("Panel height","height",200,2400,"","Automatic")
            local function option(name,key,standard)
                local on=placed[key]
                if on==nil then on=standard end
                return switch(name,on,function() keep_look({[key]=not on}); refresh() end)
            end
            option("Remember position","remember",true)
            option("Lock everything","lock_all",false)
            -- With everything locked, the single locks have nothing to add.
            if not placed.lock_all then
                option("Lock position","lock_place",false)
                option("Lock size","lock_size",false)
                option("Lock home page","lock_layout",false)
            end
            local changed=placed.x or placed.width or placed.height or placed.zoom or placed.pill_x
            row("Reset size and place",changed and function() reset_look("x","y","width","height","zoom","pill_x","pill_y"); refresh() end or nil)
            heading("Prompts")
            local look=snap.panel_options or {}
            choice("Prompts appear",{"pill","corners"},look.prompts or "pill",function(v) save_options({prompts=v}); refresh() end,nil,
                {pill="In one pill",corners="In own corners"})
            if look.prompts~="corners" then
                choice("Pill place",{"top-left","top-center","top-right","bottom-left","bottom-center","bottom-right"},look.pill_place or "top-center",
                    function(v) reset_look("pill_x","pill_y"); save_options({pill_place=v}); refresh() end,look.pill_x and look.remember~=false and "Moved by hand" or nil)
            end
            heading("Defaults")
            row("Restore panel theme defaults",function()
                request("clear",{category="panel-theme"}); refresh()
            end)
            row("Cancel",ui.back)
        elseif page=="Not-sure prompt" then
            local saved=snap.prompt_options or {}
            local function set(key,value) request("apply",{category="recognition-prompt",values={[key]=value}}); refresh() end
            row("Pick the title",snap.has_file and options.pick_title or nil)
            local on=saved.enabled~=false
            switch("Ask when unsure",on,function() set("enabled",not on) end)
            if on then
                choice("When to ask",{"doubt","balanced","often"},saved.level or "balanced",function(v) set("level",v) end,nil,
                    {doubt="Real doubt",balanced="Balanced",often="Often"})
                choice("Ask about",{"all","videos","music"},saved.about or "all",function(v) set("about",v) end,nil,
                    {all="Everything",videos="Videos",music="Music"})
                choice("Prompt opens",{"full","small"},saved.start or "full",function(v) set("start",v) end,nil,{full="With titles",small="Small"})
                choice("Title view",{"list","grid"},saved.view or "list",function(v) set("view",v) end,nil,{list="List",grid="Grid"})
                choice("Titles shown",{"0","3","5","8"},tostring(saved.titles or 0),function(v) set("titles",tonumber(v)) end,
                    nil,{["0"]="By score",["3"]="3",["5"]="5",["8"]="8"})
                local seconds=saved.seconds or 30
                local shown=seconds==0 and "never" or tostring(seconds)
                choice("Prompt closes after",{"15","30","60","never"},shown,function(v) set("seconds",tonumber(v) or 0) end,
                    seconds>0 and seconds.." s" or nil,{["15"]="15 s",["30"]="30 s",["60"]="60 s",never="Never"})
                if (snap.panel_options or {}).prompts=="corners" then
                    choice("Prompt corner",ask_positions,saved.position or "bottom-right",function(v) set("position",v) end)
                end
                switch("Hold list updates",saved.hold~=false,function() set("hold",saved.hold==false) end)
            end
            opens(row("Saved choices",function() filter=""; ui.push("Saved choices") end))
            opens(row("Prompt style",function() ui.push("Panel look") end))
        elseif page=="Personal videos" then
            local saved=snap.personal_options or {}
            local folders=saved.folders or {}
            local function set(values) request("apply",{category="personal-videos",values=values}); refresh() end
            choice("Personal videos",{"ignore","ask","media"},saved.mode or "ignore",function(v) set({mode=v}) end,nil,
                {ignore="Leave alone",ask="Ask",media="Like any file"})
            heading("Your personal folders")
            local current,listed=(snap.folder_filter or {}).current,false
            for _,path in ipairs(folders) do listed=listed or path==current end
            local function add(path)
                path=path:match("^%s*(.-)%s*$"):gsub('^"(.*)"$',"%1")
                if not absolute(path) then return notice("Enter an absolute folder path.") end
                for _,other in ipairs(folders) do if other==path then return notice("That folder is already listed.") end end
                if #folders>=256 then return notice("The list is full.") end
                local paths=copy(folders); paths[#paths+1]=path
                set({folders=paths})
            end
            for i,path in ipairs(folders) do
                row("Remove   "..path,function()
                    local paths={}
                    for _,other in ipairs(folders) do if other~=path then paths[#paths+1]=other end end
                    set({folders=paths})
                end,false,nil,"Folder "..i).tip="Stop treating "..path.." as a personal folder. You can undo this."
            end
            if #folders==0 then row("No folders yet",nil,false,nil,"No folders").tip="Videos in a personal folder are never looked up, whatever they are called." end
            row("Add the current folder",current and current~="" and not listed and function() add(current) end or nil)
            row("Add a folder",function() ui.text("Absolute folder path","",add) end)
        elseif page=="Recognition & folders" then
            scope_row()
            local folder=(snap.folder_filter or {}).current
            if scope=="folder" and folder and folder~="" then
                local count,partial=media_files(folder)
                local shown=count>=1000 and "1,000" or tostring(count)
                row("Folder rule covers   "..shown..(partial and "+" or "").." media "..(count==1 and not partial and "file" or "files"),
                    nil,false,nil,"Folder rule covers").tip="Read only. Media files in "..folder.." and its subfolders that a folder rule here applies to, unless a file rule overrides it."
            end
            local current=(snap.sources or {}).source or "auto"
            local label=current
            for _,source in ipairs(sources) do if source[1]==current then label=source[2]; break end end
            local values,names={"inherit"},{inherit="Inherit recognition source"}
            for _,source in ipairs(sources) do values[#values+1]=source[1]; names[source[1]]=source[2] end
            choice("Media recognition",values,snap.source_scope=="configuration" and "inherit" or current,function(value)
                if not require_scope(scope) then return end
                if value=="inherit" then
                    confirm("Remove the recognition override for "..scope,function()
                        request("clear",{category="sources",scope=scope}); refresh()
                    end)
                else
                    confirm("Use "..names[value].." for "..scope,function() apply("sources",{source=value}) end)
                end
            end,snap.source_scope=="configuration" and ("Inherited · "..label) or label,names,nil,source_help)
            row("Recognition set by   "..rule_from(snap.source_scope))
            local recognition=snap.recognition_options or {}
            switch("TV folder rules",recognition.tv_rules==true,function()
                apply("recognition-options",{tv_rules=not recognition.tv_rules},"global")
            end)
            switch("Local metadata files",recognition.sidecar_metadata==true,function()
                apply("recognition-options",{sidecar_metadata=not recognition.sidecar_metadata},"global")
            end)
            -- The old switch is still written so older releases keep asking.
            local fingerprint=recognition.fingerprint or (recognition.confirm_fingerprint and "ask" or "auto")
            choice("AcoustID fingerprinting",{"auto","ask","off"},fingerprint,function(v)
                apply("recognition-options",{fingerprint=v,confirm_fingerprint=v=="ask"},"global")
            end,nil,{auto="Automatic",ask="Ask",off="Off"})
            opens(row("Not-sure prompt",function() ui.push("Not-sure prompt") end))
            opens(row("Personal videos",function() ui.push("Personal videos") end))
            opens(row("Saved choices",function() filter=""; ui.push("Saved choices") end))
            opens(row("Provider settings and credits",function() ui.push("Providers") end))
            -- One search form for every provider, prefilled with the current title.
            local provider=search_provider or (({["tmdb-movie"]="tmdb-movie",["tmdb-tv"]="tmdb-tv",tvmaze="tvmaze",
                musicbrainz="musicbrainz",acoustid="musicbrainz",wikidata="tmdb-movie"})[snap.provider or ""] or "anilist")
            choice("Search provider",{"anilist","tmdb-movie","tmdb-tv","tvmaze","musicbrainz"},provider,function(v)
                search_provider=v; ui.draw()
            end,nil,search_names,nil,search_help)
            local prefill=(snap.match or 0)>0 and snap.title or (card.name~="mpv" and card.name) or ""
            row("Search   "..(prefill~="" and prefill or "Enter a title"),function()
                ui.text("Search "..search_names[provider],prefill,function(q) start_search(provider,q,scope) end)
            end,true,nil,"Search")
            row("Enter ID or link",function() ui.text("AniList, MyAnimeList, TMDB or TVmaze ID or link","",function(s)
                s=s:match("^%s*(.-)%s*$")
                local id=tonumber(s:match("^https://anilist%.co/anime/(%d+)") or (provider=="anilist" and s:match("^%d+$")))
                if id then
                    return confirm("Use AniList "..id.." for "..scope,function() apply("match",{id=id,not_anime=false}) end)
                end
                local kind,number=s:match("^https://www%.themoviedb%.org/(%a+)/(%d+)")
                local target=kind=="movie" and "tmdb-movie" or kind=="tv" and "tmdb-tv" or nil
                if not target then
                    number=s:match("^https://www%.tvmaze%.com/shows/(%d+)")
                    target=number and "tvmaze" or nil
                end
                if not target and s:match("^%d+$") and provider~="anilist" and provider~="musicbrainz" then target,number=provider,s end
                if not target then
                    number=s:match("^https://myanimelist%.net/anime/(%d+)") or s:lower():match("^mal%s*:?%s*(%d+)$")
                    target=number and "myanimelist" or nil
                end
                if not target then return notice("Enter an AniList, MyAnimeList, TMDB or TVmaze ID or link.") end
                start_search(target,"",scope,tonumber(number))
            end) end)
            local offset=(snap.correction or {}).offset or 0
            row("Episode offset   "..offset,function()
                ui.text("Episode offset",tostring(offset),function(s)
                    local value=tonumber(s)
                    if value and value==math.floor(value) and value>=-9999 and value<=9999 then apply("match",{offset=value})
                    else notice("Enter a whole number from -9999 to 9999.") end
                end)
            end)
            row("Mark as non-anime",function() confirm("Skip anime matching for "..scope,function() apply("match",{not_anime=true}) end) end)
            row("Refresh match",function() request("refresh_match"); refresh() end)
            row("Fingerprint this file",function()
                start_search("acoustid",nil,scope)
            end)
        elseif page=="Providers" then
            link("AniList","https://anilist.co/","Supplies public anime titles, artwork and sequel links. Sign-in is only needed for list features.","Anime metadata")
            link("TMDB","https://www.themoviedb.org/","Supplies movie and TV titles, episode metadata and posters. The packaged default uses the shared service.",
                options.tmdb_key~="" and "Personal token" or "Shared service")
            row("This product uses the TMDB API but is not endorsed or certified by TMDB.",nil,false,nil,"TMDB attribution")
            link("TVmaze","https://www.tvmaze.com/","Supplies aired episode order and artwork as a TV fallback. Its data is licensed under CC BY-SA.","TV metadata · CC BY-SA")
            link("Wikidata","https://www.wikidata.org/","Supplies film titles and release years if TMDB cannot resolve a movie.","Movie fallback")
            link("MusicBrainz","https://musicbrainz.org/","Matches recording and album tags. The plugin checks artist credits and runtime before selecting a recording.","Music metadata")
            link("Cover Art Archive","https://coverartarchive.org/","Supplies artwork for identified MusicBrainz releases and release groups.","Album artwork")
            link("Last.fm","https://www.last.fm/","Receives scrobbles, Now Playing updates and loves after you connect an account. Recognition does not use Last.fm.","Scrobbling")
            link("AcoustID","https://acoustid.org/","Identifies local audio using a fingerprint. Only the fingerprint and duration are sent. The package includes an application key.",
                options.bundled_fpcalc and "Fingerprinting included" or "Uses fpcalc on PATH")
        elseif page=="Search results" then
            local result=answer.search or {}
            if not search or search.session~=snap.session then
                row("Playback changed. Start a new search.")
            elseif result.id~=search.id then row("Searching…")
            elseif result.state=="failed" then
                row("Search failed   "..(result.error or "Provider unavailable"))
                row("Retry search",function() start_search(search.provider,search.query,search.scope,search.identifier,search.choice) end)
            else
                local current=search
                local tv=current.provider=="tmdb-tv" or current.provider=="tvmaze"
                for _,r in ipairs(result.results or {}) do
                    local hit=r
                    row(hit.title,function()
                        if current.choice then
                            if search~=current then return end
                            request("choice",{scope=current.choice,op="use",request=current.id,candidate={id=hit.id,provider=hit.provider}})
                            ui.back(); refresh()
                            return
                        end
                        local target=tv and "file" or scope
                        if not require_scope(target) then return end
                        confirm("Use "..hit.title.." for "..target,function()
                            if search~=current then return end
                            service("select",{candidate=hit,scope=target,request=current.id})
                        end)
                    end)
                    if tv and not current.choice and snap.has_local_folder and (snap.recognition_options or {}).tv_rules then
                        local function save_rule(dedicated)
                            local prompt=dedicated and ("Does this folder contain only "..hit.title.."? Files with only an episode number can use this series.")
                                or ("Save a folder rule for "..hit.title.."?")
                            confirm(prompt,function()
                                if search~=current then return end
                                service("select",{candidate=hit,scope=dedicated and "tv-dedicated" or "tv-rule",request=current.id})
                            end)
                        end
                        local item=row("Use "..hit.title.." for matching files in this folder",function() save_rule(false) end)
                        item.tip="Save this series for files in this exact folder that share the approved series title. Each file still needs its own episode number or air date. Unclear or conflicting titles use Automatic recognition. Other shows can have their own rules."
                        item=row("Dedicated folder for "..hit.title,function() save_rule(true) end)
                        item.tip="Use only for a folder dedicated to this one series. A file named S02E04 can use this rule. A file with a conflicting title or identifier uses regular recognition. Only one series per folder can claim files with no title."
                    end
                end
                if #(result.results or {})==0 then row("No results") end
            end
        elseif page=="Privacy & windows" then
            heading("Status")
            local status_row=state_row("Discord status",snap.reason or "Waiting",sharing_state(snap.reason))
            status_row.tip="Read only. Shows whether this window can publish a full or generic card, or why sharing is paused or hidden. Other windows may publish their own cards."
            local lookup_row=state_row("Online metadata",snap.allowed and "Allowed" or "Blocked",snap.allowed and "ok" or nil)
            lookup_row.tip="Read only. When allowed, supported providers receive the search title and relevant tags or episode numbers. When blocked, new lookups and AniList requests for this file are stopped. Private sessions and folder exclusions take priority."
            local tracking_row=state_row("AniList tracking",snap.track_allowed and "Eligible" or "Off or blocked",snap.track_allowed and "ok" or nil)
            tracking_row.tip="Read only. Shows whether current permissions allow counting watch time. The Anime lists page also shows whether this particular episode is confirmed and can update the list."
            scope_row()
            local sharing_names={full="Full card",generic="Generic card",hidden="Hidden"}
            choice("Discord",{"full","generic","hidden"},(snap.privacy or {}).mode or "full",function(v)
                local target=scope=="file" and "this file" or scope=="folder" and "this folder" or "all media"
                confirm(v=="hidden" and "Hide the Discord card for "..target.."?" or
                    "Share a "..sharing_names[v]:lower().." for "..target.."?",function() apply("privacy",{mode=v}) end)
            end,nil,sharing_names)
            switch("Track while hidden",tracking.without_sharing==true,function()
                apply("tracking",{without_sharing=not tracking.without_sharing})
            end)
            heading("This window")
            if snap.private_elsewhere then
                row("This file   Private in mpv-aura-osd",nil,false,nil,"This file").tip="It was made private in mpv-aura-osd. Until you turn that off there or the file closes, it isn't shared, looked up, tracked or scrobbled."
            end
            row(snap.private and "End private session" or "Start private session",function()
                request("private",{enabled=not snap.private}); refresh()
            end)
            -- Timed hiding shows when it ends, with one action to resume early.
            local left=tonumber(snap.hidden_seconds) or 0
            if left>0 or snap.hidden_until_exit then
                row("Hidden until   "..(snap.hidden_until_exit and "This window closes" or os.date("%H:%M",os.time()+left)),nil,false,nil,"Hidden until")
                row("Resume Discord now",function()
                    if left>0 then request("hide_minutes",{minutes=0}) end
                    if snap.hidden_until_exit then request("hide_until_exit",{enabled=false}) end
                    refresh()
                end)
            end
            choice("Hide Discord",{"15","60","180","window","custom"},"",function(v)
                if v=="window" then request("hide_until_exit",{enabled=true}); refresh()
                elseif v=="custom" then
                    ui.text("Minutes to hide (1 to 1440)","60",function(value)
                        local minutes=tonumber(value)
                        if not minutes or minutes~=math.floor(minutes) or minutes<1 or minutes>1440 then
                            return notice("Enter whole minutes from 1 to 1440.")
                        end
                        request("hide_minutes",{minutes=minutes}); refresh()
                    end)
                else request("hide_minutes",{minutes=tonumber(v)}); refresh() end
            end,"Choose",{["15"]="15 minutes",["60"]="1 hour",["180"]="3 hours",window="Until this window closes",custom="Custom…"},nil,
                {["15"]="Hide the card for 15 minutes in this window.",["60"]="Hide the card for an hour in this window.",
                ["180"]="Hide the card for three hours in this window.",window="Hide the card until this mpv window closes.",
                custom="Enter any number of minutes up to a day."})
            row(snap.pinned and "Return to last-resumed window" or "Pin this window for Discord",function()
                request(snap.pinned and "unpin" or "pin"); refresh()
            end)
            switch("Release idle Discord pin",snap.yield_idle_pin==true,function()
                request("idle_pin",{enabled=not snap.yield_idle_pin}); refresh()
            end)
            heading("More")
            opens(row("Local watch history",function() ui.push("Saved AniList data") end))
            opens(row("Folder filters",function() ui.push("Folder filters") end))
            row("Exclude this folder",function() confirm("Block lookups, tracking and Discord for this folder?",function()
                apply("exclude",{blocked=true},"folder")
            end) end)
        elseif page=="Folder filters" then
            local settings=snap.folder_filter or {}
            local folders=settings.folders or {}
            local modes={disabled="Disabled",whitelist="Whitelist",blacklist="Blacklist"}
            local function update(fields) request("folder_filter",fields); refresh() end
            local function set_folders(paths) update({folders=paths}) end
            local function add(path)
                path=path:match("^%s*(.-)%s*$"):gsub('^"(.*)"$',"%1")
                if not absolute(path) then
                    notice("Enter an absolute folder path."); return
                end
                local paths=copy(folders)
                paths[#paths+1]=path
                set_folders(paths)
            end
            local mode=settings.mode or "disabled"
            row("Filter source   "..(settings.inherited==false and "Saved in panel" or "Configuration"))
            choice("Filter mode",{"disabled","whitelist","blacklist"},mode,function(v)
                confirm("Switch the folder filter to "..modes[v].." for all mpv windows?",function() update({mode=v}) end)
            end,modes[mode])
            local exception=settings.exception or "off"
            local access=exception~="off" and "Temporary exception" or settings.passes and "Allowed by filter" or "Blocked by filter"
            if not settings.current or settings.current=="" then access="Open a local file" end
            row("Current folder access   "..access)
            if settings.current and settings.current~="" then
                row("Current folder   "..settings.current)
                if exception~="off" then
                    row("End temporary exception",function() request("folder_exception",{mode="off"}); refresh() end)
                elseif not settings.passes then
                    row("Allow this file until it closes",function() request("folder_exception",{mode="file"}); refresh() end)
                    row("Bypass the filter in this window",function()
                        confirm("Allow local files outside the folder filter until this mpv window closes?",function()
                            request("folder_exception",{mode="window"}); refresh()
                        end)
                    end)
                end
                local listed=false
                for _,path in ipairs(folders) do if path==settings.current then listed=true; break end end
                if not listed then
                    row("Add current folder",function()
                        confirm("Add "..settings.current.." to the "..(mode=="blacklist" and "block list" or "folder list").."?",function() add(settings.current) end)
                    end)
                end
            end
            opens(row("Listed folders   "..#folders,function() ui.push("Listed folders") end))
            row("Add folder path",function() ui.text("Absolute folder path","",add) end)
            if settings.inherited==false then
                row("Restore conf filter",function()
                    confirm("Restore the folder filter mode and list from rich-presence.conf?",function() update({mode="config"}) end)
                end)
            end
        elseif page=="Listed folders" then
            local folders=(snap.folder_filter or {}).folders or {}
            if #folders==0 then row("No folders listed") end
            for i,path in ipairs(folders) do
                local entry=row("Folder "..i.."   "..path,function()
                    confirm("Remove "..path.." from the folder filter list?",function()
                        local paths={}
                        for _,folder in ipairs(folders) do if folder~=path then paths[#paths+1]=folder end end
                        request("folder_filter",{folders=paths}); refresh()
                    end)
                end)
                entry.tip="Remove this directory from the list after reviewing the full path. In Whitelist mode this removes access. In Blacklist mode it removes a block."
            end
        elseif page=="AniList" then
            step_rows()
            if not account.id then
                opens(row("Connect an account",function() ui.push("Accounts") end,true))
            end
            heading("Playing now")
            if valid_entry then
                playing_row()
                local differences=type(answer.differences)=="table" and answer.differences or {}
                if both and next(differences) then
                    local names={}
                    for _,field in ipairs({{"progress","episodes"},{"status","status"},{"raw","score"}}) do
                        if differences[field[1]] then names[#names+1]=field[2] end
                    end
                    local item=opens(row("Lists differ   "..table.concat(names,", "),function() open_entry() end))
                    item.status="warn"
                end
            else
                row("Anime   "..((snap.match or 0)>0 and (snap.title or "Unknown title") or "No match"))
                if answer.read_state=="loading" then row("List status   Loading…") end
                if answer.read_state=="offline" then row("List status   Offline · no confirmed progress") end
            end
            if answer.proposal and snap.allowed and snap.watch_episode and answer.proposal.media==snap.match
                and answer.proposal.episode==tonumber(snap.episode) then
                local p=answer.proposal
                review_update(p)
                row("Later",ui.back); row(snap.film and "Skip this film" or "Skip this episode",function() service("skip",{proposal=p.key}) end)
            end
            heading("Your lists")
            if account.id then opens(row("My list",function() ui.push("My list"); read_library() end)) end
            opens(row("Pending updates   "..#(snap.pending or {}),function() ui.push("Pending updates") end))
            undo_row()
            local names={}
            for _,user in ipairs({snap.anilist or not alone and account or {},mal_account}) do
                if user.name then names[#names+1]=user.name..(user.expired and " (needs reconnecting)" or "") end
            end
            local connected=opens(row("Accounts   "..(#names>0 and table.concat(names," · ") or "Not connected"),function() ui.push("Accounts") end))
            connected.fixed=true
            if (snap.anilist or account).expired or mal_account.expired then connected.status="warn" end
            heading("Watch time")
            row(snap.film and "Playing now   Film" or "Playing episode   "..(snap.episode and snap.episode~="" and snap.episode or "Unknown"))
            local watch=snap.episode_watch or {}
            local elapsed=watch.elapsed or 0
            local mode=tracking.mode or "off"
            local watch_status
            if not account.id then watch_status="Connect "..(updates.list=="myanimelist" and "MyAnimeList" or "AniList")
            elseif mode=="off" then watch_status="Tracking is off"..(elapsed>0 and (" · "..duration(elapsed).." saved") or "")
            elseif not snap.allowed then watch_status="Tracking blocked"
            elseif (snap.match or 0)==0 then watch_status="No anime match"
            elseif snap.episode_review and snap.episode_review~="" then watch_status="Episode needs review"
            elseif not snap.episode or snap.episode=="" then watch_status="No episode number"
            elseif not snap.watch_episode then watch_status="Episode needs review"
            elseif elapsed<=0 then watch_status="No time recorded yet"
            else watch_status=duration(elapsed) end
            row("Episode watch time   "..watch_status)
            local counting=({this="This window",other="Another mpv window",none="Nothing playing"})[watch.counting or ""]
            if counting then
                row("Counting watch time   "..counting,nil,false,nil,"Counting watch time")
                row("Publishing to Discord   "..(snap.owner and "This window" or "Another window or none"),nil,false,nil,"Publishing to Discord")
            end
            if tracking.coverage then
                local item=row("Unique footage watched   "..duration(watch.coverage or 0))
                item.tip="Read only. Shows how much distinct footage was played while this option was enabled. Replaying a scene counts once here. The episode watch timer and AniList threshold still use real elapsed playback time."
            end
            if snap.episode_review and snap.episode_review~="" then
                row("Episode type   "..snap.episode_review)
            end
            if elapsed>0 then
                row("Watch started   "..clock_time(watch.first_watched))
                row("Last watched   "..clock_time(watch.last_watched))
            end
            scope_row()
            if account.name or mal_account.name then
                -- Unset follows the sign-ins, as tracking_account in store.cpp does.
                local chosen=updates.list or (alone and "myanimelist" or mal_account.name and "both" or "anilist")
                choice("Tracking list",{"anilist","myanimelist","both"},chosen,function(v) save_update({list=v}) end,nil,list_names)
                if both then
                    choice("When the lists disagree",{"ask","anilist","myanimelist"},updates.disagree or "ask",
                        function(v) save_update({disagree=v}) end,nil,{ask="Ask",anilist="AniList wins",myanimelist="MyAnimeList wins"})
                end
                if not alone then
                    local format=updates.score_format or "account"
                    choice("Score format",{"account","POINT_100","POINT_10_DECIMAL","POINT_10","POINT_5","POINT_3"},format,
                        function(v) save_update({score_format=v}); for _,item in pairs(drafts) do item.fields.score=nil end end,
                        format=="account" and "From AniList · "..(account.score_format and score_formats[account.score_format]
                            or "not read yet, using 10 points") or nil,score_formats)
                end
            end
            choice("Tracking",{"off","manual","ask","auto"},mode,function(v) apply("tracking",{mode=v}) end,
                nil,tracking_mode_labels)
            local own_corners=(snap.panel_options or {}).prompts=="corners"
            if mode=="ask" then
                local timing=tracking.ask_timing or "threshold"
                choice("Ask timing",{"threshold","end","leave"},timing,function(v)
                    apply("tracking",{ask_timing=v})
                end,ask_timing_labels[timing])
                -- In the shared pill the prompts have no place of their own.
                if own_corners then
                    choice("Ask prompt position",ask_positions,
                        tracking.ask_position or "top-right",function(v) apply("tracking",{ask_position=v}) end)
                end
            end
            if mode=="ask" or mode=="auto" then
                local position=tracking.ask_leave_position or "center"
                if own_corners then
                    choice("Before leaving position",leave_positions,position,
                        function(v) apply("tracking",{ask_leave_position=v}) end,position=="center" and "Center" or position)
                end
                local seconds=tracking.ask_timeout or 30
                local names={never="Never",["15"]="15 seconds",["30"]="30 seconds",["60"]="60 seconds",custom="Custom timeout"}
                local current=seconds==0 and "never" or tostring(seconds)
                choice("Ask prompt timeout",{"never","15","30","60","custom"},names[current] and current or "custom",function(v)
                    if v~="custom" then apply("tracking",{ask_timeout=tonumber(v) or 0}); return end
                    ui.text("Dismiss after 5 to 300 seconds",tostring(seconds>0 and seconds or 30),function(s)
                        local value=tonumber(s)
                        if value and value==math.floor(value) and value>=5 and value<=300 then
                            apply("tracking",{ask_timeout=value})
                        else notice("Enter a whole number from 5 to 300 seconds.") end
                    end)
                end,seconds==0 and "Never" or seconds.." seconds",names)
            end
            switch("Resume unfinished time",tracking.resume~=false,function()
                apply("tracking",{resume=tracking.resume==false})
            end)
            switch("Measure unique footage",tracking.coverage==true,function()
                apply("tracking",{coverage=not tracking.coverage})
            end)
            switch("Keep offline proposals",tracking.keep_pending==true,function()
                apply("tracking",{keep_pending=not tracking.keep_pending})
            end)
            switch("Step through episodes",updates.step~=false,function()
                request("apply",{category="anilist-updates",values={step=updates.step==false},scope="global"}); refresh()
            end)
            switch("Fill in start and finish dates",updates.dates==true,function()
                request("apply",{category="anilist-updates",values={dates=not updates.dates},scope="global"}); refresh()
            end)
            switch("Ask for a score when completed",updates.score_prompt==true,function()
                request("apply",{category="anilist-updates",values={score_prompt=not updates.score_prompt},scope="global"}); refresh()
            end)
            switch("Retry when AniList is busy",updates.retry_busy==true,function()
                request("apply",{category="anilist-updates",values={retry_busy=not updates.retry_busy},scope="global"}); refresh()
            end)
            switch("Rewatch tracking",tracking.rewatch==true,function() apply("tracking",{rewatch=not tracking.rewatch}) end)
            if tracking.rewatch then
                row("Start new viewing cycle",function()
                    confirm("Start a new local viewing cycle for "..(snap.title or "this anime")..
                        "? Watch counters start fresh and pending updates for this entry are cleared.",function() service("rearm") end)
                end)
            end
            local threshold=tracking.threshold or 15
            row("Threshold   "..threshold.." minutes",function()
                ui.text("Minimum elapsed minutes",tostring(threshold),function(s)
                    local value=tonumber(s)
                    if value and value==math.floor(value) and value>=1 and value<=1440 then apply("tracking",{threshold=value})
                    else notice("Enter a whole number from 1 to 1440 minutes.") end
                end)
            end)
        elseif page=="Accounts" then
            local function anilist_rows()
                local user=snap.anilist or (not alone and account) or {}
                if user.name and tonumber(user.id) then
                    local username=user.name:match("^[A-Za-z0-9_-]+$") and user.name or tostring(user.id)
                    link("Account","https://anilist.co/user/"..username,
                        "Open the connected account's AniList profile.",user.name)
                    list[#list].avatar=user.avatar and user.avatar.medium
                else
                    row("Account   Not signed in")
                end
                if user.name then
                    local item=state_row("Connection",user.expired and "Needs reconnecting" or
                        user.persistent and "Saved on this device" or "This session only",user.expired and "warn" or nil)
                    item.tip="Read only. Saved connections use the operating system's credential store. Session-only connections expire when the helper or mpv exits."
                end
                row(user.expired and "Reconnect to AniList" or user.name and "Switch or reconnect account" or "Connect account",function() service("connect") end)
                if answer.signin then
                    local item=row("Cancel browser sign-in",function() request("cancel_connect",{id=answer.signin}) end)
                    item.tip="Cancel this browser attempt and discard the pending connection. A previously connected account stays active."
                end
                if user.name then
                    row("Disconnect",function() ui.push("Disconnect account") end)
                else
                    row("Connect for this session",function() service("connect",{session_only=true}) end)
                end
            end
            local function mal_rows()
                if mal_account.name then
                    link("MyAnimeList account","https://myanimelist.net/profile/"..mal_account.name,
                        "Open the connected MyAnimeList profile.",mal_account.name)
                    if mal_account.avatar and mal_account.avatar~="" then list[#list].avatar=mal_account.avatar end
                    local item=state_row("MyAnimeList connection",mal_account.expired and "Needs reconnecting" or
                        mal_account.persistent and "Saved on this device" or "This session only",mal_account.expired and "warn" or nil)
                    item.tip="Read only. Saved connections use the operating system's credential store. Session-only connections end when mpv closes."
                else
                    row("MyAnimeList   Not connected")
                end
                if answer.mal_signin then
                    row("Cancel MyAnimeList sign-in",function() request("mal_cancel"); refresh() end)
                else
                    row(mal_account.name and (mal_account.expired and "Reconnect MyAnimeList" or "Switch MyAnimeList account")
                        or "Connect MyAnimeList",function() service("mal-connect") end)
                end
                if mal_account.name then
                    local queued=(snap.mal or {}).queued or 0
                    if queued>0 then
                        row("Waiting MyAnimeList updates   "..queued,function() service("mal-send") end)
                    end
                    row("Disconnect MyAnimeList",function()
                        if alone then return ui.push("Disconnect MyAnimeList") end
                        confirm("Disconnect MyAnimeList "..mal_account.name.."? Updates still waiting are discarded.",function()
                            service("mal-disconnect",{forget_queue=true,notice_page="Accounts"})
                        end)
                    end)
                end
            end
            heading("AniList")
            anilist_rows()
            heading("MyAnimeList")
            mal_rows()
        elseif page=="My list" then
            if not account.id then
                opens(row("Connect an account",function() ui.push("Accounts") end,true))
            elseif snap.private then row("My list   Paused in a private session")
            else
                local found=type(answer.library)=="table" and answer.library or {}
                local statuses={"all","CURRENT","PLANNING","COMPLETED","REPEATING","PAUSED","DROPPED"}
                local names={all="All"}
                for key,name in pairs(list_status_labels) do names[key]=name end
                local sorts={updated="Last updated",title="Title",score="Score"}
                local function menu(id,label,values,current,set,labels,details)
                    local entries={}
                    for i,value in ipairs(values) do
                        entries[i]={label=labels[value],value=value,selected=value==current,detail=details and details(value) or labels[value]}
                    end
                    return {id=id,label=label,dropdown=true,run=function() ui.choose(id,entries,set) end}
                end
                local covers=updates.view=="covers"
                local tools=row("View   "..names[library.status].." · "..sorts[library.sort],nil,false,nil,"List view")
                tools.cells={
                    menu("list-status",names[library.status],statuses,library.status,function(v) read_library({status=v}) end,names,
                        function(v)
                            local count=0
                            for key,n in pairs(found.counts or {}) do if v=="all" or v==key then count=count+n end end
                            return count.." anime."
                        end),
                    menu("list-sort",sorts[library.sort],{"updated","title","score"},library.sort,function(v) read_library({sort=v}) end,sorts),
                    {id="list-view",label=covers and "Rows" or "Covers",tip=covers and "Show one anime per row, with a button for the next episode."
                        or "Show the list as a grid of covers.",run=function() save_update({view=covers and "rows" or "covers"}) end},
                    {id="list-search",label="Search",tip="Find an anime on your list by any of its titles.",run=function()
                        ui.text("Search your list",library.query,function(text) read_library({query=text:match("^%s*(.-)%s*$")}) end)
                    end},
                    {id="list-undo",label="Undo",tip=change and "Undo the last change: "..undo_text(change,list_status_labels).."." or "Nothing to undo yet.",
                        run=change and undo_change or nil},
                    {id="list-refresh",label="Refresh",tip="Read your list again from "..site..".",run=function()
                        read_library({refresh=true,page=library.page})
                    end},
                }
                tools.disabled=false
                if library.query~="" then
                    row("Clear search   "..library.query,function() read_library({query=""}) end,false,nil,"Clear list search")
                end
                local loading=found.status~=library.status or found.sort~=library.sort or (found.query or "")~=library.query
                if found.error then
                    state_row("My list","Could not be read","warn")
                    row("Try again",function() read_library({page=library.page}) end)
                elseif not found.items then row("My list   Loading…")
                else
                    heading(loading and "Loading…" or names[library.status].." · "..found.count..(found.pages>1 and " · page "..found.page.." of "..found.pages or ""))
                    if found.count==0 and not loading then row(library.query~="" and "No anime matches this search" or "Nothing here yet") end
                    local columns=covers and ui.tile_columns()
                    for i,item in ipairs(found.items) do
                        local key=item.key
                        if columns then
                            local n=math.floor((i-1)/columns)+1
                            if (i-1)%columns==0 then
                                local tiles=row("Covers "..n,nil,false,nil,"covers"..n)
                                tiles.cells,tiles.tiles,tiles.disabled,tiles.tip={},columns,false,nil
                            end
                            local cells=list[#list].cells
                            local detail=progress_text(item.progress,item.total)
                            cells[#cells+1]={label=item.title,cover=item.cover,progress=item.progress,total=item.total,
                                tip=detail..(item.score>0 and " · Score "..score_text(score_format,item.score) or "")..". Select to edit.",
                                run=function() open_entry(key) end}
                        else
                            local note={}
                            if library.status=="all" then note[1]=list_status_labels[item.status] end
                            if item.score>0 then note[#note+1]="Score "..score_text(score_format,item.score) end
                            item.note=#note>0 and table.concat(note," · ") or nil
                            media_row("anime"..key,item,function() open_entry(key) end,can_step(item) and function()
                                service("list-step",{key=key,progress=item.progress})
                            end or nil).tip="Select to edit this entry, or press + to record the next episode."
                        end
                    end
                    if found.pages>1 then
                        local pager=row("Page   "..found.page.." of "..found.pages,nil,false,nil,"List pages")
                        local function to(page_number)
                            return found.pages>=page_number and page_number>=1 and function()
                                ui.memory["My list"]=nil
                                read_library({page=page_number})
                            end or nil
                        end
                        pager.cells={{label="Previous page",run=to(found.page-1)},{label="Next page",run=to(found.page+1)}}
                        pager.disabled=false
                    end
                end
            end
        elseif page=="Edit entry" then
            -- One editor for the anime that is playing and for any anime opened from My list.
            local subject
            if picked then
                local found=type(answer.picked)=="table" and answer.picked or {}
                if found.key==picked then
                    subject=found
                    subject.pick=found.media
                end
            elseif valid_entry then
                subject={media=snap.match,title=snap.title,total=snap.total,entry=entry,details=answer.details,other=answer.other,
                    differences=answer.differences,cover=playing_cover(),offline=answer.offline}
            end
            local entry=subject and subject.entry
            if snap.private then row("List entry   Paused in a private session")
            elseif not entry then
                row(subject and subject.read_state=="offline" and "List status   Offline · no confirmed progress"
                    or picked and "List status   Loading…" or "List status   No list entry for the current file")
                if subject and subject.read_state=="offline" then
                    row("Try again",function() service("list-open",{key=picked}) end)
                end
            else
                local total=subject.total or 0
                local mine=draft_of(subject.media)
                local fields=mine.fields
                local details=type(subject.details)=="table" and subject.details.media==subject.media and subject.details or nil
                local other=both and type(subject.other)=="table" and subject.other or nil
                -- Sent edits stay visible until the answer is here. After a failure they can be sent again.
                if mine.sent and (mine.sent~=(answer.notice or "") or mp.get_time()-mine.sent_at>30) then mine.sent,mine.base=nil,nil end
                -- An edit that matches the entry is not a change, so it disappears once it is saved.
                local saved={status=entry.status,progress=entry.progress,["repeat"]=entry["repeat"] or 0}
                for key,value in pairs(details or {}) do saved[key]=value end
                if other and other.id and not alone then saved.priority,saved.tags=other.priority or 0,other.tags or "" end
                for key,value in pairs(fields) do if value==saved[key] then fields[key]=nil end end
                if fields.progress==nil and not mine.sent then mine.base=nil end
                local function value_of(key) if fields[key]~=nil then return fields[key] end; return saved[key] end
                local function set(key,value)
                    if mine.sent then return end
                    fields[key]=value
                    -- Remember what the edit started from, so a change made elsewhere is noticed.
                    if key=="progress" and not mine.base then mine.base=copy(entry) end
                end
                local changes={}
                local function describe(key,label,format)
                    if fields[key]~=nil then changes[#changes+1]=label.." "..format(saved[key]).." → "..format(fields[key]) end
                end
                local function shown(key,format)
                    local text=format(value_of(key))
                    return fields[key]~=nil and text.." · was "..format(saved[key]) or text
                end
                local function plain(value) return value==nil and "?" or value=="" and "None" or (tostring(value):gsub("\n"," ")) end
                local function on_off(value) return value and "On" or "Off" end
                local function status_name(value) return list_status_labels[value] or "Not on your list" end

                local progress=value_of("progress") or 0
                local head=media_row("List entry",{title=subject.title,progress=progress,total=total,cover=subject.cover or details and details.cover,
                    note=status_name(value_of("status"))..(subject.offline and " · Offline" or "")})
                head.span,head.media.large=3,true
                if other then
                    head.media.extra="MyAnimeList: "..(other.error or other.id and progress_text(other.progress,other.total).." · "..status_name(other.status)
                        or "not on your list")
                    if other.error then head.media.extra_state="warn" end
                end
                local differences=type(subject.differences)=="table" and subject.differences or {}
                if other and not other.error then
                    local function settle(use,label,question)
                        row(label,function() confirm(question.." · "..subject.title,function() service("read",{use=use,pick=subject.pick}) end) end)
                    end
                    if next(differences) then
                        for _,field in ipairs({{"progress","Episodes differ"},{"status","Status differs"},{"raw","Score differs"}}) do
                            local pair=differences[field[1]]
                            if pair then
                                local ours,theirs=tostring(pair[1]),tostring(pair[2])
                                if field[1]=="status" then ours,theirs=status_name(pair[1]),status_name(pair[2])
                                elseif field[1]=="raw" then
                                    ours=details and score_text(score_format,details.score) or pair[1].." / 100"
                                    theirs=score_text("POINT_10",math.floor(pair[2]/10))
                                end
                                state_row(field[2],"AniList "..ours.." · MyAnimeList "..theirs,"warn")
                            end
                        end
                        settle("anilist","Use AniList values","Copy the differing values from AniList to MyAnimeList")
                        settle("myanimelist","Use MyAnimeList values","Copy the differing values from MyAnimeList to AniList")
                    elseif entry.id and not other.id then settle("anilist","Add to MyAnimeList","Add your AniList entry to MyAnimeList")
                    elseif other.id and not entry.id then settle("myanimelist","Add to AniList","Add your MyAnimeList entry to AniList") end
                end

                local status=row("Status   "..shown("status",status_name))
                status.cells,status.disabled={},false
                for _,value in ipairs({"CURRENT","PLANNING","COMPLETED","REPEATING","PAUSED","DROPPED"}) do
                    status.cells[#status.cells+1]={label=list_status_labels[value],selected=value_of("status")==value,
                        tip=help("Status",page,true,{value}).options[1].detail,run=function()
                            set("status",value)
                            if value=="COMPLETED" and total>0 and fields.progress==nil then set("progress",total) end
                        end}
                end
                describe("status","Status",status_name)
                -- A number between minus and plus. Selecting the row types it.
                local function counter(key,label,highest)
                    local item=row(label.."   "..value_of(key),function()
                        ui.text(label..(highest and " (0 to "..highest..")" or ""),tostring(value_of(key)),function(text)
                            local n=tonumber(text)
                            if not n or n~=math.floor(n) or n<0 or n>(highest or 9999) then
                                return notice("Enter a whole number from 0"..(highest and " to "..highest or "")..".")
                            end
                            set(key,n)
                        end)
                    end,false,function(n) set(key,math.max(0,math.min(highest or 9999,value_of(key)+n))) end)
                    item.stepper,item.changed=true,fields[key]~=nil
                    item.note=fields[key]~=nil and "was "..saved[key] or nil
                end
                counter("progress","Episodes watched",total>0 and total or nil)
                if fields.progress then
                    local limit=other and other.id and (other.total or 0) or 0
                    changes[#changes+1]="Episodes "..entry.progress.." → "..fields.progress
                        ..(limit>0 and fields.progress>limit and " (MyAnimeList "..limit..")" or "")
                end
                if details then
                    local highest=({POINT_100=100,POINT_5=5,POINT_3=3})[score_format] or 10
                    local step=score_format=="POINT_10_DECIMAL" and .1 or 1
                    local function score_label(value) return score_text(score_format,value) end
                    local function set_score(value) set("score",math.floor(math.max(0,math.min(highest,value))/step+.5)/(step==1 and 1 or 10)) end
                    local score=value_of("score") or 0
                    local range="Enter 0 to "..highest..(step==1 and "." or ", with one decimal at most.")
                    local slider=row("Score   "..score_label(score),function()
                        ui.text("Score, 0 to "..highest,tostring(score),function(text)
                            local n=tonumber(text)
                            local parts=n and n/step
                            if not n or n<0 or n>highest or math.abs(parts-math.floor(parts+.5))>1e-6 then return notice(range) end
                            set_score(n)
                        end)
                    end,false,function(n) set_score((value_of("score") or 0)+n*step) end)
                    slider.slider={value=score,was=saved.score or 0,max=highest,step=step,set=set_score,text=score_label(score)}
                    slider.changed=fields.score~=nil
                    if fields.score~=nil then slider.tip=slider.tip.." It was "..score_label(saved.score).."."
                        ..(both and " MyAnimeList gets "..(score==0 and "no score" or mal_score(score_format,score).." / 10").."." or "") end
                    if fields.score~=nil then
                        changes[#changes+1]="Score "..score_label(saved.score).." → "..score_label(score)
                            ..(both and " (MyAnimeList "..(score==0 and "none" or mal_score(score_format,score))..")" or "")
                    end
                    counter("repeat","Rewatches",1000)
                    describe("repeat","Rewatches",tostring)
                    for _,field in ipairs({{"startedAt","Start date"},{"completedAt","Finish date"}}) do
                        local key,label=field[1],field[2]
                        choice(label,{"today","type","clear"},"",function(v)
                            if v=="today" then set(key,os.date("%Y-%m-%d"))
                            elseif v=="clear" then set(key,"")
                            else ui.text("Year, or year-month, or year-month-day",value_of(key) or "",function(text)
                                text=text:match("^%s*(.-)%s*$")
                                if text=="" or text:match("^%d%d%d%d$") or text:match("^%d%d%d%d%-%d%d$")
                                    or text:match("^%d%d%d%d%-%d%d%-%d%d$") then set(key,text)
                                else notice("Enter a date such as 2026-12-23, 2026-12 or 2026.") end
                            end) end
                        end,shown(key,plain),{today="Today",type="Type a date",clear="Clear"})
                        describe(key,label,plain)
                    end
                    local tagged=alone or other and other.id
                    if not tagged then fields.priority,fields.tags=nil,nil end
                    local hidden=0
                    for _,key in ipairs({"notes","private","hiddenFromStatusLists","favourite","priority","tags"}) do
                        if fields[key]~=nil then hidden=hidden+1 end
                    end
                    local more=row((more_open and "Fewer fields" or "More fields").."   "..(hidden>0 and hidden.." changed · " or "")
                        ..(alone and "Notes, priority, tags" or tagged and "Notes, privacy, favourite, tags" or "Notes, privacy, favourite"),
                        function() more_open=not more_open end,false,nil,"More fields")
                    more.dropdown,more.expanded=not more_open,more_open
                    if more_open then
                        -- The editor is one line, so line breaks are shown as a mark and turned back afterwards.
                        row("Notes   "..shown("notes",plain),function()
                            ui.text("Notes",(value_of("notes") or ""):gsub("\n","↵"),function(text)
                                set("notes",text:gsub("↵","\n"):match("^%s*(.-)%s*$"))
                            end)
                        end)
                        if not alone then
                            for _,field in ipairs({{"private","Private"},{"hiddenFromStatusLists","Hide from status lists"},{"favourite","Favourite"}}) do
                                local key=field[1]
                                switch(field[2],value_of(key)==true,function() set(key,not value_of(key)) end)
                            end
                        end
                    end
                    local function priority_name(value) return priorities[value or 0] end
                    if more_open and tagged then
                        choice("Priority",{"0","1","2"},tostring(value_of("priority") or 0),function(v) set("priority",tonumber(v)) end,
                            shown("priority",priority_name),{["0"]="Low",["1"]="Medium",["2"]="High"})
                        row("Tags   "..shown("tags",plain),function()
                            ui.text("Tags, separated by commas",value_of("tags") or "",function(text)
                                local tags={}
                                for tag in text:gmatch("[^,]+") do
                                    tag=tag:match("^%s*(.-)%s*$")
                                    if tag~="" then tags[#tags+1]=tag end
                                end
                                set("tags",table.concat(tags,", "))
                            end)
                        end)
                    end
                    describe("notes","Notes",plain)
                    describe("private","Private",on_off)
                    describe("hiddenFromStatusLists","Hide from status lists",on_off)
                    describe("favourite","Favourite",on_off)
                    describe("priority","Priority",priority_name)
                    describe("tags","Tags",plain)
                end

                local function save()
                    local sending=copy(fields)
                    local base=copy(mine.base or entry)
                    base.session=entry.session
                    local target=sending.progress
                    mine.sent,mine.sent_at=answer.notice or "",mp.get_time()
                    -- Moving forward goes through the progress update, which can send one episode at a time.
                    if target and target>entry.progress then
                        local chosen=sending.status
                        sending.progress,sending.status=nil,nil
                        service("write",{pick=subject.pick,base=base,target=target,status=chosen,fields=next(sending) and sending or nil})
                    else service("edit-entry",{pick=subject.pick,base=base,fields=sending}) end
                end
                if #changes>0 then
                    local count=#changes..(#changes==1 and " change" or " changes")
                    if mine.sent then row("Saving…")
                    else
                        local item=row((entry.id and "Save   " or "Add to list   ")..count,function()
                            if not entry.id and not fields.status then return notice("Choose a status to add this anime to your list.") end
                            -- Undo takes back every edit, but not the separate activity of each episode in between.
                            if fields.progress and fields.progress>entry.progress+1 and updates.step~=false then
                                confirm((both and "AniList and MyAnimeList" or account.name or site).." · "..subject.title.." · "..table.concat(changes," · ")
                                    .." · Records episodes "..(entry.progress+1).." to "..fields.progress.." one at a time",save)
                            else save() end
                        end,true,nil,"Save entry")
                        item.footer=(entry.id and "Save " or "Add with ")..count
                        item.tip=table.concat(changes," · ")..". The entry is read again first, and nothing is sent if it changed in the meantime."
                        row("Discard edits",function() drafts[subject.media]=nil end)
                    end
                end
                undo_row()
                if not picked and snap.watch_episode and tonumber(snap.episode) and tonumber(snap.episode)~=entry.progress then
                    row(snap.film and "Mark film watched" or "Mark current episode watched",function() submit_progress(tonumber(snap.episode)) end)
                end
                row("Refresh list entry",function() service("read",{pick=subject.pick}) end)
                local function remove(label,where,args)
                    row(label,function()
                        confirm("Remove "..subject.title.." from "..where.."? Its progress, score, dates and notes there are deleted. Undo last change can put them back, but not custom lists or advanced scores.",function()
                            args.base,args.pick=copy(entry),subject.pick
                            service("remove-entry",args)
                        end)
                    end)
                end
                if entry.id then
                    remove("Remove from "..site,site,{})
                    if other and other.id then remove("Remove from both lists","AniList and MyAnimeList",{both=true}) end
                elseif other and other.id then remove("Remove from MyAnimeList","MyAnimeList",{both=true})
                end
            end
        elseif page=="Disconnect account" or page=="Disconnect MyAnimeList" then
            local mine=page=="Disconnect MyAnimeList"
            local user=mine and mal_account or snap.anilist or account
            local op,args=mine and "mal-disconnect" or "disconnect",{forget_queue=mine or nil,notice_page="Accounts"}
            if not user.name then row("Account   Not signed in"); return list end
            row("Account   "..user.name)
            row("Keep local watch history",function()
                confirm("Disconnect "..user.name.."? Keep local watch history and cancel queued updates.",function()
                    service(op,args); ui.back()
                end)
            end)
            row("Forget local watch history",function()
                confirm("Disconnect "..user.name.." and forget local history? This clears local watch times, cached progress and pending updates.",function()
                    args.forget_history=true; service(op,args); ui.back()
                end)
            end)
        elseif page=="Pending updates" then
            choice("If already on AniList",{"label","remove"},updates.already_done or "label",
                function(v) save_update({already_done=v}) end,nil,{label="Label it",remove="Remove it"})
            choice("If changed on AniList",{"rebuild","conflict"},updates.changed or "rebuild",
                function(v) save_update({changed=v}) end,nil,{rebuild="Rebuild the update",conflict="Mark as conflict"})
            -- AniList keeps one progress number per anime, so only the newest update for each can be applied.
            local newest={}
            for _,prop in ipairs(snap.pending or {}) do
                if prop.episode>(newest[prop.media] or 0) then newest[prop.media]=prop.episode end
            end
            if #(snap.pending or {})>0 then
                local item=row("Filter updates",function() ui.text("Filter by title or episode",pending_filter,function(value) pending_filter=value end) end)
                item.tip="Search pending proposals by anime title or episode number. Filtering changes the display only. Open the matching episode to verify and apply an update."
                if pending_filter~="" then row("Clear filter",function() pending_filter="" end) end
            end
            local visible=0
            for _,item in ipairs(snap.pending or {}) do
                local prop=item
                local label=(prop.title~="" and prop.title or ("AniList "..prop.media)).." · Episode "..prop.episode
                if label:lower():find(pending_filter:lower(),1,true) then
                    visible=visible+1
                    -- One label per update says what it is waiting for.
                    local current=snap.allowed and snap.watch_episode and prop.media==snap.match and prop.episode==tonumber(snap.episode)
                    local listed=valid_entry and prop.media==snap.match and entry.id and (prop.base or {}).progress~=nil
                    local review=type(prop.review)=="table" and prop.review or {}
                    local checked=review.checked and os.time()-review.checked<=600
                    local older=prop.episode<(newest[prop.media] or 0)
                    local state=older and "Covered by episode "..newest[prop.media]
                        or review.state=="done" and "Already on AniList"
                        or checked and review.state=="conflict" and "Changed on AniList"
                        or checked and review.state=="ready" and (review.rebuilt and "Rebuilt" or "Checked")
                        or prop.offline and "Needs a refresh"
                        or (listed and entry.progress~=prop.base.progress) and "Conflict"
                        or prop.needs_review and not current and "Unconfirmed"
                        or current and "Ready" or "Play to apply"
                    local tips={
                        ["Already on AniList"]="AniList already has episode "..tostring(review.progress or prop.episode).." or later. Nothing will be sent. Remove clears this update.",
                        ["Changed on AniList"]="Your AniList entry changed after this update was proposed. Play the episode to review it again, or skip it. If changed on AniList can rebuild it instead.",
                        Checked="AniList still matches this update. Review and apply it below.",
                        Rebuilt="Your AniList entry changed, so this update was rebuilt from it. Review the new change below before applying.",
                    }
                    if older then tips[state]="Applying the update for episode "..newest[prop.media].." records this episode too." end
                    row(label.."   "..state,nil,false,nil,"Proposal "..prop.key).tip=tips[state] or ({
                        ["Needs a refresh"]="AniList could not be read when this update was proposed. Play the episode or select Check now to read your list again.",
                        Conflict="Your AniList progress changed after this update was proposed. Review it against the current list before applying.",
                        Unconfirmed="An earlier attempt to send this update could not be confirmed. Play the episode to review it against your list.",
                        Ready="The episode is playing. Review and apply the update below.",
                        ["Play to apply"]="Play this episode to review and apply its update."})[state]
                    if prop.media==snap.match and snap.allowed and (prop.offline or state=="Conflict") then
                        row("Check now",function() service("read"); refresh() end,false,nil,"Check pending "..prop.key)
                    end
                    if current and not prop.offline then review_update(prop)
                    elseif not older and review.state=="done" then
                        row("Remove "..label,function() service("skip",{proposal=prop.key}) end,false,nil,"Remove "..prop.key)
                    elseif not older and checked and review.state=="ready" then review_update(prop,true)
                    elseif not older and not (checked and review.state=="conflict") then
                        row("Review now",function() service("check-pending",{proposal=prop.key}); refresh() end,false,nil,"Review "..prop.key)
                    end
                    if review.state~="done" then
                        row("Skip "..label,function() confirm("Skip "..label,function() service("skip",{proposal=prop.key}) end) end)
                    end
                end
            end
            if #(snap.pending or {})==0 then row("No pending updates") end
            if #(snap.pending or {})>0 and visible==0 then row("No updates match the filter") end
        elseif page=="Saved data" then
            local counts=snap.record_counts or {}
            for _,group in ipairs(saved_groups) do
                local name,count=group[1],0
                for _,category in ipairs(group[2]) do count=count+(counts[category] or 0) end
                opens(row(name.."   "..count,function() filter=""; ui.push(name) end))
            end
            opens(row("Settings transfer",function() ui.push("Settings transfer") end))
            local months=(snap.watch_retention or {}).months or 3
            row("Watch data retention   "..(months==0 and "Never expire" or months..(months==1 and " month" or " months")),function()
                ui.text("Keep local watch data for months (0 for no expiry)",tostring(months),function(value)
                    local n=tonumber(value)
                    if not n or n~=math.floor(n) or n<0 or n>120 then return notice("Enter 0 to 120 months.") end
                    apply("watch-retention",{months=n},"global")
                    service("sweep-watch")
                end)
            end)
            row("Reset all watch data",function()
                confirm("Clear local watch timers, viewing cycles, progress history and pending updates for every account on this install? Saved settings and your AniList list entries stay as they are.",function()
                    service("reset-watch",{notice_page="Saved data"})
                end)
            end)
            row("Reset everything",function() confirm("Clear local profiles, matches, caches and watch history, disconnect AniList, and restore the defaults from rich-presence.conf.",function()
                scopes={}; service("reset")
            end) end)
        elseif page=="Settings transfer" then
            local function transfer(op,prompt)
                ui.text(prompt,options.settings_export_path or "",function(path)
                    if path=="" then return notice("Enter an absolute path to a JSON file.") end
                    if op=="export-settings" then service(op,{path=path})
                    else confirm("Import settings from "..path.."? Matching saved profiles and rules will be replaced.",
                        function() scopes={}; service(op,{path=path,notice_page="Settings transfer"}) end) end
                end)
            end
            row("Export settings",function() transfer("export-settings","Save settings to a new JSON file") end)
            row("Import settings",function() transfer("import-settings","Open a settings JSON file") end)
        elseif page=="Saved choices" then
            local count,shown=(snap.record_counts or {}).choice or 0,0
            if count>6 or filter~="" then
                row("Filter choices"..(filter~="" and "   "..filter or ""),function() ui.text("Filter saved choices",filter,function(v) filter=v end) end)
                if filter~="" then row("Clear search",function() filter="" end) end
            end
            for _,item in ipairs(snap.records or {}) do
                local saved=item.category=="choice" and item.choice
                if saved and (item.scope.." "..(item.label or "").." "..title_name(saved)):lower():find(filter:lower(),1,true) then
                    shown=shown+1
                    local none=saved.provider=="none"
                    local title=none and (item.label~="" and item.label or "Unnamed") or title_name(saved)
                    local detail=(none and "Not recognized" or item.label or "").." · "..choice_reach(item.scope)
                    local entry=opens(row(title.."   "..detail,function() record=item; ui.push("Saved choice") end,false,nil,"choice:"..item.scope))
                    entry.media={cover=text_or(saved.cover),title=title,detail=detail,kind=cover_kind(saved)}
                    entry.span,entry.tip=2,"Change or forget this choice."
                end
            end
            if shown==0 then
                row(count==0 and "No saved choices" or filter=="" and "Loading choices…" or "No matching choices",nil,false,nil,"No choices").tip=
                    "Titles you pick in the prompt are listed here, together with the files and series you left unrecognized."
            elseif count>1 then
                row("Forget all   "..count,function() confirm("Forget all "..count.." saved choices? These files go back to automatic recognition.",function()
                    service("clear",{category="choice",notice_page=page})
                end) end)
            end
        elseif page=="Saved choice" and record then
            local item
            for _,other in ipairs(snap.records or {}) do if other.category=="choice" and other.scope==record.scope then item=other end end
            if not item then
                row("This choice was forgotten",nil,false,nil,"Forgotten").tip="Recognition decides again. Press Ctrl+Z to bring the choice back."
                return list
            end
            local saved,scope_name=item.choice or {},item.scope
            local none=saved.provider=="none"
            local change=function(op) request("choice",{scope=scope_name,op=op}); refresh() end
            row("File name says   "..(item.label or ""),nil,false,nil,"File name says")
            row("Your answer   "..(none and "Not recognized" or title_name(saved)),nil,false,nil,"Your answer")
            row("Used for   "..choice_reach(scope_name),nil,false,nil,"Used for")
            local place=scope_name:match("^file:(.*)$") or scope_name:match("^series:([^|]*)|")
            if place and place~="" then row("Where   "..place,nil,false,nil,"Where").tip=place end
            if saved.saved then row("Saved on   "..os.date("%d %b %Y",saved.saved),nil,false,nil,"Saved on") end
            heading("Change it")
            local kinds={anilist="anilist",["tmdb-movie"]="tmdb-movie",wikidata="tmdb-movie",["tmdb-tv"]="tmdb-tv",tvmaze="tmdb-tv",musicbrainz="musicbrainz"}
            local provider=record.look or kinds[saved.provider] or scope_name:match("^song:") and "musicbrainz" or "anilist"
            if snap.has_file and snap.allowed then
                choice("Look for",{"anilist","tmdb-movie","tmdb-tv","musicbrainz"},provider,function(v) record.look=v; ui.draw() end,nil,
                    {anilist="Anime",["tmdb-movie"]="Film",["tmdb-tv"]="TV show",musicbrainz="Music"})
            end
            row("Choose another title",snap.has_file and snap.allowed and function()
                ui.text("Search for a title",item.label or "",function(q)
                    if q:match("%S") then start_search(provider,q,"file",nil,scope_name) end
                end)
            end or nil).tip="Search for the right title. A file has to be open for this."
            if not none then row("Leave it unrecognized",function() change("none") end).tip="Show only the plain file name for it: no cover, lookups or tracking. You can undo this." end
            row("Forget this choice",function() change("forget") end).tip="Go back to automatic recognition. You can undo this."
        elseif category_for(page) then
            local cat=category_for(page)
            local label,description=saved_categories[cat][1],saved_categories[cat][2]
            local count=(snap.record_counts or {})[cat] or 0
            local shown=0
            local function clear(scope)
                local suffix=scope and (" ("..scope..")") or " (all "..count..")"
                confirm("Clear "..label:lower()..suffix.."? "..description,function()
                    if cat=="save-scopes" then scopes={} end
                    service("clear",{category=cat,scope=scope,notice_page=page})
                end)
            end
            if count>0 then
                row("Filter records"..(filter~="" and "   "..filter or ""),function()
                    ui.text("Filter this category",filter,function(v) filter=v end)
                end)
                if filter~="" then row("Clear search",function() filter="" end) end
                if cat=="cache" or cat=="watch" or cat=="pending" or cat=="skipped" or cat=="history" or cat=="entry" or cat=="lastfm-queue" or cat=="mal-queue" then
                    row("Clear all   "..count,function() clear() end).tip=description.." This applies to every record in this category."
                end
            end
            for _,item in ipairs(snap.records or {}) do
                if item.category==cat and ((item.label or "").." "..item.scope):lower():find(filter:lower(),1,true) then
                    shown=shown+1
                    local title,value=label,item.scope
                    if cat=="cache" then
                        local kind=item.label or ""
                        title=kind:gsub("^v%d+:",""):gsub("^music%-v%d+:","Music · "):gsub(":"," · ")
                        if title=="" then title="Cached result" end
                        value=item.expires and item.expires>0 and
                            (item.expires<os.time() and "Expired" or "Expires "..os.date("%d %b",math.floor(item.expires))) or "Cached"
                    elseif cat=="lastfm-queue" then
                        title=(item.artist or "?").." – "..(item.track or "?")
                        value=item.timestamp and item.timestamp>0 and os.date("%d %b, %H:%M",math.floor(item.timestamp)) or "Queued"
                    elseif cat=="lastfm-history" then
                        title,value="Recent scrobbles",tostring(item.tracks or 0)..((item.tracks==1) and " play" or " plays")
                    elseif cat=="watch" or cat=="history" or cat=="pending" or cat=="skipped" or cat=="entry" then
                        local _,media,episode,cycle=item.scope:match("^([^/]+)/(%d+)/(%d+)/(%d+)$")
                        if media then title,value="AniList "..media,"Episode "..episode.." · Cycle "..(tonumber(cycle)+1)
                        else
                            media=item.scope:match("^[^/]+/(%d+)$")
                            if media then title,value="AniList "..media,label end
                        end
                    end
                    local record_row=row(title.."   "..value,function()
                        if cat=="match" then record=item; ui.push("Saved match")
                        else clear(item.scope) end
                    end,false,nil,cat..":"..item.scope)
                    record_row.tip=description.." Record key "..item.scope
                    record_row.opens=cat=="match"
                end
            end
            if shown==0 then row(count==0 and "No saved records" or filter=="" and "Loading records…" or "No matching records") end
        elseif page=="Saved profiles" or page=="Saved matches" or page=="Saved caches" or page=="Saved AniList data"
            or page=="Saved Last.fm data" or page=="Saved MyAnimeList data" then
            local counts=snap.record_counts or {}
            for _,group in ipairs(saved_groups) do
                if group[1]==page then
                    for _,key in ipairs(group[2]) do
                        local name,description=saved_categories[key][1],saved_categories[key][2]
                        opens(row(name.."   "..(counts[key] or 0),function() filter=""; ui.push(key=="choice" and name or "Saved: "..name) end)).tip=description
                    end
                    break
                end
            end
        elseif page=="Saved match" and record then
            row("Scope   "..record.scope)
            for _,field in ipairs({{"id","Pinned AniList ID"},{"not_anime","Non-anime flag"},{"offset","Episode offset"},{"episode","Corrected episode"}}) do
                local key,label=field[1],field[2]
                if record.fields[key]~=nil then
                    row(label.."   "..tostring(record.fields[key]),function()
                        local target=record.scope
                        confirm("Forget "..label.." for "..target..". Other fields stay saved.",function()
                            service("clear",{category="match",scope=target,field=key}); record.fields[key]=nil
                        end)
                    end)
                end
            end
        elseif page=="Updates" then
            local updates,look=options.updates,snap.panel_options or {}
            local info,build=updates and updates.info or {},options.build_info or {}
            local newer,ready=info.latest or "",info.ready or ""
            local function megabytes(size) return (size or 0)>0 and string.format("%.0f MB",math.max(1,size/1048576)) or nil end
            row("Installed version   "..(build.version and "v"..build.version or "Built from source"),nil,false,nil,"Installed version")
            if updates then
                -- A row keeps its place while it works, so that a second Enter doesn't land on the next one.
                local busy,doing=updates.busy,updates.doing or ""
                local function when_free(fn) return function() if not updates.busy then fn() end end end
                if ready~="" then
                    state_row("Update","v"..ready.." is installed when mpv closes","ok")
                    row("Don't install it",when_free(function() updates.run("cancel") end))
                elseif newer~="" then
                    state_row("Update","v"..newer.." is out","warn")
                    row(doing=="install" and "Downloading v"..newer.."…"
                        or "Install v"..newer..(megabytes(info.size) and " ("..megabytes(info.size)..")" or ""),
                        when_free(function() updates.install() end),true,nil,"Install update")
                end
                if newer~="" then link("What's new","https://github.com/Sirye8/mpv-rich-presence/releases/tag/v"..newer,"The release notes.","Release notes") end
                local checked=(info.checked or 0)>0 and os.date("%d %b, %H:%M",math.floor(info.checked)) or "Not yet"
                row("Check now   "..((doing=="check" or doing=="auto") and busy or checked=="Not yet" and "Not checked yet" or "Last "..checked),
                    build.version and when_free(function() updates.run("check") end) or nil,false,nil,"Check now")
                if info.error then row(info.error,nil,false,nil,"Update error") end
                if (info.failed or "")~="" then
                    state_row("Last update","v"..info.failed.." failed, your version was kept","warn")
                end
                heading("By itself")
                switch("Check for updates",look.update_check~=false,function()
                    keep_look({update_check=look.update_check==false}); refresh()
                end)
                if look.update_check~=false then
                    switch("Install updates by itself",look.update_auto==true,function()
                        keep_look({update_auto=look.update_auto~=true}); refresh()
                        if look.update_auto and newer~="" and ready=="" then updates.install() end
                    end)
                end
                if updates.added then
                    heading("More for mpv")
                    state_row("mpv-aura-osd","Installed","ok")
                    for _,name in ipairs(updates.added.others or {}) do row("Then take "..name.." out of scripts",nil,false,nil,"Left to do") end
                    if mp.get_property("osc")~="no" then row("Then add osc=no to mpv.conf",nil,false,nil,"Left to do osc") end
                    row("It starts the next time you open mpv",nil,false,nil,"Starts later")
                elseif updates.companion_missing() then
                    heading("More for mpv")
                    row("Get mpv-aura-osd"..(doing:find("companion",1,true) and "   "..busy or ""),when_free(function()
                        updates.run("companion",function(found)
                            local other=found.companion
                            if found.error or not other then return end
                            if not other.available then return notice("mpv-aura-osd has no release yet.") end
                            if not ui.open or ui.page~="Updates" then return end
                            confirm("Download mpv-aura-osd v"..other.version..(megabytes(other.size) and " ("..megabytes(other.size)..")" or "")
                                .." from github.com/Sirye8/mpv-aura-osd into your mpv folder? It is another look for mpv's controls and"
                                .." starts the next time you open mpv. It needs osc=no in mpv.conf and no other controls such as uosc."
                                .." You change those yourself. Files you already have stay as they are.",function()
                                updates.run("get-companion",function(done)
                                    local now=done.companion
                                    if not now or not now.installed then return notice(done.error or "mpv-aura-osd could not be installed.") end
                                    updates.added=now
                                    refresh()
                                end)
                            end)
                        end)
                    end),false,nil,"Get mpv-aura-osd")
                end
            else row("Updates aren't available here",nil,false) end
        elseif page=="Diagnostics" then
            local build=options.build_info or {}
            local release="v"..(build.version or snap.version or "dev")
            if build.commit then release=release.." · "..tostring(build.commit):sub(1,7) else release=release.." · source build" end
            if build.platform then release=release.." · "..build.platform.." "..(build.architecture or "") end
            row("Release   "..release,nil,false,nil,"Release")
            heading("Status")
            state_row("Sharing",snap.reason or "Waiting",sharing_state(snap.reason))
            local sdk=snap.sdk or "Waiting"
            state_row("Discord connection",sdk=="Published" and "Connected" or sdk=="Cleared" and "Card cleared" or sdk,
                sdk=="Published" and "ok" or (sdk:match("^Error") or sdk:match("timed out")) and "error" or nil)
            if (snap.last_published or 0)>0 then row("Last Discord publish   "..clock_time(snap.last_published)) end
            for _,user in ipairs({{"AniList account",snap.anilist or {}},{"MyAnimeList account",mal_account}}) do
                state_row(user[1],user[2].expired and "Needs reconnecting" or user[2].name and "Connected" or "Not connected",
                    user[2].expired and "warn" or user[2].name and "ok" or nil)
            end
            state_row("Settings",snap.configured and "Loaded" or "Waiting",snap.configured and "ok" or "warn")
            if options.helper_status then row("Python helper   "..options.helper_status()) end
            -- Hosted services show their last outcome and when it happened.
            local hosted=snap.hosted or {}
            for _,service in ipairs({{"tmdb-relay","TMDB relay"},{"anilist-signin","AniList sign-in service"},{"myanimelist","MyAnimeList"}}) do
                local entry=hosted[service[1]]
                local value=entry and entry.state or "Not used yet"
                if service[1]=="tmdb-relay" and options.tmdb_key~="" then value="Not used · personal TMDB token" end
                if entry and entry.retry_after then value=value.." · retry in "..entry.retry_after.." s" end
                if entry and entry.time then value=value.." · "..os.date("%H:%M",math.floor(entry.time)) end
                state_row(service[2],value,entry and (entry.state=="OK" and "ok" or "warn") or nil)
            end
            heading("This file")
            row("Publisher   "..(snap.owner and "This window" or "Other window"))
            row("Lookup   "..(snap.allowed and "Allowed" or "Blocked"))
            row("Recognition status   "..tostring(snap.recognition_status or "Waiting"))
            row("Recognition source   "..tostring(snap.provider or "local"))
            row("Recognition set by   "..rule_from(snap.source_scope))
            row("Match set by   "..rule_from(snap.match_scope))
            row("Appearance set by   "..rule_from(snap.appearance_scope))
            row("Tracking   "..(snap.track_allowed and "Eligible" or "Off or excluded"))
            if answer.last_read then row("Last list read   "..os.date("%H:%M:%S",math.floor(answer.last_read))) end
            if answer.last_write then row("Last list write   "..os.date("%H:%M:%S",math.floor(answer.last_write))) end
            local synced=account.id and (both and "Both" or site) or "Not connected"
            row("Tracking list   "..synced,nil,false,nil,"Tracking list")
            row("AniList ID   "..tostring(snap.match or 0)); row("Preset   "..((snap.appearance or {}).preset or "original"))
            row("Account operation   "..(answer.message or "None"))
        end
        if status then row(status,nil,false,nil,"Message").fixed=true end
        if alone and list_pages[page] then
            for _,item in ipairs(list) do
                if not item.fixed then item.label,item.tip=site_words(item.label),site_words(item.tip) end
            end
        end
        return list
    end
    home=make_home({sections=sections,page_name=page_name,rows=rows,pick=pick,pick_title=options.pick_title,help=function(key) return help(key) end,notice=notice,
        ui=function() return ui end,snap=function() return snap end,save_options=save_options,
        keep_look=function(values) keep_look(values) end,reset_look=function(...) reset_look(...) end,
        theme_name=function() return options.link and options.link.look(snap.panel_options) and "mpv-aura-osd" or theme_names[themes.settings(snap.panel_theme).preset] end,
        update_state=function()
            local info=options.updates and options.updates.info or {}
            return (info.ready or "")~="" and "v"..info.ready.." ready" or (info.latest or "")~="" and "v"..info.latest.." is out"
                or (options.build_info or {}).version and "v"..options.build_info.version or nil
        end,
        request=function(action,fields) request(action,fields); refresh() end,
        apply=function(category,values) request("apply",{category=category,values=values,scope="global"}); refresh() end})
    -- What a new place, size or zoom changes at once, before the plugin has answered.
    keep_look=function(values)
        snap.panel_options=snap.panel_options or {}
        for key,value in pairs(values) do snap.panel_options[key]=value end
        save_options(values)
    end
    reset_look=function(...)
        for _,key in ipairs({...}) do if snap.panel_options then snap.panel_options[key]=nil end end
        request("clear",{category="panel-options",fields={...}})
    end
    ui=make_sheet({over=options.link and options.link.over,sections=sections,sizable=true,place=function()
            local look=snap.panel_options or {}
            if not look.lock_all then return look end
            local place=copy(look)
            place.lock_place,place.lock_size=true,true
            return place
        end,save_place=function(values)
            ui.moved=values.zoom and "Zoom" or (values.width or values.height) and "Panel size" or "Panel position"
            keep_look(values)
        end,
        reset_place=function(what) if what=="size" then reset_look("width","height") else reset_look("x","y") end end,
        search=function() if ui.page=="Menu" then home.search() end end,arrange=home.arrange,
        header_button=function(page)
            if page=="Menu" then return {glyph="edit",label="Edit home page",tip=help("Edit home page"),run=function() home.clear(); ui.push("Edit home") end} end
        end,
        density=function() return (snap.panel_options or {}).density end,motion=function() return options.motion_of(snap.panel_options or {}) end,above=options.prompt_bounds,
        resume=function() return (snap.panel_options or {}).resume==true end,rows=rows,refresh=refresh,notice=notice,scale=options.menu_scale,
        avatar=options.avatar,backdrop=options.backdrop,glass=options.glass,screenshot_keys=options.screenshot_keys,pace=options.pace,moved=function() if options.link then options.link.moved() end end,
        raised=function() return options.link and options.link.layer() or 0 end,blur_works=options.blur_works,theme=panel_theme,card_images=options.card_images,covers=options.covers,
        -- Now playing and the card editing pages show the outgoing card.
        card_preview=function(page)
            local card=snap.card or {}
            if not card.name or not (page=="Now playing" or card_pages[page]) then return nil end
            return {header=card.type or "Playing",name=card.name,details=card.details,state=card.state,
                start=tonumber(card.start),["end"]=tonumber(card["end"]),buttons=card.buttons,
                large_image=type(card.large_image)=="string" and card.large_image:match("^https://") and card.large_image or nil,
                small_image=type(card.small_image)=="string" and card.small_image:match("^https://") and card.small_image or nil}
        end,
        card_scale=function() return ({small=.8,large=1.25})[(snap.panel_options or {}).card_size] or 1 end,
        page_name=page_name,
        animate=options.menu_animations,help=help,changed=clear_notice,position=function()
            return snap.panel_position and snap.panel_position~="" and snap.panel_position or config_position
        end,
        before_leave=function(page)
            if page=="Menu" then
                if home.clear() then ui.draw(); return false end
            end
            return true
        end,
        undo=function() request("undo"); refresh() end,
        closed=function() home.clear(); drafts={}; pending=nil; clear_notice(); if ui.terminal then mp.set_property("term-status-msg",ui.old_term or "") end end})
    -- The panel opens on the current file, with search one step above it.
    if ui.memory then ui.memory.Menu={focus=1,top=1,id="Now playing"} end
    ui.update=function(value)
        if not ui.open then return end
        local key=tostring(value.session).."/"..tostring(value.match).."/"..tostring((value.account or {}).generation)
        if key~=edit_key then
            local same=(snap.account or {}).generation==(value.account or {}).generation
            -- Edits of the anime that was playing go with it. One that is open from My list keeps them.
            local kept=same and picked and picked_media
            drafts={[kept or 0]=kept and drafts[kept] or nil}
            if not same then picked=nil; library.page=1 end
            pending=nil; edit_key=key
        end
        if (snap.session~=value.session or (snap.account or {}).generation~=(value.account or {}).generation)
            and ui.dismiss_choices then ui.dismiss_choices(false) end
        -- The rows differ by tracked list, so a page opened before the first snapshot starts at its top.
        if mal_alone()~=((value.account or {}).site=="myanimelist") and ui.memory then ui.memory[ui.page]=nil end
        snap,fresh=value,{}
        if options.pace then options.pace.light((value.panel_options or {}).light_video==true) end
        home.update(value)
        for page,scope in pairs(scopes) do
            if (snap.save_scopes or {})[page]==scope then scopes[page]=nil end
        end
        local answer=value.service or {}
        local current=answer.context==value.session and answer.generation==(value.account or {}).generation
        if current and answer.library then library_asked=false end
        if current and picked and (answer.picked or {}).key==picked then picked_asked,picked_media=false,answer.picked.media end
        if (value.account or {}).id and not value.private then
            -- A new file clears the last answers, and so does an account change.
            if ui.page=="My list" and not library_asked and not (current and answer.library) then read_library({page=library.page}) end
            if ui.page=="Edit entry" and picked and not picked_asked and not (current and (answer.picked or {}).key==picked) then
                picked_asked=true
                service("list-open",{key=picked})
            end
        end
        if (ui.page=="Menu" or ui.page=="AniList" or ui.page=="Now playing" or ui.page=="Edit entry") and value.allowed and (value.match or 0)>0 and (value.account or {}).id and last_read~=key then
            last_read=key; service("read",{quiet=true})
        end
        ui.draw()
    end
    -- The plugin says when a setting was saved. The pill repeats it and offers to take it back.
    ui.saved=function(undone)
        if undone then
            ui.moved=nil
            if options.message then options.message("Change undone",nil,"back") end
            return
        end
        local dragged=ui.moved or not ui.open or ui.page=="Edit home"
        local name=ui.moved or ui.open and changed_name(ui.page) or "Pill position"
        ui.moved=nil
        if options.message then
            -- What was just dragged can be locked right there.
            local lock=({["Panel position"]="lock_place",["Pill position"]="lock_place",["Panel size"]="lock_size",Zoom="lock_size",["Home page"]="lock_layout"})[name]
            if (snap.panel_options or {})[lock or ""] or not dragged then lock=nil end
            options.message(ui.locked and "Locked" or name.." saved",{{label="Undo",tip="Put it back the way it was. In the panel, Ctrl+Z does the same.",run=function()
                request("undo"); if ui.open then refresh() end
            end},lock and {label="Lock",tip="Keep it like this, so it cannot be dragged by accident. Panel look has the switch.",run=function()
                ui.locked=true
                if ui.open then keep_look({[lock]=true}); refresh() else save_options({[lock]=true}) end
            end} or nil},"track")
            ui.locked=nil
        end
    end
    return ui
end
