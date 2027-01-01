// SPDX-License-Identifier: AGPL-3.0-or-later
// From a played file to what the card shows, with made-up services and real files in a temporary folder.
#include "fixture_web.hpp"
#include "mpv_rich_presence/link.hpp"
#include "mpv_rich_presence/media_lookup.hpp"
#include "mpv_rich_presence/sidecars.hpp"

#include <chrono>
#include <filesystem>
#include <fstream>
#include <iostream>

using namespace mpvrp;
using nlohmann::json;
namespace fs = std::filesystem;

// A drive of its own on each system, outside the user's home folder.
#ifdef _WIN32
#define DRIVE "Z:"
#else
#define DRIVE "/mnt/z"
#endif

static int failed = 0;
#define CHECK(condition) do { if (!(condition)) { ++failed; std::cerr << __FILE__ << ':' << __LINE__ << ": " #condition "\n"; } } while (false)

namespace
{
    json entry(int id, const std::string& name, int episodes = 12, const std::string& format = "TV", int minutes = 24)
    {
        return {{"id", id}, {"idMal", id + 1000}, {"title", {{"romaji", name}}}, {"synonyms", json::array()}, {"format", format}, {"episodes", episodes}, {"duration", minutes},
            {"popularity", 50000}, {"averageScore", 80}, {"startDate", {{"year", 2020}}}, {"relations", {{"edges", json::array()}}}, {"status", "FINISHED"}};
    }
    json song(const std::string& id, const std::string& name, const std::string& artist, const std::string& album, const std::string& release, const std::string& group)
    {
        return {{"id", id}, {"title", name}, {"length", 191000}, {"artist-credit", json::array({{{"name", artist}, {"joinphrase", ""}}})},
            {"releases", json::array({{{"id", release}, {"title", album}, {"status", "Official"}, {"date", "2020-01-01"}, {"release-group", {{"id", group}, {"title", album}, {"primary-type", "Album"}}}}})}};
    }
    const std::string recording = "11111111-1111-4111-8111-111111111111", release = "22222222-2222-4222-8222-222222222222", group = "33333333-3333-4333-8333-333333333333";

    struct bench
    {
        fixture_web net;
        profile_store* store = nullptr;
        std::string print = R"({"duration":191,"fingerprint":"AQAA"})";
        int prints = 0, published = 0;
        lookup_result run(lookup_job job)
        {
            static recognition::title_list titles("");
            live_web web(net.send());
            live_web::options quick;
            quick.pauses = false;
            web.begin(store, quick, [] { return false; });
            media_lookup lookup(web, titles, store, [this](const std::string&) { ++prints; return print; });
            lookup_result last;
            published = 0;
            lookup.run(job, [&](const lookup_result& r) { ++published; last = r; });
            return last;
        }
        json search(const std::string& provider, const std::string& query, int id = 0, lookup_job job = {})
        {
            static recognition::title_list titles("");
            live_web web(net.send());
            live_web::options quick;
            quick.pauses = false;
            web.begin(store, quick, [] { return false; });
            return media_lookup(web, titles, store).search(job, provider, query, id);
        }
    };
    lookup_job video(const fs::path& path, double seconds = 1440)
    {
        lookup_job job;
        job.path = path.generic_string();
        job.name = path.filename().string();
        job.title = job.name;
        job.video = true;
        job.seconds = seconds;
        job.last_try = true;
        return job;
    }
    lookup_job track(const std::string& title, const std::string& artist, const std::string& album)
    {
        auto job = video(DRIVE "/songs/" + title + ".flac", 191);
        job.video = false;
        job.track_title = title;
        job.artist = artist;
        job.album = album;
        return job;
    }
    void write(const fs::path& path, const std::string& text) { fs::create_directories(path.parent_path()); std::ofstream(path, std::ios::binary) << text; }
}

