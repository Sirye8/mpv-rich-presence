// SPDX-License-Identifier: AGPL-3.0-or-later
#include "mpv_rich_presence/activity.hpp"
#include "mpv_rich_presence/publish_activity.hpp"
#include <fstream>
#include <iostream>
#include "mpv_rich_presence/string_utils.hpp"
#include "mpv_rich_presence/profiles.hpp"
#include "mpv_rich_presence/settings_rules.hpp"
#include <sqlite3.h>

using namespace mpvrp;
using nlohmann::json;

static const discord_api_importer* mpvrp_test_api = nullptr;

// A read that fails partway must not share with stale rules, and must not hide what changed from the next read.
static bool failed_profile_reads_block_sharing()
{
    const auto fail = [](const char* why) { std::cerr << "profiles: " << why << "\n"; return false; };
    const auto directory = std::filesystem::temp_directory_path() /
        ("mpvrp-profiles-"+std::to_string(std::chrono::steady_clock::now().time_since_epoch().count()));
    std::filesystem::create_directories(directory);
    const auto database = directory / "profiles.sqlite3";
    bool passed = false;
    {
        rich_presence_state state;
        state.store = std::make_unique<profile_store>(database);
        state.config_received = true;
        state.media_has_video = true;
        state.store->put("folder-filter","global",{{"mode","disabled"}});
        state.store->put("exclude","file:/media/private.mkv",{{"blocked",true}});
        state.current_file_path = state.scope_path = "/media/shared.mkv";
        read_profiles(state);
        if (!local_permission(state)) return fail("an allowed file was blocked");

        // The next file is excluded, and the user also pins a new match. The database fails partway through.
        state.store->put("match","global",{{"anilist",5}});
        sqlite3* raw = nullptr;
        sqlite3_open(path_utf8(database).c_str(), &raw);
        sqlite3_exec(raw, "UPDATE records SET value='{' WHERE category='folder-filter'", nullptr, nullptr, nullptr);
        state.current_file_path = state.scope_path = "/media/private.mkv";
        state.force_update = false;
        bool threw = false;
        try { read_profiles(state); } catch (const std::exception&) { threw = true; }
        if (!threw) return fail("the broken row did not fail the read");
        if (local_permission(state)) return fail("an unread exclusion still allowed sharing");
        if (state.correction.contains("anilist")) return fail("a failed read changed some rules");

        sqlite3_exec(raw, "UPDATE records SET value='{\"mode\":\"disabled\"}' WHERE category='folder-filter'",
            nullptr, nullptr, nullptr);
        sqlite3_close(raw);
        const auto before = state.correction;
        read_profiles(state);
        if (before == state.correction) return fail("the retry could not see the new match");
        if (state.profiles_unread || !state.hard_block || local_permission(state)) return fail("the retry did not apply the exclusion");
        if (!state.force_update) return fail("the retry did not ask to publish again");
        passed = true;
    }
    std::filesystem::remove_all(directory);
    return passed;
}

// Linux file names need not be UTF-8. Saving one must not stop the plugin.
static bool store_saves_names_that_are_not_utf8()
{
    const auto directory = std::filesystem::temp_directory_path() /
        ("mpvrp-utf8-"+std::to_string(std::chrono::steady_clock::now().time_since_epoch().count()));
    std::filesystem::create_directories(directory);
    bool passed = false;
    {
        profile_store store(directory / "names.sqlite3");
        const std::string name = "/media/caf\xe9.mkv";
        try
        {
            store.put("exclude","file:"+name,{{"blocked",true},{"title",name}});
            store.save("privacy","file:"+name,{{"note",name}});
            store.put_catalog("anilist-id/1",{{"title",name}},1,json::object());
            passed = store.blocked(name) && !store.get("privacy","file:"+name).empty();
        }
        catch (const std::exception& e) { std::cerr << "utf8: " << e.what() << "\n"; }
    }
    std::filesystem::remove_all(directory);
    return passed;
}