static void sidecars(const fs::path& dir)
{
    const auto film = dir / "films/Blurry Name.mkv";
    write(film, "");
    write(dir / "films/Blurry Name.nfo", "<?xml version=\"1.0\"?><movie><title>Real &amp; Film</title><year>1999</year><uniqueid type=\"tmdb\">42</uniqueid></movie>");
    const auto found = find_sidecars(film);
    CHECK(found.tmdb == 42 && found.title == "Real & Film" && found.year == 1999 && found.kind == "movie");
    CHECK(!found.origin.empty());
    for (const auto* bad : {"<movie><title>x", "<!DOCTYPE a [<!ENTITY b \"c\">]><movie><title>&b;</title></movie>", "", "<<<>>>", "<movie>\xff\xfe</movie>"})
    {
        bool episode = false;
        const auto read = read_nfo(bad, &episode);
        CHECK(!read.tmdb);
    }

    bench b;
    b.net.movies = json::array({{{"id", 42}, {"name", "Real & Film"}, {"year", "1999"}, {"genre", "Drama"}, {"imdb", "tt0123456"}, {"poster_path", "/poster.jpg"}}});
    auto job = video(film, 6000);
    job.options = {{"sidecar_metadata", true}};
    auto r = b.run(job);
    CHECK(r.hit.value("id", 0) == 42 && r.hit.value("imdb", "") == "tt0123456" && r.hit.value("cover", "") == "https://image.tmdb.org/t/p/w500/poster.jpg");
    CHECK(!r.origin.empty());
    job.options["sidecar_metadata"] = false;
    CHECK(b.run(job).origin.empty());
    CHECK(tmdb_image("//evil.test/a.jpg", "w500").empty() && tmdb_image("/../a.jpg", "w500").empty());
}

// Whatever a file is called, the lookup finishes with something or nothing.
static void broken_names()
{
    bench b;
    b.net.anime = json::array({entry(1, "Fixture Show")});
    for (const auto& name : {std::string("\xff\xfe\x80 - 03.mkv"), std::string("Fixture Show\xe3\x81 - 03.mkv"), std::string("\xed\xa0\x80.mkv"), std::string(), std::string(".mkv"),
        std::string("[][](((.mkv"), std::string(20000, 'a') + ".mkv", std::string("S99E99999999999999999999.mkv"), std::string("%s%n - 05.mkv")})
    {
        auto job = video(DRIVE "/x/clip.mkv");
        job.name = job.title = name;
        job.path = DRIVE "/x/" + name;
        const auto start = std::chrono::steady_clock::now();
        try { b.run(job); }
        catch (const std::exception& e) { ++failed; std::cerr << "a broken name threw: " << e.what() << "\n"; }
        CHECK(std::chrono::steady_clock::now() - start < std::chrono::seconds(5));
    }
}

static void by_hand()
{
    bench b;
    b.net.anime = json::array({entry(1, "Fixture Show")});
    b.net.hidden_anime = json::array({entry(2, "Something Else", 24), entry(3, "A Film", 1, "MOVIE", 100)});
    auto job = video(DRIVE "/x/[Group] Fixture Show - 03 [1080p].mkv");
    auto r = b.run(job);
    CHECK(r.anime && r.anime->id == 1 && r.episode == "3" && r.progress == 3 && r.watch && r.entry_episode == 3 && r.group == "Group" && r.review.empty());
    CHECK(!r.candidates.empty() && r.candidates[0].value("id", 0) == 1 && r.candidates[0].value("rating", 0) == 80);
    // An extra that has no entry of its own never counts as an episode of the series.
    for (const auto* extra : {"Fixture Show - 03 (Recap).mkv", "Fixture Show Recap - 01.mkv", "Fixture Show - Special 2.mkv", "Fixture_Show_OVA_01.mkv"})
    {
        r = b.run(video(std::string(DRIVE "/x/[Group] ") + extra));
        CHECK(!r.watch && (!r.anime || r.anime->format != "TV" || !r.review.empty()));
    }
    // The entry named after the extras is meant when a file has no subtitle.
    b.net.anime = json::array({entry(1, "Fixture Show"), entry(5, "Fixture Show: Lost Days", 2, "OVA", 24), entry(6, "Fixture Show OVA", 3, "OVA", 25)});
    r = b.run(video(DRIVE "/x/[Group] Fixture Show OVA - 01.mkv"));
    CHECK(r.anime && r.anime->id == 6 && r.episode == "1" && r.watch);
    r = b.run(video(DRIVE "/x/[Group] Fixture Show OVA - 01 - Lost Days.mkv"));
    CHECK(r.anime && r.anime->id == 5);
    b.net.anime = json::array({entry(4, "Special Agent")});
    CHECK(b.run(video(DRIVE "/x/[Group] Special Agent - 03.mkv")).watch);
    b.net.anime = json::array({entry(1, "Fixture Show")});

    job.correction = {{"id", 2}};
    r = b.run(job);
    CHECK(r.anime && r.anime->id == 2 && r.episode == "3" && r.watch && r.chosen_by == "match");
    job.correction = {{"id", 2}, {"offset", 10}};
    CHECK(b.run(job).progress == 13);
    job.correction = {{"id", 2}, {"episode", 7}};
    CHECK(b.run(job).progress == 7);
    job.correction = {{"id", 2}, {"episode", 99}};
    r = b.run(job);
    CHECK(!r.watch && r.review == "Corrected episode is outside the trackable range");
    job.correction = {{"id", 3}};
    r = b.run(job);
    CHECK(r.film && r.watch && r.progress == 1 && r.episode.empty());

    // "Not an anime" and a chosen kind leave AniList alone.
    b.net.shows = json::array({{{"id", 9}, {"name", "Fixture Show"}, {"year", "2020"}, {"numbering", "S01E03"}, {"episode_title", "Third"}, {"still_path", "/s.jpg"}, {"runtime", 24}}});
    job = video(DRIVE "/x/Fixture Show S01E03.mkv");
    job.correction = {{"not_anime", true}};
    b.net.asked.clear();
    r = b.run(job);
    CHECK(!r.anime && r.hit.value("provider", "") == "tmdb-tv" && r.hit.value("numbering", "") == "S01E03" && r.hit.value("episode_title", "") == "Third" && r.hit.value("still", "") == "https://image.tmdb.org/t/p/w780/s.jpg");
    CHECK(b.net.count("graphql.anilist.co") == 0);
    job.correction = json::object();
    job.source = "tv";
    CHECK(b.run(job).hit.value("id", 0) == 9);
    job.source = "movie";
    CHECK(b.run(job).hit.empty());
    job.source = "anime";
    b.net.asked.clear();
    CHECK(b.run(job).anime && b.net.count("/metadata/") == 0);
    job.source = "local";
    b.net.asked.clear();
    r = b.run(job);
    CHECK(!r.anime && r.hit.empty() && b.net.asked.empty());

    // Letters beyond the common ones, and a name that is not valid text, reach the search or do no harm.
    {
        bench odd;
        lookup_job tent;
        tent.video = true;
        tent.seconds = 1440;
        tent.name = "[Group] Camp \xF0\x9F\x8F\x95 \xF0\xA0\x80\x8B - 03 [1080p].mkv";
        odd.run(tent);
        CHECK(odd.net.count("graphql.anilist.co") > 0);
        tent.name = "[Group] Broken \xFF\xC3 Name - 03.mkv";
        odd.run(tent);
        tent.name = std::string(5000, '[') + " - 03.mkv";
        odd.run(tent);
    }

    // Nothing answers.
    b.net.down = {"anilist", "metadata", "tvmaze", "wikidata"};
    job.source = "auto";
    r = b.run(job);
    CHECK(r.unavailable && !r.anime && r.hit.empty());
}

static void shows()
{
    bench b;
    b.net.tvmaze = json::array({{{"id", 5}, {"name", "Nightly Talk"}, {"year", "2015"}, {"numbering", "2026-05-14"}, {"episode_title", "A Guest"}}});
    auto r = b.run(video(DRIVE "/x/Nightly.Talk.2026.05.14.1080p.mkv", 2400));
    CHECK(r.hit.value("provider", "") == "tvmaze" && r.hit.value("numbering", "") == "2026-05-14" && r.hit.value("episode_title", "") == "A Guest");
    CHECK(b.run(video(DRIVE "/x/2026-05-14.mkv", 2400)).hit.empty());

    // The film service is down, or does not know the show: TVmaze is asked.
    b.net.tvmaze = json::array({{{"id", 6}, {"name", "Quiet Harbour"}, {"year", "2021"}, {"numbering", "S01E02"}, {"episode_title", "Tides"}, {"runtime", 45}}});
    r = b.run(video(DRIVE "/x/Quiet.Harbour.S01E02.1080p.WEB.mkv", 2700));
    CHECK(r.hit.value("provider", "") == "tvmaze" && r.hit.value("episode_title", "") == "Tides");
    b.net.down = {"/metadata/"};
    CHECK(b.run(video(DRIVE "/x/Quiet.Harbour.S01E02.1080p.WEB.mkv", 2700)).hit.value("provider", "") == "tvmaze");
}