// A database from an older version switches to WAL on open and keeps its rows, while a connection
// like an older window's stays open and can still read and write.
static bool older_databases_switch_to_wal()
{
    const auto directory = std::filesystem::temp_directory_path() /
        ("mpvrp-wal-"+std::to_string(std::chrono::steady_clock::now().time_since_epoch().count()));
    std::filesystem::create_directories(directory);
    const auto path = directory / "data.sqlite3";
    const auto utf8 = path.u8string();
    sqlite3* old = nullptr;
    bool passed = sqlite3_open(reinterpret_cast<const char*>(utf8.c_str()), &old) == SQLITE_OK
        && sqlite3_exec(old, "CREATE TABLE records(category TEXT, scope TEXT, value TEXT NOT NULL, PRIMARY KEY(category,scope));"
            "INSERT INTO records VALUES('watch','1/2','{\"seconds\":5}'); PRAGMA user_version=1;", nullptr, nullptr, nullptr) == SQLITE_OK;
    const auto mode = [](sqlite3* db) {
        sqlite3_stmt* stmt = nullptr;
        std::string value;
        if (sqlite3_prepare_v2(db, "PRAGMA journal_mode", -1, &stmt, nullptr) == SQLITE_OK && sqlite3_step(stmt) == SQLITE_ROW)
            value = reinterpret_cast<const char*>(sqlite3_column_text(stmt, 0));
        sqlite3_finalize(stmt);
        return value;
    };
    try
    {
        profile_store store(path);
        sqlite3* fresh = nullptr;
        sqlite3_open(reinterpret_cast<const char*>(utf8.c_str()), &fresh);
        const auto saved = mode(fresh);
        sqlite3_close(fresh);
        if (saved != "wal") { std::cerr << "the store stayed in journal mode " << saved << std::endl; passed = false; }
        if (store.get("watch","1/2").value("seconds",0) != 5) { std::cerr << "a row was lost switching to WAL" << std::endl; passed = false; }
        if (sqlite3_exec(old, "INSERT INTO records VALUES('watch','3/4','{\"seconds\":7}')", nullptr, nullptr, nullptr) != SQLITE_OK
            || store.get("watch","3/4").value("seconds",0) != 7)
        { std::cerr << "the older connection could not write in WAL mode" << std::endl; passed = false; }
        store.put("watch","5/6",{{"seconds",9}});
        sqlite3_stmt* stmt = nullptr;
        if (sqlite3_prepare_v2(old, "SELECT count(*) FROM records WHERE category='watch'", -1, &stmt, nullptr) != SQLITE_OK
            || sqlite3_step(stmt) != SQLITE_ROW || sqlite3_column_int(stmt, 0) != 3)
        { std::cerr << "the older connection did not see the new write" << std::endl; passed = false; }
        sqlite3_finalize(stmt);
    }
    catch (const std::exception& e) { std::cerr << "wal: " << e.what() << std::endl; passed = false; }
    sqlite3_close(old);
    std::filesystem::remove_all(directory);
    return passed;
}

// After a 429 in one window, every window waits, and a shorter wait never cuts a longer one.
static bool anilist_waits_are_shared()
{
    const auto directory = std::filesystem::temp_directory_path() /
        ("mpvrp-limit-"+std::to_string(std::chrono::steady_clock::now().time_since_epoch().count()));
    std::filesystem::create_directories(directory);
    bool passed = true;
    try
    {
        profile_store first(directory / "data.sqlite3"), second(directory / "data.sqlite3");
        if (second.anilist_held()) { std::cerr << "a new store started held" << std::endl; passed = false; }
        first.hold_anilist(120);
        second.hold_anilist(2);
        if (!second.anilist_held()) { std::cerr << "another window's wait was not shared" << std::endl; passed = false; }
        if (second.get("rate-limit","anilist").value("until",0.0) < static_cast<double>(std::time(nullptr)) + 100)
        { std::cerr << "a shorter wait replaced a longer one" << std::endl; passed = false; }
        second.put("rate-limit","anilist",{{"until",static_cast<double>(std::time(nullptr)) + 86400}});
        if (first.anilist_held()) { std::cerr << "a wait a day away held requests" << std::endl; passed = false; }
    }
    catch (const std::exception& e) { std::cerr << "limit: " << e.what() << std::endl; passed = false; }
    std::filesystem::remove_all(directory);
    return passed;
}

// Closing a window removes every row kept only for that window, and nothing of the other windows.
static bool closing_a_window_leaves_no_rows()
{
    const auto directory = std::filesystem::temp_directory_path() /
        ("mpvrp-close-"+std::to_string(std::chrono::steady_clock::now().time_since_epoch().count()));
    std::filesystem::create_directories(directory);
    bool passed = true;
    {
        profile_store store(directory / "close.sqlite3");
        const char* categories[] = {"player","listen","lastfm-track","lastfm-cancel","step-cancel","step-progress"};
        for (const auto* category : categories)
        {
            store.put(category,"closing",{{"x",1}});
            store.put(category,"open",{{"x",1}});
        }
        store.close_window("closing");
        for (const auto* category : categories)
        {
            if (!store.get(category,"closing").empty()) { std::cerr << "left behind: " << category << "\n"; passed = false; }
            if (store.get(category,"open").empty()) { std::cerr << "removed another window's " << category << "\n"; passed = false; }
        }
    }
    std::filesystem::remove_all(directory);
    return passed;
}