static void folder_rules(profile_store& store)
{
    bench b;
    b.store = &store;
    b.net.shows = json::array({{{"id", 77}, {"name", "Marked Show"}, {"year", "2018"}, {"numbering", "S01E04"}, {"episode_title", "Four"}}});
    store.put("tv-rule", "folder:" DRIVE "/shows/odd", {{"tmdb-tv:77", {{"provider", "tmdb-tv"}, {"year", "2018"}, {"dedicated", false}, {"titles", {"mshow"}}, {"hit", {{"id", 77}, {"kind", "tv"}, {"name", "Marked Show"}}}}}});
    auto job = video(DRIVE "/shows/odd/mshow S01E04.mkv", 2700);
    job.options = {{"tv_rules", true}};
    auto r = b.run(job);
    CHECK(r.hit.value("id", 0) == 77 && r.hit.value("episode_title", "") == "Four" && r.chosen_by == "tv-rule");
    CHECK(b.net.count("/search/") == 0);
    job.options = json::object();
    CHECK(b.run(job).chosen_by.empty());
    job = video(DRIVE "/shows/odd/another name S01E04.mkv", 2700);
    job.options = {{"tv_rules", true}};
    CHECK(b.run(job).chosen_by.empty());
    job = video(DRIVE "/shows/odd/mshow (1990) S01E04.mkv", 2700);
    job.options = {{"tv_rules", true}};
    CHECK(b.run(job).chosen_by.empty());
}

static void choices(profile_store& store)
{
    bench b;
    b.store = &store;
    b.net.anime = json::array({entry(1, "Fixture Show")});
    b.net.hidden_anime = json::array({entry(2, "Other Show", 24)});
    b.net.movies = json::array({{{"id", 8}, {"name", "Picked Film"}, {"year", "2001"}}});
    const auto first = video(DRIVE "/lib/Fixture Show/Season 2/Fixture Show S02E03.mkv"), next = video(DRIVE "/lib/Fixture Show/Season 2/Fixture Show S02E04.mkv");
    const auto scopes = scopes_of(first);
    CHECK(scopes.episodes && scopes.season == scopes.series + "|2" && scopes.series == scopes_of(next).series);
    CHECK(scopes.series == scopes_of(video(DRIVE "/lib/Fixture Show/Season 1/Fixture Show S01E01.mkv")).series);

    // One season of an anime: the next episode follows, another season and other files do not.
    save_choice(store, first, {{"provider", "anilist"}, {"id", 2}, {"title", "Other Show"}}, "series");
    auto r = b.run(next);
    CHECK(r.anime && r.anime->id == 2 && r.episode == "4" && r.watch && r.chosen_by == scopes.season);
    CHECK(b.run(video(DRIVE "/lib/Fixture Show/Season 1/Fixture Show S01E01.mkv")).chosen_by.empty());
    CHECK(b.run(video(DRIVE "/lib/Fixture Show/Season 2/Unrelated Thing S02E04.mkv")).chosen_by.empty());
    CHECK(b.run(video(DRIVE "/elsewhere/Fixture Show S02E04.mkv")).chosen_by.empty());

    // Never recognize this series, whatever the season. One file can still be given its own choice.
    save_choice(store, first, {{"provider", "none"}}, "series");
    for (const auto* path : {DRIVE "/lib/Fixture Show/Season 2/Fixture Show S02E09.mkv", DRIVE "/lib/Fixture Show/Season 1/Fixture Show S01E01.mkv"})
    {
        b.net.asked.clear();
        r = b.run(video(path));
        CHECK(r.skipped && !r.anime && r.hit.empty() && b.net.asked.empty());
    }
    save_choice(store, next, {{"provider", "tmdb-movie"}, {"id", 8}, {"title", "Picked Film"}}, "file");
    CHECK(b.run(next).hit.value("name", "") == "Picked Film");
    CHECK(b.run(first).skipped);
    store.clear("choice", scopes.series);
    CHECK(!b.run(first).skipped);

    // A film is known by its name and year, in any folder.
    const auto film = video(DRIVE "/a/Some Film (2001) 1080p.mkv", 6000);
    save_choice(store, film, {{"provider", "tmdb-movie"}, {"id", 8}, {"title", "Picked Film"}}, "series");
    CHECK(b.run(video(DRIVE "/b/Some.Film.2001.720p.mkv", 6000)).hit.value("id", 0) == 8);
    CHECK(b.run(video(DRIVE "/b/Some.Film.1950.720p.mkv", 6000)).chosen_by.empty());

    // A song by its title and artist.
    auto tune = track("A Song", "Someone", "Record");
    save_choice(store, tune, {{"provider", "none"}}, "series");
    CHECK(b.run(tune).skipped);
    tune.artist = "Someone Else";
    CHECK(!b.run(tune).skipped);

    // A file whose name says nothing keeps its choice to itself.
    const auto nameless = video(DRIVE "/Downloads/video.mp4");
    save_choice(store, nameless, {{"provider", "none"}}, "series");
    CHECK(b.run(nameless).skipped);
    CHECK(!b.run(video(DRIVE "/Downloads/movie.mp4")).skipped);
    // The name of the user's home folder is no title either.
    const char* home = std::getenv("USERPROFILE");
    if (!home) home = std::getenv("HOME");
    CHECK(home && scopes_of(video(std::string(home) + "/Downloads/video.mp4")).series == scopes_of(nameless).series);
}

static void music()
{
    bench b;
    b.net.recordings = json::array({song(recording, "Song", "Artist", "Record", release, group)});
    b.net.covers = {group};
    auto r = b.run(track("Song", "Artist", "Record"));
    CHECK(r.hit.value("kind", "") == "recording" && r.hit.value("id", "") == recording && r.hit.value("release", "") == release && r.hit.value("album", "") == "Record");
    CHECK(r.hit.value("cover", "").find("release-group/" + group) != std::string::npos);
    CHECK(b.published == 2 && b.prints == 0);      // the song first, its cover when it is found

    // An id in the tags needs no search.
    b.net.asked.clear();
    auto job = track("Song", "Artist", "Record");
    job.recording = recording;
    job.release = release;
    CHECK(b.run(job).hit.value("id", "") == recording);
    CHECK(b.net.count("musicbrainz.org/ws/2/recording") == 0);

    // Nothing fits: the sound itself decides, only when allowed.
    b.net.recordings = json::array();
    b.net.acoustid = json::array({{{"score", .98}, {"recordings", json::array({{{"id", recording}, {"title", "Heard"}, {"artists", json::array({{{"name", "Artist"}}})}}})}}});
    job = track("", "", "");
    job.path = DRIVE "/songs/x.flac";
    job.name = "x.flac";
    CHECK(b.run(job).hit.value("provider", "") == "acoustid" && b.prints == 1);
    job.options = {{"fingerprint", "ask"}};
    r = b.run(job);
    CHECK(r.hit.empty() && r.fingerprint_available && b.prints == 1);
    job.options = {{"fingerprint", "off"}};
    r = b.run(job);
    CHECK(r.hit.empty() && !r.fingerprint_available && b.prints == 1);
    job.options = json::object();
    b.net.acoustid[0]["score"] = .5;
    CHECK(b.run(job).hit.empty());
    b.net.acoustid[0]["score"] = .98;
    b.net.acoustid[0]["recordings"].push_back({{"id", group}, {"title", "Heard Again"}, {"artists", json::array({{{"name", "Artist"}}})}});
    CHECK(b.run(job).hit.empty());      // two recordings, and no tag to tell them apart
    b.print = "";
    r = b.run(job);
    CHECK(r.hit.empty() && r.unavailable);
}