// Each condition of the real privacy gate blocks sharing on its own, so removing one fails here.
static bool every_privacy_check_blocks_sharing()
{
    auto allow = [](rich_presence_state& state) {
        state.config_received = true;
        state.media_has_video = true;
        state.folder_filter_mode = "blacklist";
        state.folder_list = {normalize_path("/private")};
        state.current_file_path = state.scope_path = "/media/a.mkv";
        state.resolved_file_path = normalize_path("/media/a.mkv");
    };
    {
        rich_presence_state state;
        allow(state);
        if (!local_permission(state)) { std::cerr << "the allowed file was blocked" << std::endl; return false; }
    }
    const std::vector<std::pair<const char*, void(*)(rich_presence_state&)>> blocks = {
        {"settings not received", [](rich_presence_state& s) { s.config_received = false; }},
        {"saved data failed", [](rich_presence_state& s) { s.store_failed = true; }},
        {"private session", [](rich_presence_state& s) { s.private_session = true; }},
        {"private in mpv-aura-osd", [](rich_presence_state& s) { s.private_path = s.current_file_path; }},
        {"saved rules unread", [](rich_presence_state& s) { s.profiles_unread = true; }},
        {"excluded file", [](rich_presence_state& s) { s.hard_block = true; }},
        {"lookups blocked", [](rich_presence_state& s) { s.privacy["block_lookup"] = true; }},
        {"no audio or video", [](rich_presence_state& s) { s.media_has_video = false; }},
        {"blacklisted folder", [](rich_presence_state& s) { s.resolved_file_path = normalize_path("/private/a.mkv"); }},
        {"panel folder rule", [](rich_presence_state& s) {
            s.folder_filter = {{"mode","whitelist"},{"folders",nlohmann::json::array()}}; }},
    };
    for (const auto& [name, block] : blocks)
    {
        rich_presence_state state;
        allow(state);
        block(state);
        if (local_permission(state)) { std::cerr << "shared despite: " << name << std::endl; return false; }
    }
    // What was private in mpv-aura-osd is about one file, and a file hidden here stays hidden after it.
    rich_presence_state other;
    allow(other);
    other.private_path = "/media/b.mkv";
    other.hidden_file = true;
    if (!local_permission(other) || !other.hidden_file) { std::cerr << "another private file blocked this one" << std::endl; return false; }
    // Only a path that is on counts, and anything else in its place is ignored.
    char path_key[] = "path", on_key[] = "on", path[] = "/media/a.mkv";
    char* keys[] = {path_key, on_key};
    mpv_node values[2]{};
    values[0].format = MPV_FORMAT_STRING; values[0].u.string = path;
    values[1].format = MPV_FORMAT_FLAG; values[1].u.flag = 1;
    mpv_node_list list{2, values, keys};
    mpv_node node{};
    node.format = MPV_FORMAT_NODE_MAP; node.u.list = &list;
    if (private_path(node) != path) { std::cerr << "a private file of mpv-aura-osd was not seen" << std::endl; return false; }
    values[1].u.flag = 0;
    if (!private_path(node).empty()) { std::cerr << "a file stayed private after that was turned off" << std::endl; return false; }
    values[1].format = MPV_FORMAT_STRING; values[1].u.string = path;
    if (!private_path(node).empty() || !private_path({}).empty()) { std::cerr << "a strange value made a file private" << std::endl; return false; }
    // A folder exception lets a blacklisted file through, but never past the other checks.
    rich_presence_state excepted;
    allow(excepted);
    excepted.resolved_file_path = excepted.scope_path = normalize_path("/private/a.mkv");
    excepted.folder_exception = excepted.scope_path;
    if (!local_permission(excepted)) { std::cerr << "the folder exception did not apply" << std::endl; return false; }
    excepted.private_session = true;
    if (local_permission(excepted)) { std::cerr << "the folder exception skipped a private session" << std::endl; return false; }
    return true;
}