static void streams()
{
    bench b;
    b.net.anime = json::array({entry(1, "Fixture Show")});
    lookup_job job;
    job.remote = job.video = job.last_try = true;
    job.title = "Live now";
    job.channel = "Somebody";
    job.page = "https://example.test/watch";
    job.live = true;
    auto r = b.run(job);
    CHECK(r.hit.value("provider", "") == "stream" && r.hit.value("name", "") == "Somebody" && r.hit.value("live", false) && b.net.asked.empty());
    job.page = job.channel = "";
    CHECK(b.run(job).hit.empty() && b.net.asked.empty());
    // A file served from this computer is read by its name. The same name from elsewhere is not.
    job.title = "[Group] Fixture Show - 03 [1080p].mkv";
    job.seconds = 1440;
    CHECK(!b.run(job).anime);
    job.local_stream = true;
    r = b.run(job);
    CHECK(r.anime && r.anime->id == 1 && r.episode == "3");
}

static void personal()
{
    bench b;
    b.net.movies = json::array({{{"id", 4}, {"name", "Holiday"}, {"year", "2006"}, {"runtime", 100}}});
    auto job = video(DRIVE "/family/Holiday 2006.mp4", 6000);
    CHECK(b.run(job).hit.value("id", 0) == 4);
    job.options = {{"personal_folders", {DRIVE "/family"}}};
    b.net.asked.clear();
    auto r = b.run(job);
    CHECK(r.personal && r.hit.empty() && b.net.asked.empty());
    job.options["personal"] = "ask";
    r = b.run(job);
    CHECK(r.personal && r.hit.empty() && r.doubt == 1 && !r.candidates.empty());
    // A camera folder makes it personal, unless every video should be treated the same.
    auto camera = video(DRIVE "/DCIM/Holiday 2006.mp4", 6000);
    CHECK(b.run(camera).personal);
    camera.options["personal"] = "media";
    CHECK(b.run(camera).hit.value("id", 0) == 4);
    // The picker can list titles for it either way.
    camera.options["personal"] = "ignore";
    const auto rows = b.search("file", "", 0, camera);
    CHECK(rows.size() == 1 && rows[0].value("id", 0) == 4 && rows[0].contains("behind"));
}

static void searches()
{
    bench b;
    b.net.anime = json::array({entry(1, "Fixture Show")});
    b.net.movies = json::array({{{"id", 4}, {"name", "Holiday"}, {"year", "2006"}}});
    b.net.tvmaze = json::array({{{"id", 5}, {"name", "Nightly Talk"}, {"year", "2015"}}});
    b.net.recordings = json::array({song(recording, "Song", "Artist", "Record", release, group)});
    auto rows = b.search("anilist", "fixture");
    CHECK(rows.size() == 1 && rows[0].value("provider", "") == "anilist" && rows[0].value("id", 0) == 1 && rows[0].value("year", "") == "2020");
    CHECK(b.search("myanimelist", "", 1001).size() == 1);
    CHECK(b.search("anilist", "", 999).empty());
    rows = b.search("tmdb-movie", "Holiday (2006)");
    CHECK(rows.size() == 1 && rows[0].value("title", "") == "Holiday (2006)" && b.net.count("query=Holiday&year=2006") == 1);
    CHECK(b.search("tmdb-movie", "", 4).size() == 1);
    CHECK(b.search("tvmaze", "nightly")[0].value("provider", "") == "tvmaze");
    CHECK(b.search("musicbrainz", "song artist")[0].value("id", "") == recording);
}