int main(int argc, char** argv)
{
    if (argc != 3) return 1;
    if (!older_databases_switch_to_wal()) return 1;
    if (!anilist_waits_are_shared()) return 1;
    if (!failed_profile_reads_block_sharing()) return 1;
    if (!store_saves_names_that_are_not_utf8()) return 1;
    if (!closing_a_window_leaves_no_rows()) return 1;
    if (!every_privacy_check_blocks_sharing()) return 1;
    {
        // The folder filter reads the path resolved when the file loaded, and never resolves it again.
        rich_presence_state filtered;
        filtered.folder_filter_mode = "whitelist";
        filtered.folder_list = {normalize_path("/anime")};
        filtered.current_file_path = "/movies/b.mkv";
        filtered.resolved_file_path = normalize_path("/anime/a.mkv");
        if (!passes_configured_folders(filtered)) { std::cerr << "folder filter resolved the path again" << std::endl; return 1; }
    }
    // Customizing High contrast saves the whole theme, contrast flag included.
    if (!valid_settings("panel-theme", {{"preset","custom"},{"background","000000"},{"accent","FF8800"},
        {"opacity",100},{"blur",false},{"strength",6},{"contrast",true}})) { std::cerr << "contrast theme refused\n"; return 1; }
    if (valid_settings("panel-theme", {{"contrast","yes"}})) return 1;
    if (!valid_settings("panel-theme", {{"preset","frosted"},{"method","frosted"}})) return 1;
    const json look{{"density","compact"},{"card_size","large"},{"light_video",true},{"motion","calm"},{"accent","custom"},{"accent_color","FF8800"},{"width",430},{"x",1000},
        {"home_order",{"Now playing","tiles"}},{"home_sizes",{{"tiles","small"}}},{"lock_size",true},{"lock_layout",true},{"lock_all",false},{"remember",false}};
    if (!valid_settings("recognition-prompt", json{{"enabled",true},{"level","often"},{"about","videos"},{"start","small"},{"view","grid"},{"titles",5},{"seconds",0},{"hold",false},{"position","bottom-right"}})
        || !valid_settings("personal-videos", json{{"mode","ask"},{"folders",{"D:/Camera"}}})
        || valid_settings("recognition-prompt", json{{"level","always"}}) || valid_settings("recognition-prompt", json{{"seconds",601}})
        || valid_settings("personal-videos", json{{"folders",{1}}}) || valid_settings("personal-videos", json{{"mode",true}}))
    { std::cerr << "wrong rules for the prompt settings\n"; return 1; }
    if (!valid_settings("panel-options", look)) { std::cerr << "panel options refused\n"; return 1; }
    for (const json& wrong : {json{{"density","tiny"}}, json{{"density",3}}, json{{"card_size","huge"}}, json{{"light_video",1}}, json{{"width",20}}, json{{"width","430"}}, json{{"x",1001}},
        json{{"accent_color","red"}}, json{{"home_order",{1,2}}}, json{{"home_sizes",{{"tiles","huge"}}}}, json{{"lock_size",1}}, json{{"other",true}}})
        if (valid_settings("panel-options", wrong)) { std::cerr << "accepted " << wrong << "\n"; return 1; }
    auto expected = json::parse(std::ifstream(argv[2]));
    boost::dll::shared_library sdk{std::string(argv[1])};
    auto& take_calls = sdk.get<const char*()>("take_calls");
    rich_presence_state state;
    state.discord_api = std::make_shared<discord_api_importer>(sdk);
    state.discord = std::make_unique<discord_client>(state.discord_api);
    for (int kind = 0; kind < 8; ++kind)
    {
        for (int mode = 0; mode < 4; ++mode)
        {
            playback m;
            m.anime = kind < 4;
            m.video = kind < 6;
            m.anime_title = "Series";
            m.episode = kind < 2 ? "8" : "";
            m.total = kind == 0 ? 12 : 0;
            m.group = kind % 2 == 0 ? "Group" : "";
            m.cover = kind == 0 ? "https://example.org/cover.jpg" : "";
            m.anilist_id = kind == 0 ? 123 : 0;
            m.artist = kind == 5 || kind == 7 ? "Artist" : "";
            m.title = kind == 5 ? "Artist - Track" : kind == 7 ? "Track" : kind == 6 ? "" : "Film";
            m.buffering = mode == 3;
            m.paused = mode >= 2;
            m.position = 10;
            m.remaining = mode == 1 ? -1 : 50;
            m.speed = mode == 1 ? 1.5 : 1;
            m.playtime_left = m.remaining / m.speed;
            m.now = 1000000;
            m.pause_start = 812345;
            auto card = format_activity(m, json::object());
            publish_activity(state, card, nullptr);
            if (json::parse(take_calls()) != expected.at(kind * 4 + mode))
            {
                std::cerr << "SDK call mismatch in fixture " << kind << "/" << mode << '\n';
                return 1;
            }
            if (m.anime && !m.group.empty() && !m.episode.empty())
            {
                auto draft = format_activity(m, {{"group", false}});
                if (draft.at("state").get<std::string>().find("Group") != std::string::npos) return 1;
                draft["state"] = card["state"];
                if (draft != card) return 1;
            }
        }
    }
    {
        // Publish results come later from RunCallbacks, in order, and free their data once.
        auto& set_next_result = sdk.get<void(bool,int32_t)>("set_next_result");
        auto& pending_callbacks = sdk.get<int()>("pending_callbacks");
        struct outcome { int order; bool success; int32_t code; int freed = 0; };
        static std::vector<outcome*> delivered;
        delivered.clear();
        auto callback = [](Discord_ClientResult* result, void* data) {
            auto* item = static_cast<outcome*>(data);
            item->success = mpvrp_test_api->Discord_ClientResult_Successful(result);
            item->code = item->success ? 0 : mpvrp_test_api->Discord_ClientResult_ErrorCode(result);
            delivered.push_back(item);
        };
        auto release = [](void* data) { ++static_cast<outcome*>(data)->freed; };
        mpvrp_test_api = state.discord_api.get();
        playback m;
        m.title = "Film";
        const auto card = format_activity(m, json::object());
        outcome first{1}, second{2};
        publish_activity(state, card, callback, &first, release);
        publish_activity(state, card, callback, &second, release);
        if (!delivered.empty() || pending_callbacks() != 2) return 1;
        set_next_result(false, 4000);
        state.discord_api->Discord_RunCallbacks();
        if (delivered.size() != 2 || delivered[0] != &first || delivered[1] != &second) return 1;
        if (first.success || first.code != 4000 || first.freed != 1 || second.freed != 1) return 1;
        set_next_result(true, 0);
        outcome third{3};
        publish_activity(state, card, callback, &third, release);
        state.discord_api->Discord_RunCallbacks();
        if (!third.success || third.freed != 1 || pending_callbacks() != 0) return 1;
        take_calls();
    }
    {
        // Streams can share the channel, title and link separately.
        playback stream;
        stream.video = true;
        stream.title = "Speedrun finale";
        stream.channel = "Channel Name";
        stream.provider = {{"kind","stream"},{"name","Channel Name"},{"stream_title","Speedrun finale"},
            {"link","https://www.twitch.tv/channelname"},{"live",true}};
        const auto full = format_activity(stream, json::object());
        if (full.dump().find("twitch.tv/channelname") == std::string::npos || full.at("name") != "Channel Name") return 1;
        const auto no_link = format_activity(stream, {{"stream_layout",{{"stream_link",false}}}});
        if (no_link.dump().find("twitch.tv") != std::string::npos) return 1;
        const auto no_channel = format_activity(stream, {{"stream_layout",{{"stream_channel",false}}},
            {"details_template","{channel}"}});
        if (no_channel.dump().find("Channel Name") != std::string::npos || no_channel.at("name") != "Speedrun finale") return 1;
        const auto no_title = format_activity(stream, {{"stream_title",false}});
        if (no_title.dump().find("Speedrun") != std::string::npos || no_title.at("name") != "Channel Name") return 1;
        const auto nothing = format_activity(stream, {{"stream_title",false},{"stream_channel",false},{"stream_link",false}});
        if (nothing.at("name") != "Stream" || nothing.dump().find("Channel") != std::string::npos) return 1;
    }
    playback music;
    music.video=false;
    music.title="Track";
    music.artist="Artist";
    auto repeated = format_activity(music, {{"headline"," {title} / {title} | {album} "}});
    if (repeated.at("name") != "Track / Track") return 1;
    auto layout = format_activity(music, {{"headline","Old override"},{"audio_layout",{{"preset","clean"}}}});
    if (layout.at("name") == "Old override") return 1;
    music.title="Artist - Track";
    music.track_title="Track";
    music.album="Album";
    const auto tagged_card = format_activity(music, json::object());
    if (tagged_card.at("name") != "Track" || tagged_card.at("details") != "Artist" ||
        tagged_card.at("state") != "Album" || tagged_card.contains("large_image") ||
        tagged_card.contains("buttons")) return 1;

    music.provider = {{"kind","recording"},{"name","Matched track"},{"artist","Matched artist"},{"album","Matched album"}};
    const auto music_card = format_activity(music, json::object());
    if (music_card.at("name") != "Matched track" || music_card.at("details") != "Matched artist" ||
        music_card.at("state") != "Matched album") return 1;
    playback movie;
    movie.video = true;
    movie.provider = {{"kind","movie"},{"provider","tmdb-movie"},{"name","Matched film"},{"year","2014"}};
    const auto movie_card = format_activity(movie, json::object());
    if (movie_card.at("name") != "Matched film" || movie_card.at("state") != "2014") return 1;

    // Templates fill each token once, keep braces from metadata, and respect Discord's two-character minimum.
    playback braces;
    braces.title = "{artist} Live";
    braces.artist = "Band";
    braces.track_title = "{artist} Live";
    auto literal = format_activity(braces, {{"headline","{title} by {artist}"},{"details_template","{unknown}|{artist}"},
        {"state_template","X"}});
    if (literal.at("name") != "{artist} Live by Band" || literal.at("details") != "Band" || literal.contains("state")) return 1;
    if (format_activity(braces, {{"headline","Y"}}).at("name") != "mpv") return 1;

    // Last.fm play count and loved state fill templates; an empty field drops its part.
    playback counted = braces;
    counted.title = counted.track_title = "Track";
    counted.plays = "12";
    if (format_activity(counted, {{"state_template","{plays} plays|{loved}"}}).at("state") != "12 plays") return 1;
    counted.loved = "Loved";
    if (format_activity(counted, {{"state_template","{plays} plays|{loved}"}}).at("state") != "12 plays · Loved") return 1;

    // Large image, badge and hover text choices.
    playback episode;
    episode.video = true;
    episode.title = "Loki";
    episode.provider = {{"kind","tv"},{"provider","tmdb-tv"},{"name","Loki"},{"numbering","S02E04"},
        {"cover","https://image.tmdb.org/poster.jpg"},{"still","https://image.tmdb.org/still.jpg"},{"link","https://www.themoviedb.org/tv/84958"}};
    auto plain = format_activity(episode, json::object());
    if (plain.at("large_image") != "https://image.tmdb.org/poster.jpg" || plain.at("large_text") != "Loki") return 1;
    auto still = format_activity(episode, {{"large_image","still"},{"large_text_template","{title} · {state}"},
        {"small_image","provider"},{"small_text_template","{status} · {year}|{status}"}});
    if (still.at("large_image") != "https://image.tmdb.org/still.jpg" || still.at("large_text") != "Loki · S02E04" ||
        still.at("small_image") != "https://www.google.com/s2/favicons?domain=themoviedb.org&sz=64" ||
        still.at("small_text") != "Playing") return 1;
    if (format_activity(episode, {{"large_image","mpv"}}).at("large_image").get<std::string>().find("mpv-icon") == std::string::npos) return 1;
    auto none = format_activity(episode, {{"large_image","off"},{"small_image","off"}});
    if (none.contains("large_image") || none.contains("large_text") || none.contains("small_image")) return 1;
    auto own = format_activity(episode, {{"large_image","custom"},{"large_image_url","https://img.example.org/{title}.png"}});
    if (own.at("large_image") != "https://img.example.org/Loki.png") return 1;
    if (format_activity(episode, {{"large_image","custom"},{"large_image_url","http://insecure.example.org/a.png"}}).contains("large_image")) return 1;
    if (format_activity(episode, {{"art",false}}).contains("large_image")) return 1;

    // Button slots: defaults, legacy settings, sites, fallbacks, custom URLs and limits.
    auto button = [](const json& card, size_t index, const char* field) {
        return card.contains("buttons") && card.at("buttons").size() > index
            ? card.at("buttons").at(index).value(field, std::string{}) : std::string{};
    };
    playback song;
    song.title = "Bring Me to Life";
    song.artist = "Evanescence";
    song.provider = {{"kind","recording"},{"provider","musicbrainz"},{"name","Bring Me to Life"},
        {"artist","Evanescence"},{"link","https://musicbrainz.org/recording/abc"}};
    auto song_card = format_activity(song, json::object());
    if (button(song_card,0,"label") != "View on Last.fm" ||
        button(song_card,0,"url") != "https://www.last.fm/music/Evanescence/_/Bring+Me+to+Life" ||
        song_card.at("buttons").size() != 1) return 1;
    song.provider["artist"] = "";
    song.artist = "";
    if (button(format_activity(song, json::object()),0,"label") != "View on MusicBrainz") return 1;
    song.provider["provider"] = "acoustid";
    if (button(format_activity(song, json::object()),0,"label") != "View on MusicBrainz") return 1;
    if (format_activity(song, {{"button",false}}).contains("buttons")) return 1;
    auto legacy = format_activity(song, {{"buttons",json::array({{{"label","Site"},{"url","https://example.org/a"}}})}});
    if (button(legacy,0,"label") != "Site" || legacy.at("buttons").size() != 1) return 1;
    if (format_activity(song, {{"buttons",json::array()}}).contains("buttons")) return 1;

    playback show;
    show.video = show.anime = true;
    show.anime_title = "A&B Show";
    show.anilist_id = 21;
    show.mal_id = 42;
    auto two = format_activity(show, {{"button_slots",json::array({{{"site","myanimelist"}},
        {{"site","anilist"},{"label","AniList · {title}"}}})}});
    if (button(two,0,"url") != "https://myanimelist.net/anime/42" || button(two,0,"label") != "View on MyAnimeList" ||
        button(two,1,"label") != "AniList · A&B Show") return 1;
    auto custom = format_activity(show, {{"button_slots",json::array({{{"site","custom"},{"label","Find {title}"},
        {"url","https://example.com/s?q={title}"}}})}});
    if (button(custom,0,"url") != "https://example.com/s?q=A%26B%20Show" || button(custom,0,"label") != "Find A&B Show") return 1;
    auto search = format_activity(show, {{"button_slots",json::array({{{"site","search-youtube"}}})}});
    if (button(search,0,"url") != "https://www.youtube.com/results?search_query=A%26B+Show" ||
        button(search,0,"label") != "Search on YouTube") return 1;
    auto duplicate = format_activity(show, {{"button_slots",json::array({{{"site","anilist"}},{{"site","provider"}}})}});
    if (duplicate.at("buttons").size() != 1) return 1;
    if (format_activity(show, {{"button_slots",json::array({{{"site","off"}}})}}).contains("buttons")) return 1;
    // Profile buttons link to the connected accounts and are left off until one is connected.
    const json profiles = {{"button_slots",json::array({{{"site","anilist"}},{{"site","anilist-profile"}}})}};
    if (format_activity(show, profiles).at("buttons").size() != 1) return 1;
    show.anilist_user = "Viewer";
    auto profile = format_activity(show, profiles);
    if (button(profile,1,"url") != "https://anilist.co/user/Viewer/" || button(profile,1,"label") != "My AniList") return 1;
    show.lastfm_user = "bad name/../x";
    if (format_activity(show, {{"button_slots",json::array({{{"site","lastfm-profile"}}})}}).contains("buttons")) return 1;
    show.lastfm_user = "Listener_1";
    if (button(format_activity(show, {{"button_slots",json::array({{{"site","lastfm-profile"}}})}}),0,"url")
        != "https://www.last.fm/user/Listener_1") return 1;
    show.mal_user = "Viewer-1";
    profile = format_activity(show, {{"button_slots",json::array({{{"site","myanimelist-profile"}}})}});
    if (button(profile,0,"url") != "https://myanimelist.net/profile/Viewer-1" ||
        button(profile,0,"label") != "My MyAnimeList") return 1;
    show.anilist_user.clear();
    show.lastfm_user.clear();
    show.mal_user.clear();
    if (format_activity(show, {{"button_slots",json::array({{{"site","custom"},{"label","Bad"},{"url","http://example.com"}}})}}).contains("buttons")) return 1;

    playback film;
    film.video = true;
    film.provider = {{"kind","movie"},{"provider","tmdb-movie"},{"name","Interstellar"},{"link","https://www.themoviedb.org/movie/157336"}};
    auto fallback = format_activity(film, {{"button_slots",json::array({{{"site","imdb"},{"fallback","tmdb"}}})}});
    if (button(fallback,0,"label") != "View on TMDB") return 1;
    film.provider["imdb"] = "tt0816692";
    auto imdb = format_activity(film, {{"button_slots",json::array({{{"site","imdb"},{"fallback","tmdb"}}})}});
    if (button(imdb,0,"url") != "https://www.imdb.com/title/tt0816692/") return 1;
    auto layered = format_activity(film, {{"movie_layout",{{"button_slots",json::array({{{"site","wikidata"},{"fallback","off"}}})}}}});
    if (layered.contains("buttons")) return 1;

    // Pause behavior per media layout: timeout minutes, generic card or hide while paused.
    playback paused_song = song;
    paused_song.paused = true;
    if (pause_timeout_seconds(paused_song, json::object(), 1800) != 1800) return 1;
    if (pause_timeout_seconds(paused_song, {{"recording_layout",{{"pause_timeout",5}}}}, 1800) != 300) return 1;
    if (pause_timeout_seconds(paused_song, {{"pause_timeout",0}}, 1800) != 0) return 1;
    if (pause_timeout_seconds(paused_song, {{"recording_layout",{{"while_paused","hide"}}}}, 1800) != 1) return 1;
    if (pause_timeout_seconds(show, {{"recording_layout",{{"pause_timeout",5}}}}, 1800) != 1800) return 1;
    auto quiet = format_activity(paused_song, {{"while_paused","generic"}});
    if (quiet.at("name") != "mpv" || quiet.contains("buttons") || quiet.contains("details")) return 1;
    paused_song.paused = false;
    if (format_activity(paused_song, {{"while_paused","generic"}}).at("name") == "mpv") return 1;

    const auto directory = std::filesystem::temp_directory_path() /
        ("mpvrp-store-"+std::to_string(std::chrono::steady_clock::now().time_since_epoch().count()));
    const auto database = directory / std::filesystem::path(u8"\u65E5\u672C\u8A9E.sqlite3");
    {
        profile_store store(database);
        const int first_revision = store.settings_revision();
        store.put("watch","1/2/3/0",{{"elapsed",1.0}});
        store.put("listen","window",{{"credited",1.0}});
        if (store.settings_revision() != first_revision) return 1;
        store.put("scrobbling","global",{{"enabled",true}});
        if (store.settings_revision() != first_revision + 1) return 1;
        store.clear("scrobbling","global");
        if (store.settings_revision() != first_revision + 2) return 1;
        store.put("appearance","global",{{"audio_layout",{{"headline","Old"},{"preset","original"}}}});
        store.save("appearance","global",{{"audio_layout",{{"preset","clean"}}}});
        if (store.get("appearance","global").at("audio_layout").contains("headline")) return 1;
        store.put("appearance","folder:/media",{{"audio_layout",{{"preset","detailed"}}}});
        store.put("appearance","file:/media/track.flac",{{"group",false}});
        auto effective = store.effective("appearance","/media/track.flac");
        if (effective.at("audio_layout").at("preset") != "detailed" || effective.at("group") != false) return 1;
        store.put("exclude","folder:/",{{"blocked",true}});
        if (!store.blocked("/media/track.flac")) return 1;
        store.clear("exclude","folder:/");
        store.put("exclude","folder:/media",{{"blocked",true}});
        if (store.blocked("/media-other/track.flac")) return 1;
        if (path_utf8(database).find("日本語") == std::string::npos) return 1;
        store.put("account","current",{{"persistent",false},{"id",7}});
        store.put("watch","7/18/2/0",{{"elapsed",73.0}});
        store.put("watch","8/18/2/0",{{"elapsed",12.0}});
        store.put("cache","v3:auto:old/hash",{{"expires",10}});
        store.put("flight","v3:auto:old/hash",{{"expires",10}});
        store.put("cache","v3:auto:wikidata/hash",{{"expires",1000}});
        if (store.prune_expired(500) != 2 || store.get("cache","v3:auto:wikidata/hash").empty()) return 1;
        const auto counts = store.record_counts();
        if (counts.value("watch",0) != 1 || counts.value("cache",0) != 1) return 1;
        const auto caches = store.records("cache");
        if (caches.size() != 1 || caches.at(0).value("label",std::string{}) != "v3:auto:wikidata") return 1;
        if (store.records("account").size() != 0 || store.records("watch").size() != 1) return 1;
        store.put("scrobbling","global",{{"enabled",true}});
        store.put("lastfm-queue","gen/1700000000/window",{{"artist","A"},{"track","T"},{"timestamp",1700000000}});
        store.put("lastfm-history","global",{{"tracks",nlohmann::json::array({{{"artist","A"}},{{"artist","B"}}})}});
        const auto lastfm_counts = store.record_counts();
        if (lastfm_counts.value("scrobbling",0) != 1 || lastfm_counts.value("lastfm-queue",0) != 1 ||
            lastfm_counts.value("lastfm-history",0) != 1) return 1;
        const auto queued = store.records("lastfm-queue");
        if (queued.size() != 1 || queued.at(0).value("track",std::string{}) != "T" ||
            queued.at(0).value("timestamp",0.0) != 1700000000.0) return 1;
        if (store.records("lastfm-history").at(0).value("tracks",0) != 2) return 1;
        if (store.episode_watch("7",18,"2").value("elapsed",0.0) != 73.0) return 1;
        if (store.episode_watch("7",18,"3") != nlohmann::json::object()) return 1;
        store.put("cycle","7/18",{{"number",1}});
        if (!store.episode_watch("7",18,"2").empty()) return 1;
        store.put("watch","7/18/2/1",{{"elapsed",10.0},{"first_watched",123000.0},{"last_watched",133000.0}});
        if (store.episode_watch("7",18,"2").value("last_watched",0.0) != 133000.0) return 1;
        if (store.episode_watch("8",18,"2").value("elapsed",0.0) != 12.0) return 1;
        // The tracked list decides whose records are used. backend.py's tracker() has the same table.
        const auto tracked = [&](const char* chosen) {
            if (*chosen) store.put("anilist-updates","global",{{"list",chosen}});
            else store.clear("anilist-updates","global");
            return profile_store::viewer_key(store.tracking_account());
        };
        if (tracked("") != "7" || tracked("both") != "7" || tracked("anilist") != "7" || !tracked("myanimelist").empty()) return 1;
        store.put("mal-account","current",{{"id",9},{"name","Viewer"},{"generation","m1"}});
        if (tracked("") != "7" || tracked("both") != "7" || tracked("anilist") != "7" || tracked("myanimelist") != "mal:9") return 1;
        store.put("watch","mal:9/18/2/0",{{"elapsed",31.0}});
        store.put("pending","mal:9/18/2/0",{{"account","m1"},{"episode",2}});
        if (store.records("watch").size() != 1 || store.records("watch").at(0).at("scope") != "mal:9/18/2/0" ||
            store.pending().size() != 1 || store.episode_watch("mal:9",18,"2").value("elapsed",0.0) != 31.0) return 1;
        const auto anilist = store.get("account","current");
        store.clear("account","current");
        if (tracked("") != "mal:9" || tracked("both") != "mal:9" || !tracked("anilist").empty()) return 1;
        store.put("mal-account","current",{{"name","Viewer"},{"generation","m1"}});
        if (tracked("") != "mal:Viewer") return 1;
        store.clear("mal-account","current");
        store.put("account","current",anilist);
        store.put("player","old-window",{{"session",2}});
        store.put("privacy","global",{{"mode","hidden"},{"block_lookup",true}});
        store.put("privacy","file:/media/track.flac",{{"mode","hidden"},{"block_lookup",true}});
    }
    const auto relocated = directory / "scripts" / "mpv-rich-presence" / "data.sqlite3";
    {
        profile_store store(relocated, database);
        if (!store.blocked("/media/track.flac")) return 1;
        if (!store.get("account","current").empty() || !store.get("player","old-window").empty()) return 1;
        if (!store.get("privacy","global").empty()) return 1;
        if (!store.get("privacy","file:/media/track.flac").value("block_lookup",false)) return 1;
        store.clear("exclude","folder:/media");
        store.put("privacy","global",{{"mode","hidden"}});
    }
    {
        profile_store store(relocated, database);
        if (store.blocked("/media/track.flac")) return 1;
        if (store.get("privacy","global").value("mode",std::string{}) != "hidden") return 1;
    }
    std::filesystem::remove(relocated);
    std::filesystem::remove(relocated.parent_path());
    std::filesystem::remove(relocated.parent_path().parent_path());
    std::filesystem::remove(database);
    std::filesystem::remove(directory);
}