// What another script in the player is told.
static void linked()
{
    link_state now;
    CHECK(playing_info(now) == json::object() && playing_cover(now).empty());
    now.path = "C:/Anime/Show - 03.mkv";
    now.allowed = now.looking = true;
    CHECK(playing_info(now) == json({{"path", now.path}, {"allowed", true}, {"private", false}, {"state", "looking"}}));

    lookup_result found;
    auto anime = std::make_shared<recognition::anime>();
    anime->id = 7; anime->mal = 8; anime->romaji = "Show"; anime->season_year = 2020; anime->cover = "https://s4.anilist.co/a/b.PNG";
    found.anime = anime;
    found.raw_episode = "15"; found.entry_episode = 3; found.numbered = true;
    now.looking = false; now.found = &found;
    auto out = playing_info(now);
    CHECK(out["state"] == "matched" && out["kind"] == "anime" && out["title"] == "Show" && out["year"] == 2020 && out["episode"] == 3);
    CHECK(out["ids"] == json({{"anilist", 7}, {"mal", 8}}) && !out.contains("absolute") && !out.contains("doubt") && !out.contains("season"));
    CHECK(playing_cover(now) == anime->cover && cover_name(anime->cover).ends_with(".png") && cover_name(anime->cover).size() == 20);
    found.entry_episode = 0; found.doubt = 2;
    out = playing_info(now);
    CHECK(!out.contains("episode") && out["absolute"] == 15 && out["doubt"] == true);
    found.chosen_by = "file";
    CHECK(!playing_info(now).contains("doubt"));
    found.numbered = false;
    CHECK(!playing_info(now).contains("absolute"));

    // Nothing about a private file leaves, whatever is known about it.
    now.hidden = true;
    CHECK(playing_info(now) == json({{"path", now.path}, {"allowed", false}, {"private", true}, {"state", "none"}}) && playing_cover(now).empty());
    now.hidden = false; now.allowed = false;
    CHECK(playing_info(now).size() == 4 && playing_cover(now).empty());
    now.allowed = true;

    found = {};
    CHECK(playing_info(now)["state"] == "none");
    found.hit = {{"provider", "tmdb-tv"}, {"kind", "tv"}, {"id", 5}, {"name", "Series"}, {"year", "2011"}, {"imdb", "tt0944947"}, {"numbering", "S00E02-E03"}, {"episode_title", "Two"}, {"cover", "https://image.tmdb.org/x.jpg"}};
    out = playing_info(now);
    CHECK(out["kind"] == "series" && out["season"] == 0 && out["episode"] == 2 && out["episode_title"] == "Two" && out["year"] == 2011);
    CHECK(out["ids"] == json({{"tmdb", 5}, {"imdb", "tt0944947"}}));
    found.hit = {{"provider", "tvmaze"}, {"kind", "tv"}, {"id", 6}, {"name", "Daily"}, {"year", ""}, {"numbering", "2020-01-02"}};
    out = playing_info(now);
    CHECK(out["ids"] == json({{"tvmaze", 6}}) && !out.contains("year") && !out.contains("season"));
    found.hit = {{"provider", "wikidata"}, {"kind", "movie"}, {"id", "Q9"}, {"name", "Film"}};
    out = playing_info(now);
    CHECK(out["kind"] == "movie" && !out.contains("ids"));
    found.hit = {{"provider", "acoustid"}, {"kind", "recording"}, {"id", "x"}, {"name", "Song"}, {"artist", "Artist"}, {"album", "Record"}, {"link", "https://musicbrainz.org/recording/" + std::string(recording)}};
    out = playing_info(now);
    CHECK(out["kind"] == "song" && out["track"] == "Song" && out["artist"] == "Artist" && out["album"] == "Record" && out["ids"]["musicbrainz"] == recording);
    found.hit = {{"provider", "stream"}, {"kind", "stream"}, {"name", "Channel"}};
    CHECK(playing_info(now)["state"] == "none");
    now.saved = {{"provider", "tmdb-movie"}, {"id", 9}, {"name", "Chosen"}};
    CHECK(playing_info(now)["title"] == "Chosen" && playing_info(now)["ids"]["tmdb"] == 9);
}

int main()
{
    const auto dir = fs::temp_directory_path() / ("mpvrp-media-" + std::to_string(std::chrono::steady_clock::now().time_since_epoch().count()));
    fs::create_directories(dir);
    try
    {
        profile_store store(dir / "a.sqlite3");
        sidecars(dir);
        broken_names();
        by_hand();
        shows();
        folder_rules(store);
        choices(store);
        music();
        streams();
        personal();
        searches();
        linked();
    }
    catch (const std::exception& error) { ++failed; std::cerr << "stopped: " << error.what() << '\n'; }
    std::error_code ignored;
    fs::remove_all(dir, ignored);
    if (!failed) std::cout << "media lookup tests passed\n";
    return failed ? 1 : 0;
}
