// This file is part of mpv-rich-presence.
// Copyright (c) 2026 Alden Wu.
// Copyright (c) 2026 Youssef M. (Sirye8).
//
// mpv-rich-presence is free software: you can redistribute it and/or modify it
// under the terms of the GNU Affero General Public License as published by the
// Free Software Foundation, either version 3 of the License, or (at your
// option) any later version.
//
// mpv-rich-presence is distributed in the hope that it will be useful, but
// WITHOUT ANY WARRANTY; without even the implied warranty of MERCHANTABILITY or
// FITNESS FOR A PARTICULAR PURPOSE. See the GNU Affero General Public License
// for more details.
//
// You should have received a copy of the GNU Affero General Public License
// along with mpv-rich-presence. If not, see <https://www.gnu.org/licenses/>.

#ifndef NOMINMAX
#define NOMINMAX
#endif

#include <boost/dll.hpp>
#include <cmrc/cmrc.hpp>
#include <mpv/client.h>
#include <nlohmann/json.hpp>

#if defined(_WIN32)
#include <windows.h>
#else
#include <fcntl.h>
#include <unistd.h>
#endif

#include <algorithm>
#include <array>
#include <charconv>
#include "mpv_rich_presence/publish_activity.hpp"
#include <cctype>
#include <chrono>
#include <condition_variable>
#include <cstdint>
#include <ctime>
#include <filesystem>
#include <format>
#include <fstream>
#include <functional>
#include <mutex>
#include <random>
#include <regex>
#include <set>

#ifndef MPVRP_VERSION
#define MPVRP_VERSION "dev"
#endif
#include <sstream>
#include <string>
#include <string_view>
#include <system_error>
#include <thread>
#include <unordered_map>
#include <unordered_set>
#include <utility>
#include <vector>

#include "mpv_rich_presence/json_fields.hpp"
#include "mpv_rich_presence/lease_manager.hpp"
#include "mpv_rich_presence/image_loader.hpp"
#include "mpv_rich_presence/link.hpp"
#include "mpv_rich_presence/lookup_worker.hpp"
#include "mpv_rich_presence/mpv_utils.hpp"
#include "mpv_rich_presence/profiles.hpp"
#include "mpv_rich_presence/settings_rules.hpp"
#include "mpv_rich_presence/rich_presence_state.hpp"
#include "mpv_rich_presence/string_utils.hpp"

namespace chrono = std::chrono;
namespace fs = std::filesystem;
namespace dll = boost::dll;
using namespace std::literals;
using namespace mpvrp;

static constexpr chrono::milliseconds SLEEP_DURATION = 250ms;
static const std::string DISCORD_SDK_DIR = "discord_social_sdk";

CMRC_DECLARE(mpvrp);

// Helper functions

static std::string generate_instance_id()
{
    std::random_device rd;
    std::mt19937 gen(rd());
    std::uniform_int_distribution<uint64_t> dist;
    return std::to_string(dist(gen));
}





// True for an http(s) URL served from this machine: 127.0.0.1, localhost or [::1], without userinfo.
static bool is_loopback_url(std::string_view url)
{
    const auto scheme_end = url.find("://");
    if (scheme_end == std::string_view::npos) return false;
    const auto scheme = url.substr(0, scheme_end);
    if (scheme != "http" && scheme != "https") return false;
    auto host = url.substr(scheme_end + 3);
    host = host.substr(0, host.find_first_of("/?#"));
    if (host.find('@') != std::string_view::npos) return false;
    host = host.starts_with('[') ? host.substr(0, host.find(']') + 1) : host.substr(0, host.find(':'));
    std::string lower(host);
    std::ranges::transform(lower, lower.begin(), [](unsigned char c) { return static_cast<char>(std::tolower(c)); });
    return lower == "127.0.0.1" || lower == "localhost" || lower == "[::1]";
}

static bool sharing_hidden(const rich_presence_state& state)
{
    return state.hidden_file || state.hidden_until_exit || chrono::steady_clock::now() < state.hide_until
        || state.privacy.value("mode", std::string("full")) == "hidden";
}

static std::string rule_scope(const std::string& scope)
{
    return scope == "file override" ? "this file" : scope == "folder profile" ? "this folder" :
        scope == "global" ? "all files" : "the configuration";
}

// Names the rule that decides whether this window shares, in the order the checks apply.
static std::string discord_status(const rich_presence_state& state, bool active, bool ready)
{
    if (!state.config_received) return "Waiting for configuration";
    if (state.store_failed) return "Saved data unavailable";
    if (state.profiles_unread || (!state.store_error.empty() && chrono::steady_clock::now() - state.store_error_time < 5s))
        return "Saved data busy · retrying";
    if (state.private_session) return "Private session";
    if (private_elsewhere(state)) return "Private in mpv-aura-osd";
    if (!state.is_enabled.value_or(false)) return "Sharing off";
    if (!state.application_id) return "Set a Discord application ID";
    if (!state.scope_path.empty() && !folder_exception_active(state) && !passes_configured_folders(state))
        return "Blocked by folder filter";
    if (state.hard_block) return "Blocked by an exclusion";
    if (state.privacy.value("block_lookup", false)) return "Blocked by privacy for " + rule_scope(state.privacy_scope);
    if (!local_permission(state)) return "No eligible media";
    if (state.hidden_file) return "Hidden for this file";
    if (state.hidden_until_exit) return "Hidden until this window closes";
    if (const auto left = state.hide_until - chrono::steady_clock::now(); left > 0s)
        return std::format("Hidden for {} more min", chrono::duration_cast<chrono::minutes>(left + 59s).count());
    if (state.privacy.value("mode", std::string("full")) == "hidden") return "Hidden by privacy for " + rule_scope(state.privacy_scope);
    if (state.pinned_elsewhere) return "Another window is pinned";
    if (!active) return "Another window owns Discord";
    if (state.rpc_hidden_by_timeout) return "Pause timeout";
    if (!ready) return "Waiting for Discord SDK";
    return "Sharing";
}

static bool is_window_eligible(const rich_presence_state& state)
{
    return local_permission(state) && state.is_enabled.value_or(false) && state.application_id && !sharing_hidden(state) && !state.pinned_elsewhere;
}

static bool lookup_allowed(const rich_presence_state& state)
{
    return (local_permission(state) && state.is_enabled.value_or(false) && state.application_id && !sharing_hidden(state))
        || (local_permission(state) && state.tracking.value("without_sharing", false)
        && state.tracking.value("mode", std::string("off")) != "off");
}

// Recognition

static const lookup_result* anime_in(const rich_presence_state& state)
{
    return state.found && state.found->result.anime ? &state.found->result : nullptr;
}

static std::string title_of(const recognition::anime& entry)
{
    return !entry.romaji.empty() ? entry.romaji : !entry.english.empty() ? entry.english : entry.native;
}

// The episode a list would be set to, which can differ from the number the file shows.
static std::string tracked_episode(const lookup_result& anime)
{
    if (anime.watch) return anime.film ? "1" : std::to_string(anime.progress);
    return std::ranges::all_of(anime.episode, [](unsigned char c) { return std::isdigit(c); }) ? anime.episode : "";
}

static std::pair<std::string, std::string> provider_keys(const fs::path& config)
{
    std::pair<std::string, std::string> keys;
    std::ifstream input(config);
    const auto trim = [](std::string text)
    {
        const auto start = text.find_first_not_of(" \t\r"), end = text.find_last_not_of(" \t\r");
        return start == std::string::npos ? std::string{} : text.substr(start, end - start + 1);
    };
    for (std::string line; std::getline(input, line);)
    {
        if (line.starts_with("\xEF\xBB\xBF")) line.erase(0, 3);
        const auto at = line.find('=');
        if (at == std::string::npos) continue;
        const auto name = trim(line.substr(0, at));
        auto value = trim(line.substr(at + 1));
        while (value.starts_with('"')) value.erase(0, 1);
        while (value.ends_with('"')) value.pop_back();
        if (name == "tmdb_key") keys.first = value;
        else if (name == "acoustid_key") keys.second = value;
    }
    return keys;
}

// Everything recognition may use of what the player knows about the open file.
static void describe_file(rich_presence_state& state, const std::string& disk)
{
    auto job = std::make_shared<lookup_job>();
    const auto tag = [&](const char* name) { return get_mpv_string(state.mpv, std::format("metadata/by-key/{}", name).c_str()); };
    job->video = state.media_has_video;
    job->remote = state.scope_path.starts_with("stream-");
    job->seconds = get_mpv_double(state.mpv, "duration");
    job->name = get_mpv_string(state.mpv, "filename");
    bool torrent = false;
    if (!job->remote)
    {
        job->path = state.scope_path;
        job->disk = disk;
        if (job->name.empty()) job->name = path_utf8(utf8_path(state.current_file_path).filename());
        job->embedded_title = tag("title");
        job->tmdb = tag("TMDB");
    }
    else
    {
        static const std::regex page(R"(^https://(?:www\.)?(?:youtube\.com/watch\?v=[A-Za-z0-9_-]{11}|youtu\.be/[A-Za-z0-9_-]{11}|twitch\.tv/[A-Za-z0-9_]+)$)");
        if (state.current_file_path.size() < 200 && std::regex_match(state.current_file_path, page)) job->page = state.current_file_path;
        job->channel = state.channel;
        job->live = job->seconds <= 0;
        // mpv-aura-osd plays a file of a torrent under torrent://<hash>/<number>/<file name>.
        torrent = state.current_file_path.starts_with("torrent://");
        job->local_stream = torrent || is_loopback_url(state.current_file_path);
    }
    if (job->remote || !job->video) job->title = torrent && job->video ? job->name : state.media_title;
    if (!job->video)
    {
        job->track_title = state.track_title;
        job->artist = state.media_artist;
        job->album = state.album;
        job->album_artist = tag("album_artist");
        if (job->album_artist.empty()) job->album_artist = tag("albumartist");
        job->date = tag("date");
        job->isrc = tag("ISRC");
        job->recording = tag("MUSICBRAINZ_TRACKID");
        job->release = tag("MUSICBRAINZ_ALBUMID");
    }
    else
    {
        recognition::file_facts facts;
        const auto track = [&](int i, const char* name) { return std::format("track-list/{}/{}", i, name); };
        for (int i = 0, count = get_mpv_int(state.mpv, "track-list/count"); i < count; ++i)
        {
            const auto type = get_mpv_string(state.mpv, track(i, "type").c_str());
            // Sidecar subtitles and dubs say nothing about where the file came from.
            if (get_mpv_string(state.mpv, track(i, "external").c_str()) == "yes") continue;
            if (type == "sub") ++facts.subtitles;
            else if (type == "audio")
                facts.audio.push_back({get_mpv_string(state.mpv, track(i, "codec").c_str()), get_mpv_string(state.mpv, track(i, "lang").c_str()),
                    get_mpv_int(state.mpv, track(i, "demux-channel-count").c_str())});
            else if (type == "video" && !facts.width && get_mpv_string(state.mpv, track(i, "image").c_str()) != "yes")
            {
                facts.width = get_mpv_int(state.mpv, track(i, "demux-w").c_str());
                facts.height = get_mpv_int(state.mpv, track(i, "demux-h").c_str());
                facts.rotation = get_mpv_int(state.mpv, track(i, "demux-rotation").c_str());
                facts.fps = get_mpv_double(state.mpv, track(i, "demux-fps").c_str());
            }
        }
        facts.chapters = get_mpv_int(state.mpv, "chapters");
        for (int i = 0, count = (std::min)(get_mpv_int(state.mpv, "metadata/list/count"), 200); i < count; ++i)
            facts.tags.push_back(get_mpv_string(state.mpv, std::format("metadata/list/{}/key", i).c_str()));
        job->facts = std::move(facts);
    }
    state.media = std::move(job);
}

static void prepare_job(rich_presence_state& state)
{
    state.media->source = text(state.sources, "source");
    if (state.media->source.empty()) state.media->source = "auto";
    state.media->correction = state.correction;
    state.media->options = state.recognition_options;
    // Only what changes the answer goes along, so a setting of the prompt does not start a new lookup.
    if (const auto mode = text(state.personal_options, "mode"); !mode.empty()) state.media->options["personal"] = mode;
    if (state.personal_options.contains("folders")) state.media->options["personal_folders"] = state.personal_options["folders"];
}

// Keeps the worker on the open file and its rules, and picks up what it found. Returns whether something changed.
static bool update_lookup(rich_presence_state& state)
{
    const auto before = state.found;
    if (state.lookup->changed())
        for (const auto& notice : state.lookup->notices())
        {
            const char* args[] = {"script-message-to", "mpv_rich_presence", "notice", notice.message.c_str(), state.lookup_page.c_str(), nullptr};
            mpv_command(state.mpv, args);
            state.look_again |= notice.again;
        }
    if (!state.media || !lookup_allowed(state) || !state.provider.empty() || text(state.sources, "source") == "local")
    {
        if (state.asked) state.lookup->forget();
        state.asked.reset();
        state.found.reset();
        state.look_again = state.ask_services = false;
        return before != state.found;
    }
    prepare_job(state);
    if (state.pick.check_saved && state.store && state.found && state.found->done && !state.correction.contains("id"))
    {
        // Another window or the Saved choices page may have changed what this file was set to.
        state.pick.check_saved = false;
        const auto& scopes = state.found->scopes;
        nlohmann::json saved;
        for (const auto& scope : {scopes.file, scopes.season, scopes.series})
            if (saved.empty() && !scope.empty()) saved = state.store->get("choice", scope);
        if (saved.empty() ? !state.found->result.chosen.empty() : saved != state.found->result.chosen) state.look_again = true;
    }
    if (!state.asked || state.look_again || !state.asked->same_file(*state.media))
    {
        state.asked = std::make_shared<const lookup_job>(*state.media);
        state.lookup->look_up(*state.asked, state.ask_services);
        state.look_again = state.ask_services = false;
    }
    state.found = state.lookup->found();
    return before != state.found;
}

// Tells other scripts what the open file is and what they may do with it.
static void tell_link(rich_presence_state& state)
{
    link_state now;
    now.path = state.current_file_path;
    now.hidden = !state.config_received || state.store_failed || state.private_session || private_elsewhere(state) || state.profiles_unread || state.hard_block
        || state.privacy.value("block_lookup", false) || sharing_hidden(state)
        || (!folder_exception_active(state) && !passes_configured_folders(state));
    now.allowed = !now.hidden && (state.media_has_audio || state.media_has_video);
    now.looking = state.asked && !(state.found && state.found->done);
    now.saved = state.provider;
    now.found = state.found ? &state.found->result : nullptr;
    auto playing = playing_info(now);
    if (const auto url = state.linked && state.store ? playing_cover(now) : std::string{}; url != state.link_cover)
    {
        state.link_cover = url;
        state.link_cover_file.clear();
        if (!url.empty()) state.images->load({url, "original", path_utf8(state.database_path.parent_path() / "covers" / cover_name(url)), mpv_client_name(state.mpv)});
    }
    if (!state.link_cover_file.empty())
    {
        playing["cover"] = state.link_cover_file;
        if (!state.link_cover_colour.empty()) playing["cover_color"] = state.link_cover_colour;
    }
    if (playing == state.told_playing) return;
    set_mpv_native(state.mpv, "user-data/mpv-rich-presence/playing", playing);
    state.told_playing = std::move(playing);
}

// What is being asked or counted for the open file ends when it becomes private.
static void stop_services(const rich_presence_state& state)
{
    if (!state.store) return;
    state.store->clear("player", state.instance_id);
    state.store->clear("response", state.instance_id);
    state.store->put("cancel", state.instance_id, {{"session", state.file_session}});
}

static void tell_panel(const rich_presence_state& state, const char* message, const nlohmann::json& data)
{
    const auto payload = data.dump(-1, ' ', false, nlohmann::json::error_handler_t::replace);
    const char* args[] = {"script-message-to", "mpv_rich_presence", message, payload.c_str(), nullptr};
    mpv_command_async(state.mpv, 0, args);
}

// A match saved for a whole folder or for everything decides before any choice made here can.
static bool pinned_wider(const rich_presence_state& state)
{
    return (!state.provider.empty() && state.provider_scope != "file override")
        || (state.correction.contains("id") && state.match_scope != "file override");
}

// Offers the best candidates while recognition is unsure, or whenever the user opens the picker.
static void update_pick(rich_presence_state& state)
{
    auto& pick = state.pick;
    if (!pick.search.empty())
        if (auto answer = state.lookup->searched(); text(answer, "id") == pick.search && text(answer, "state") != "searching")
        {
            pick.search.clear();
            tell_panel(state, "pick-results", answer);
        }
    if (!pick.listing.empty())
        if (const auto answer = state.lookup->searched(); text(answer, "id") != pick.listing || text(answer, "state") != "searching")
        {
            pick.listed = text(answer, "id") == pick.listing ? answer.value("results", nlohmann::json::array()) : nlohmann::json::array();
            pick.listing.clear();
            pick.judged = false;
        }
    if (pick.judged && pick.of == state.found) return;
    if (pick.of != state.found)
    {
        pick.listing.clear();
        pick.listed = nullptr;
    }
    pick.of = state.found;
    pick.judged = true;
    const bool ready = state.found && state.found->done;
    const auto level = text(state.prompt_options, "level");
    const int limit = !state.prompt_options.value("enabled", true) ? 0 : level == "doubt" ? 1 : level == "often" ? 3 : 2;
    const auto about = text(state.prompt_options, "about");
    const auto series = ready ? state.found->scopes.series : std::string{};
    const bool unsure = ready && !pick.closed && state.found->result.doubt > 0 && state.found->result.doubt <= limit
        && !state.found->result.candidates.empty() && !pick.quiet.contains(series)
        && (about != (state.found->job.video ? "music" : "videos"));
    // The picker the user opened waits for an answer that is still on its way.
    if (!unsure && !(pick.manual && state.media && lookup_allowed(state) && (ready || !state.asked)))
    {
        if (!pick.id.empty()) tell_panel(state, "pick-offer", nlohmann::json::object());
        pick.id.clear();
        pick.holding = false;
        return;
    }
    const auto scopes = ready ? state.found->scopes : scopes_of(*state.media);
    const auto result = ready ? state.found->result : lookup_result{};
    pick.id = std::format("{}-{}", state.file_session, ++pick.count);
    pick.holding = unsure && !pick.manual && state.prompt_options.value("hold", true);
    // A title that was picked before, or a personal video, came without a list. The picker needs one.
    if (pick.manual && ready && result.candidates.empty() && pick.listed.is_null() && pick.listing.empty() && pick.search.empty())
    {
        pick.listing = pick.id + "-titles";
        state.lookup->search(*state.media, {{"id", pick.listing}, {"provider", state.media->video ? "file" : "musicbrainz"}, {"query", scopes.label}, {"identifier", 0}});
    }
    tell_panel(state, "pick-offer", {{"id", pick.id}, {"session", state.file_session}, {"manual", pick.manual}, {"file", state.media->name},
        {"video", state.media->video}, {"label", scopes.label}, {"episodes", scopes.episodes}, {"series", !scopes.series.empty()}, {"one", !scopes.file.empty()},
        {"chosen", !result.chosen_by.empty()}, {"matched", result.anime || !result.hit.empty()}, {"personal", result.personal}, {"doubt", result.doubt}, {"why", result.why},
        {"candidates", result.candidates.empty() && pick.listed.is_array() ? pick.listed : result.candidates}, {"looking", !ready || !pick.listing.empty()}, {"options", state.prompt_options},
        {"theme", state.store ? state.store->get("panel-theme", "global") : nlohmann::json::object()},
        {"look", state.store ? state.store->get("panel-options", "global") : nlohmann::json::object()}});
}

static void answer_pick(rich_presence_state& state, const std::string& action, const nlohmann::json& req)
{
    auto& pick = state.pick;
    if (action == "pick_open")
    {
        if (!state.media || !lookup_allowed(state) || pinned_wider(state))
        {
            const char* reason = !state.media ? "Open a file first." : pinned_wider(state) ? "A match saved for this folder decides. Change it in Recognition & folders."
                : "Recognition is off for this file.";
            const char* args[] = {"script-message-to", "mpv_rich_presence", "notice", reason, "", nullptr};
            mpv_command(state.mpv, args);
            return;
        }
        pick.manual = true;
        pick.judged = false;
        return;
    }
    if (action == "pick_undo")
    {
        if (!state.media || !state.lookup) return;
        prepare_job(state);
        state.lookup_page.clear();
        state.lookup->choose(*state.media, nullptr, "series");
        return;
    }
    if (pick.id.empty() || req.value("id", std::string{}) != pick.id || !state.media) return;
    if (action == "pick_search")
    {
        const auto provider = req.value("provider", std::string{}), query = req.value("query", std::string{}).substr(0, 300);
        if (query.empty() || !std::set<std::string>{"anilist", "tmdb-movie", "tmdb-tv", "musicbrainz"}.contains(provider)) return;
        pick.search = req.value("request", std::string{}).substr(0, 64);
        prepare_job(state);
        state.lookup->search(*state.media, {{"id", pick.search}, {"provider", provider}, {"query", query}, {"identifier", 0}});
        return;
    }
    if (action == "pick_choose")
    {
        const auto wanted = req.value("candidate", nlohmann::json());
        nlohmann::json row;
        if (wanted == "none") row = {{"provider", "none"}};
        else if (wanted.is_object())
        {
            // The panel names a row. What is saved is the row as the service gave it.
            const auto find = [&](const nlohmann::json& rows)
            {
                if (rows.is_array()) for (const auto& r : rows)
                    if (row.is_null() && r.value("id", nlohmann::json()) == wanted.value("id", nlohmann::json(0)) && text(r, "provider") == text(wanted, "provider")) row = r;
            };
            if (state.found) find(state.found->result.candidates);
            find(pick.listed);
            find(state.lookup->searched().value("results", nlohmann::json::array()));
            if (row.is_null()) return;
        }
        // The new choice replaces what was saved for this one file.
        if (state.store && !state.scope_path.empty())
        {
            const auto file = "file:" + state.scope_path;
            state.store->clear("provider", file);
            auto match = state.store->get("match", file);
            const auto before = match.size();
            for (const auto* key : {"id", "not_anime", "episode"}) match.erase(key);
            if (match.empty()) state.store->clear("match", file);
            else if (match.size() != before) state.store->put("match", file, match);
            read_profiles(state);
        }
        prepare_job(state);
        state.lookup_page.clear();
        state.lookup->choose(*state.media, row, req.value("reach", std::string("series")));
    }
    else if (action != "pick_dismiss") return;
    else if (req.value("quiet", false) && state.found && !state.found->scopes.series.empty()) pick.quiet.insert(state.found->scopes.series);
    pick.closed = true;
    pick.manual = pick.holding = false;
    pick.id.clear();
}

static std::string recognition_status(const rich_presence_state& state, bool allowed)
{
    if (!allowed) return "Blocked";
    if (!state.provider.empty()) return "Matched";
    if (!state.asked) return "Local title or tags";
    if (!state.found) return "Searching";
    const auto& result = state.found->result;
    if (result.anime || !result.hit.empty()) return "Matched";
    if (result.unavailable) return "Provider unavailable";
    if (result.skipped) return "Not recognized, your choice";
    if (result.personal) return "Personal video";
    return result.ambiguous || !result.review.empty() ? "Ambiguous match" : "No match";
}

// React to configuration or eligibility changes
static void on_eligibility_changed(rich_presence_state& state)
{
    state.force_update = true;
    bool eligible = lookup_allowed(state);

    if (!eligible)
    {
        state.found.reset();
        if ((state.is_rpc_visible || state.publish_pending) && state.discord_api && state.discord)
        {
            state.discord_api->Discord_Client_ClearRichPresence(&state.discord->get());
            state.is_rpc_visible = false;
            state.presence_wanted = false;
            state.publish_pending = false;
            ++state.publish_generation;
        }
    }
}

// Event handlers

static nlohmann::json current_ask_proposal(rich_presence_state& state)
{
    const auto mode = state.tracking.value("mode", std::string{});
    if (state.pick.holding || !state.store || (mode != "ask" && mode != "auto") || !lookup_allowed(state))
        return {};
    const auto player = state.store->get("player", state.instance_id);
    if (player.value("session", UINT64_MAX) != state.file_session)
        return {};
    const auto account = state.store->tracking_account();
    const auto viewer = profile_store::viewer_key(account);
    const int media = player.value("media", 0);
    const auto episode = player.value("episode", std::string{});
    if (viewer.empty() || media <= 0 || account.value("expired", false))
        return {};
    const auto* anime = anime_in(state);
    if (!anime || anime->anime->id != media || tracked_episode(*anime) != episode) return {};
    if (mode == "auto" && !anime->review.empty())
        return {{"key","episode-review"},{"media",media},{"title",title_of(*anime->anime)},
            {"account",account.value("generation",std::string{})},{"review_only",anime->review}};
    if (!player.value("watch_episode", false) || !anime->watch || episode.empty()) return {};
    const auto scope = std::format("{}/{}", viewer, media);
    const auto cycle = state.store->get("cycle", scope).value("number", 0);
    const auto proposal = state.store->get("pending", std::format("{}/{}/{}", scope, episode, cycle));
    if (proposal.empty() || proposal.value("offline", false) || !proposal.contains("status")
        || proposal.value("account", std::string{}) != account.value("generation", std::string{}))
        return {};
    if (mode == "auto")
    {
        const auto base = proposal.value("base",nlohmann::json::object());
        // Older builds only left proposals pending in Auto when they needed review,
        // or when a consecutive update failed. In either case let the user decide.
        if (!proposal.value("needs_review", !base.empty())) return {};
    }
    return proposal;
}

// The accent colour and light mode chosen in Windows. Empty elsewhere.
static nlohmann::json system_look()
{
    auto look = nlohmann::json::object();
#ifdef _WIN32
    const auto read = [](const wchar_t* key, const wchar_t* name) -> std::optional<DWORD>
    {
        DWORD value = 0, size = sizeof value;
        if (RegGetValueW(HKEY_CURRENT_USER, key, name, RRF_RT_REG_DWORD, nullptr, &value, &size) != ERROR_SUCCESS) return std::nullopt;
        return value;
    };
    if (const auto accent = read(L"Software\\Microsoft\\Windows\\DWM", L"AccentColor"))
        look["accent"] = std::format("{:02X}{:02X}{:02X}", *accent & 255, *accent >> 8 & 255, *accent >> 16 & 255);
    if (const auto light = read(L"Software\\Microsoft\\Windows\\CurrentVersion\\Themes\\Personalize", L"AppsUseLightTheme")) look["light"] = *light != 0;
#endif
    return look;
}

static std::string ask_prompt_id(const rich_presence_state& state, const nlohmann::json& proposal)
{
    if (proposal.empty()) return {};
    return std::format("{}/{}/{}/{}", state.file_session, proposal.at("account").get<std::string>(),
        proposal.at("key").get<std::string>(), proposal.value("revision", std::string{}));
}

static void publish_ask_offer(rich_presence_state& state, const nlohmann::json& proposal)
{
    auto id = ask_prompt_id(state, proposal);
    if (id == state.dismissed_ask) id.clear();
    const auto timing = state.tracking.value("mode", std::string{}) == "auto" ? "leave" :
        state.tracking.value("ask_timing",std::string("threshold"));
    auto offer = id.empty() ? nlohmann::json::object() :
        nlohmann::json{{"id",id},{"session",state.file_session},{"proposal",proposal},
            {"timing",timing},
            {"position",timing == "leave" ? state.tracking.value("ask_leave_position",std::string("center")) :
                state.tracking.value("ask_position",std::string("top-right"))},
            {"seconds",state.tracking.value("ask_timeout",30)},{"theme",state.store->get("panel-theme","global")},
            {"options",state.store->get("panel-options","global")}};
    const auto payload = offer.dump(-1, ' ', false, nlohmann::json::error_handler_t::replace);
    if (payload == state.ask_payload) return;
    const char* args[] = {"script-message-to", "mpv_rich_presence", "ask-review", payload.c_str(), nullptr};
    if (mpv_command_async(state.mpv, 0, args) < 0) return;
    state.ask_payload = payload;
    state.ask_offer = std::move(id);
}

// Takes back the last change. One click can write more than one record, and turning the wheel writes many,
// so whatever was saved in one go is taken back in one go.
static bool undo_change(rich_presence_state& state)
{
    if (state.undo.empty()) return false;
    auto time = state.undo.back().time;
    while (!state.undo.empty() && time - state.undo.back().time < chrono::milliseconds(300))
    {
        auto change = std::move(state.undo.back());
        state.undo.pop_back();
        time = change.time;
        if (change.before.empty()) state.store->clear(change.category, change.scope);
        else state.store->put(change.category, change.scope, change.before);
    }
    return true;
}

// Prompts look like the panel, which may not have been opened yet.
static void tell_look(const rich_presence_state& state)
{
    if (state.store) tell_panel(state, "look", {{"theme", state.store->get("panel-theme", "global")}, {"look", state.store->get("panel-options", "global")},
        {"system", system_look()}, {"cover", state.card_image}});
}

// Remembers what a settings record held before a change from the panel, so it can be undone.
static void remember_change(rich_presence_state& state, const std::string& category, const std::string& scope, nlohmann::json before)
{
    // Where new settings are saved is not a setting someone wants back.
    if (category == "save-scopes" || state.store->get(category, scope) == before) return;
    if (state.undo.size() == 40) state.undo.erase(state.undo.begin());
    state.undo.push_back({category, scope, std::move(before), chrono::steady_clock::now()});
    if (category.starts_with("panel-")) tell_look(state);
    tell_panel(state, "saved", {{"category", category}});
}

// The panel and the prompts can take their accent from the artwork on the card.
static void note_card_image(rich_presence_state& state, const nlohmann::json& card)
{
    auto image = card.value("large_image", std::string{});
    if (!image.starts_with("https://")) image.clear();
    if (image == state.card_image) return;
    state.card_image = std::move(image);
    tell_look(state);
}

// Opens the saved data on first use, then reads the rules. When another window holds the database
// at startup this throws; the main loop calls it again until it succeeds.
static void connect_store(rich_presence_state& state)
{
    if (!state.store)
    {
        state.store_failed = true;
        auto path = utf8_path(state.store_setup.at("database").get<std::string>());
        auto legacy = utf8_path(state.store_setup.value("legacy_database", std::string{}));
        state.store = std::make_unique<profile_store>(path, legacy);
        try { state.store->prune_expired(std::time(nullptr)); } catch (...) {}
        state.database_path = path;
        state.store_failed = false;
        const auto folder = path.parent_path();
        lookup_worker::settings places{path, folder / "titles.sqlite3", state.catalog_cache_hours};
        // Read here, so a personal key is never passed on a command line or through a log.
        std::tie(places.tmdb_key, places.acoustid_key) = provider_keys(folder.parent_path().parent_path() / "script-opts" / "rich-presence.conf");
        state.lookup->setup(std::move(places));
    }
    read_profiles(state);
    tell_look(state);
    if (state.store->has_watch_records())
    {
        const char* args[] = {"script-message-to","mpv_rich_presence","start-service",state.instance_id.c_str(),nullptr};
        mpv_command(state.mpv,args);
    }
}

static void handle_client_message(rich_presence_state& state, mpv_event_client_message* msg)
{
    if (msg->num_args == 0)
        return;

    auto is_enabled_prev = state.is_enabled;

    if (msg->args[0] == "image"s && msg->num_args == 5)
    {
        state.images->load({msg->args[4], msg->args[2], msg->args[3], msg->args[1]});
        return;
    }

    // Where the panel and the prompts are, for scripts that want to stay out of their way.
    if (msg->args[0] == "boxes"s && msg->num_args == 2)
    {
        const auto boxes = nlohmann::json::parse(msg->args[1], nullptr, false);
        if (boxes.is_array()) set_mpv_native(state.mpv, "user-data/mpv-rich-presence/boxes", boxes);
        return;
    }

    if (msg->args[0] == "panel-image"s && msg->num_args == 5)
    {
        if (msg->args[1] != state.link_cover || msg->args[3] != "yes"s) return;
        state.link_cover_file = msg->args[2];
        state.link_cover_colour = msg->args[4];
        return;
    }

    if (msg->args[0] == "panel"s && msg->num_args == 2)
    {
        try
        {
            auto req = nlohmann::json::parse(msg->args[1]);
            auto action = req.at("action").get<std::string>();
            if (action == "snapshot")
            {
                state.snapshot_request = req.value("nonce", std::string("menu"));
                state.panel_page = req.value("page",std::string("Menu"));
                state.panel_records = req.value("records", std::string{});
                return;
            }
            if (action == "setup")
            {
                state.config_preset = req.value("preset", std::string("original"));
                state.catalog_cache_hours = std::clamp(req.value("catalog_cache_hours",24),0,168);
                const auto source = req.value("source", std::string("auto"));
                state.config_source = valid_source(source) ? source : "auto";
                if (state.config_source != source) mpv_print(state.mpv, "Invalid recognition_source. Using Automatic.");
                state.store_setup = req;
                connect_store(state);
                return;
            }
            if (req.value("session", state.file_session) != state.file_session) return;
            if (action=="lastfm_cancel" && state.store)
            {
                state.store->put("lastfm-cancel",state.instance_id,{{"time",static_cast<double>(std::time(nullptr))}});
                return;
            }
            if (action=="mal_cancel" && state.store)
            {
                state.store->put("mal-cancel",state.instance_id,{{"time",static_cast<double>(std::time(nullptr))}});
                return;
            }
            if (action=="cancel_steps" && state.store)
            {
                state.store->put("step-cancel",state.instance_id,{{"time",static_cast<double>(std::time(nullptr))}});
                return;
            }
            if (action=="cancel_connect" && state.store)
            {
                state.store->put("signin-cancel",state.instance_id,{{"id",req.value("id",std::string{})}});
                return;
            }
            if (action=="idle_pin" && state.store)
            {
                state.yield_idle_pin = req.value("enabled",false);
                state.store->save("panel","global",{{"yield_idle_pin",state.yield_idle_pin}});
                return;
            }
            if (action.starts_with("pick_"))
            {
                answer_pick(state, action, req);
                return;
            }
            if (action == "ask_dismiss")
            {
                if (req.value("id", std::string{}) == state.ask_offer)
                    state.dismissed_ask = state.ask_offer;
                return;
            }
            if (action == "ask_refresh")
            {
                if (!state.ask_offer.empty())
                {
                    state.ask_payload.clear();
                    publish_ask_offer(state, current_ask_proposal(state));
                }
                return;
            }
            if (action == "service" && state.store)
            {
                auto job = req.at("job");
                auto op = job.at("op").get<std::string>();
                if (req.contains("ask_prompt"))
                {
                    const auto proposal = current_ask_proposal(state);
                    if ((op != "accept" && op != "skip") || state.ask_offer.empty() ||
                        req.at("ask_prompt") != state.ask_offer ||
                        ask_prompt_id(state, proposal) != state.ask_offer ||
                        proposal.contains("review_only") ||
                        job.value("proposal", std::string{}) != proposal.value("key", std::string{})) return;
                    job["revision"] = proposal.value("revision", std::string{});
                }
                // An anime opened from My list has nothing to do with the file. Only a private session pauses it.
                const bool from_list = op == "list-read" || op == "list-open" || op == "undo" || job.contains("pick") ||
                    (op == "list-step" && job.contains("key"));
                if (from_list && state.private_session) return;
                if (!from_list && (op == "search" || op == "select" || op == "write" || op == "accept" || op == "read" ||
                    op == "list-step") && !lookup_allowed(state)) return;
                if (op == "search" || op == "select")
                {
                    const auto request = job.value("request", std::string{});
                    if (request.empty() || request.size() > 64 || !state.media) return;
                    prepare_job(state);
                    if (op == "search")
                        state.lookup->search(*state.media, {{"id", request}, {"provider", job.value("provider", std::string{})},
                            {"query", job.value("query", std::string{}).substr(0, 300)}, {"identifier", job.value("identifier", nlohmann::json(0))}});
                    else
                    {
                        state.lookup_page = job.value("notice_page", std::string{});
                        state.lookup->select(*state.media, request, job.at("candidate"), job.value("scope", std::string{}));
                    }
                    return;
                }
                job["window"] = state.instance_id;
                job["session"] = state.file_session;
                if (op=="connect")
                {
                    const auto attempt = generate_instance_id();
                    job["attempt"] = attempt;
                    state.store->put("signin-request",state.instance_id,{{"id",attempt}});
                }
                {
                    const auto* anime = anime_in(state);
                    job["media"] = anime ? anime->anime->id : 0;
                }
                state.store->put("job", generate_instance_id(), job);
                const char* args[] = {"script-message-to","mpv_rich_presence","start-service",state.instance_id.c_str(),nullptr};
                mpv_command(state.mpv,args);
                return;
            }
            bool old_lookup = lookup_allowed(state);
            if (action == "private")
            {
                state.private_session = req.at("enabled").get<bool>();
                if (state.private_session) stop_services(state);
            }
            else if (action == "hide_file") state.hidden_file = !state.hidden_file;
            else if (action == "folder_exception")
            {
                const auto mode = req.value("mode", std::string{});
                if (mode != "off" && (state.scope_path.empty() || state.scope_path.starts_with("stream-"))) return;
                if (mode != "off" && mode != "file" && mode != "window") return;
                state.folder_exception = mode == "file" ? state.scope_path : "";
                state.folder_session_exception = mode == "window";
            }
            else if (action == "folder_filter" && state.store)
            {
                const auto mode = req.value("mode", std::string{});
                if (mode == "config") state.store->clear("folder-filter", "global");
                else if (mode == "disabled" || mode == "whitelist" || mode == "blacklist")
                    state.store->save("folder-filter", "global", {{"mode",mode}});
                else if (req.contains("folders"))
                {
                    const auto& list = req.at("folders");
                    if (!list.is_array() || list.size() > 256) return;
                    std::vector<std::string> folders;
                    for (const auto& item : list)
                    {
                        auto path = item.get<std::string>();
                        if (path.size() == 2 && path.back() == ':') path += '/';
                        if (path.size() > 4096 || path.find('\0') != std::string::npos ||
                            !utf8_path(path).is_absolute()) return;
                        const auto normalized = normalize_path(path);
                        const auto folder = normalized.empty() ? "/" : normalized;
                        if (std::find(folders.begin(), folders.end(), folder) == folders.end()) folders.push_back(folder);
                    }
                    state.store->save("folder-filter", "global", {{"folders",folders}});
                }
                else return;
                state.folder_exception.clear();
                state.folder_session_exception = false;
                read_profiles(state);
            }
            else if (action == "hide_hour") state.hide_until = chrono::steady_clock::now() + chrono::hours(1);
            else if (action == "hide_until_exit") state.hidden_until_exit = req.at("enabled").get<bool>();
            else if (action == "hide_minutes")
            {
                auto minutes = req.at("minutes").get<int>();
                if (minutes < 0 || minutes > 1440) return;
                state.hide_until = chrono::steady_clock::now() + chrono::minutes(minutes);
            }
            else if ((action == "pin" || action == "unpin") && state.store)
            {
                if (action == "pin" && local_permission(state))
                {
                    auto now = chrono::duration_cast<chrono::milliseconds>(chrono::system_clock::now().time_since_epoch()).count();
                    state.store->put("pin","current",{{"owner",state.instance_id},{"expires",now+6000}});
                    state.pinned_elsewhere = false;
                    if (is_window_eligible(state)) claim_active_instance(state.instance_id);
                }
                else if (action == "unpin") state.store->clear("pin","current");
            }
            else if (action == "claim")
            {
                if (is_window_eligible(state)) claim_active_instance(state.instance_id);
            }
            else if (action == "refresh_match")
            {
                if (!lookup_allowed(state)) return;
                if (state.store)
                {
                    state.store->put("generation","cache",{{"id",generate_instance_id()}});
                    state.store->trim_catalog(0);
                }
                state.look_again = state.ask_services = true;
            }
            else if (action == "undo" && state.store)
            {
                if (!undo_change(state)) return;
                read_profiles(state);
                tell_look(state);
                tell_panel(state, "saved", {{"undone", true}});
            }
            else if (action == "choice" && state.store)
            {
                // The Saved choices page: forget one, leave its files unrecognized, or give them a title that was searched for.
                const auto scope = req.at("scope").get<std::string>(), op = req.at("op").get<std::string>();
                auto before = state.store->get("choice", scope);
                if (before.empty()) return;
                const auto label = before.value("label", std::string{});
                if (op == "forget") state.store->clear("choice", scope);
                else if (op == "none") state.store->put("choice", scope, choice_of({{"provider", "none"}}, label));
                else if (op == "use")
                {
                    // The panel names a row. What is saved is the row as the service gave it.
                    const auto answer = state.lookup->searched();
                    if (text(answer, "id") != req.at("request").get<std::string>()) return;
                    nlohmann::json found;
                    for (const auto& row : answer.value("results", nlohmann::json::array()))
                        if (found.is_null() && row.value("id", nlohmann::json()) == req.at("candidate").at("id")
                            && text(row, "provider") == text(req.at("candidate"), "provider")) found = row;
                    if (found.is_null()) return;
                    state.store->put("choice", scope, choice_of(found, label));
                }
                else return;
                read_profiles(state);
                remember_change(state, "choice", scope, std::move(before));
            }
            else if ((action == "apply" || action == "clear") && state.store)
            {
                const auto category = req.at("category").get<std::string>();
                if (category == "panel" || category == "recognition-options" || category=="panel-theme" ||
                    category=="watch-retention" || category=="save-scopes" || category=="anilist-updates" || category=="panel-options" ||
                    category=="recognition-prompt" || category=="personal-videos")
                {
                    auto before = state.store->get(category,"global");
                    if (action == "clear")
                    {
                        auto saved = state.store->get(category,"global");
                        if (category=="panel" && req.value("field",std::string{})=="position")
                        {
                            saved.erase("position");
                            if (saved.empty()) state.store->clear(category,"global");
                            else state.store->put(category,"global",saved);
                        }
                        else if (category=="panel-options" && req.contains("fields"))
                        {
                            for (const auto& field : req.at("fields")) saved.erase(field.get<std::string>());
                            if (saved.empty()) state.store->clear(category,"global");
                            else state.store->put(category,"global",saved);
                        }
                        else state.store->clear(category,"global");
                    }
                    else if (const auto& values = req.at("values"); valid_settings(category,values))
                    {
                        if (category=="panel-theme") state.store->put(category,"global",values);
                        else state.store->save(category,"global",values);
                    }
                    if (category=="recognition-options" || category=="recognition-prompt" || category=="personal-videos") read_profiles(state);
                    remember_change(state,category,"global",std::move(before));
                    return;
                }
                if (category != "appearance" && category != "match" && category != "privacy" && category != "exclude" && category != "sources" && category != "tracking" && category != "scrobbling") return;
                auto scope = req.value("scope", std::string("global"));
                if (scope == "file" && !state.scope_path.empty()) scope = "file:" + state.scope_path;
                else if (scope == "folder" && !state.scope_path.starts_with("stream-"))
                {
                    auto folder = path_utf8(utf8_path(state.scope_path).parent_path());
                    if (folder.empty()) return;
                    scope = "folder:" + folder;
                }
                else if (scope != "global") return;
                auto before = state.store->get(category,scope);
                if (action == "clear")
                {
                    if (category == "privacy") state.hidden_file = true;
                    state.store->clear(category, scope);
                }
                else
                {
                    const auto& values = req.at("values");
                    if (!valid_settings(category, values)) return;
                    auto patch = values;
                    if (category=="match" && patch.contains("id") && !patch.contains("episode") &&
                        state.store->get(category,scope).value("id",0)!=patch.at("id"))
                        patch["episode"] = nullptr;
                    if (category == "privacy" && values.value("mode",std::string("hidden")) != "hidden") patch["block_lookup"] = nullptr;
                    if (category == "appearance")
                    {
                        // Button slots replace the older switch and button list. false restores the defaults.
                        const bool replacing = req.value("replace",false);
                        auto migrate = [replacing](nlohmann::json& level) {
                            if (!level.is_object() || !level.contains("button_slots")) return;
                            // A replaced record is stored as is, so remove keys instead of patching them to null.
                            for (const auto* key : {"button","buttons"})
                                if (replacing) level.erase(key); else level[key] = nullptr;
                            if (level.at("button_slots") == false)
                            {
                                if (replacing) level.erase("button_slots"); else level["button_slots"] = nullptr;
                            }
                        };
                        migrate(patch);
                        for (auto& [key, level] : patch.items()) if (key.ends_with("_layout")) migrate(level);
                    }
                    if (category == "appearance" && req.value("replace",false)) state.store->put(category,scope,patch);
                    else
                    {
                        // A preset chosen for one media layout replaces what that layout had.
                        for (const auto& [key, level] : patch.items())
                            if (category == "appearance" && key.ends_with("_layout") && level.is_object() && level.contains("preset"))
                                state.store->save(category, scope, {{key, nullptr}});
                        state.store->save(category, scope, patch);
                    }
                }
                read_profiles(state);
                remember_change(state,category,scope,std::move(before));
            }
            else return;

            if (old_lookup != lookup_allowed(state)) on_eligibility_changed(state);
            state.force_update = true;
        }
        catch (const std::exception&) { mpv_print(state.mpv, "Could not apply panel request"); }
        return;
    }

    if (msg->args[0] == "toggle"s)
    {
        state.is_enabled = !state.is_enabled.has_value() || !*state.is_enabled;
        if (state.config_received)
            on_eligibility_changed(state);
    }
    else if (msg->args[0] == "on"s)
    {
        state.is_enabled = true;
        if (state.config_received)
            on_eligibility_changed(state);
    }
    else if (msg->args[0] == "off"s)
    {
        state.is_enabled = false;
        if (state.config_received)
            on_eligibility_changed(state);
    }
    else if (msg->args[0] == "application_id"s)
    {
        if (msg->num_args < 2)
        {
            mpv_print(state.mpv, "Not enough args for application_id");
        }
        else
        {
            std::string_view value(msg->args[1]);
            uint64_t id = 0;
            auto [end, error] = std::from_chars(value.data(), value.data() + value.size(), id);
            if (error != std::errc{} || end != value.data() + value.size()) id = 0;
            if (state.application_id != id)
            {
                state.application_id = id;
                if (state.config_received) on_eligibility_changed(state);
            }
        }
    }
    else if (msg->args[0] == "folder_filter_mode"s)
    {
        if (msg->num_args >= 2)
        {
            std::string mode = msg->args[1];
            if (mode != "whitelist" && mode != "blacklist" && mode != "disabled")
            {
                mpv_print(state.mpv, std::format("Warning: invalid folder filter mode '{}', ignoring and preserving '{}'", mode, state.folder_filter_mode));
            }
            else
            {
                state.folder_filter_mode = mode;
                mpv_print(state.mpv, std::format("Folder filter mode: {}", state.folder_filter_mode));
                if (state.config_received)
                    on_eligibility_changed(state);
            }
        }
    }
    else if (msg->args[0] == "folder_list"s)
    {
        if (msg->num_args >= 2)
        {
            state.folder_list = parse_folder_list(msg->args[1]);
            mpv_print(state.mpv, std::format("Folder list: {} entries", state.folder_list.size()));
            if (state.config_received)
                on_eligibility_changed(state);
        }
    }
    else if (msg->args[0] == "pause_timeout"s)
    {
        if (msg->num_args >= 2)
        {
            try
            {
                state.pause_timeout_seconds = std::stoi(msg->args[1]);
                mpv_print(state.mpv, std::format("Pause timeout: {}s", state.pause_timeout_seconds));
            }
            catch (...)
            {
            }
        }
    }
    else if (msg->args[0] == "config_complete"s)
    {
        state.config_received = true;
        mpv_print(state.mpv, "Configuration complete received from bridge");
        on_eligibility_changed(state);
    }

    if (is_enabled_prev.has_value() && state.is_enabled.has_value() && state.is_enabled != is_enabled_prev)
    {
        const auto text = std::format("Rich presence {}", *state.is_enabled ? "enabled" : "disabled");
        // mpv-aura-osd shows messages in its own style. Without it, or if it doesn't take this one, mpv does.
        const char* say[] { "script-message-to", "aura", "say", text.c_str(), "", nullptr };
        if (!state.linked || mpv_command(state.mpv, say) < 0) mpv_show(state.mpv, text);
    }
}

static std::string get_audio_artist(mpv_handle* mpv)
{
    for (const auto* key : {"metadata/by-key/artist", "metadata/by-key/Artist",
        "metadata/by-key/album_artist", "metadata/by-key/albumartist"})
    {
        auto artist = get_mpv_osd_string(mpv,key);
        if (!artist.empty()) return artist;
    }
    return {};
}

static void handle_file_loaded(rich_presence_state& state)
{
    ++state.file_session;
    state.folder_exception.clear();
    state.hidden_file = false;
    state.session_start = chrono::duration_cast<chrono::milliseconds>(chrono::system_clock::now().time_since_epoch()).count();
    state.media_has_audio = false;
    state.media_has_video = false;

    int64_t media_track_count = 0;
    mpv_get_property(state.mpv, "track-list/count", MPV_FORMAT_INT64, &media_track_count);
    for (int64_t i = 0; i < media_track_count; i++)
    {
        std::string media_track_type = get_mpv_string(state.mpv, std::format("track-list/{}/type", i).c_str());
        if (media_track_type == "audio")
            state.media_has_audio = true;

        if (media_track_type == "video")
        {
            int is_image = 0;
            int is_album_art = 0;
            mpv_get_property(state.mpv, std::format("track-list/{}/image", i).c_str(), MPV_FORMAT_FLAG, &is_image);
            mpv_get_property(state.mpv, std::format("track-list/{}/albumart", i).c_str(), MPV_FORMAT_FLAG, &is_album_art);
            if (is_image == 0 && is_album_art == 0)
                state.media_has_video = true;
        }
    }

    std::string media_artist = get_audio_artist(state.mpv);
    std::string media_title = get_mpv_osd_string(state.mpv, "media-title");

    state.album = get_mpv_osd_string(state.mpv, "metadata/by-key/album");
    state.channel = get_mpv_osd_string(state.mpv, "metadata/by-key/uploader");
    state.media_artist = std::move(media_artist);
    state.media_title = std::move(media_title);
    state.track_title = state.media_has_video ? "" : get_mpv_string(state.mpv,"metadata/by-key/title");

    // Get full file path for folder filtering
    state.current_file_path = get_mpv_string(state.mpv, "path");

    const bool remote = state.current_file_path.find("://") != std::string::npos;
    const auto on_disk = remote ? std::string{} : resolve_path(state.current_file_path);
    state.resolved_file_path = remote ? normalize_path(state.current_file_path) : on_disk;
#ifdef _WIN32
    state.resolved_file_path = to_lower(state.resolved_file_path);
#endif
    state.scope_path = remote ? std::format("stream-{:016x}", compute_fnv1a64(state.current_file_path.data(),
        state.current_file_path.size())) : state.resolved_file_path;
    try
    {
        read_profiles(state);
    }
    catch (const std::exception& e)
    {
        // Finish setting up the new file. Sharing waits until a later pass reads the rules.
        mpv_print(state.mpv, std::format("Retrying after an error: {}", e.what()));
        state.store_error = e.what();
        state.store_error_time = chrono::steady_clock::now();
    }
    describe_file(state, on_disk);
    state.asked.reset();
    state.found.reset();

    // Reset pause state and activity tracking for new file
    state.last_reported_pos = -1.0;
    state.last_playback_paused = -1;
    state.last_published_paused = -1;
    state.pause_start_epoch_ms = 0;
    state.pause_start_time = chrono::steady_clock::time_point{};
    state.rpc_hidden_by_timeout = false;
    state.force_update = true;

    // Claim active instance if eligible
    if (is_window_eligible(state))
    {
        if (claim_active_instance(state.instance_id))
        {
            state.last_heartbeat = chrono::steady_clock::now();
            state.was_active_instance = true;
        }
        else
        {
            state.was_active_instance = false;
        }
    }
}

// Discord callbacks

void on_discord_log(Discord_String msg, Discord_LoggingSeverity severity, void* payload)
{
    auto& state = *(rich_presence_state*)payload;

    auto severity_str = ""s;
    switch (severity)
    {
    case Discord_LoggingSeverity_Verbose:
        severity_str = "Verbose";
        break;
    case Discord_LoggingSeverity_Info:
        severity_str = "Info";
        break;
    case Discord_LoggingSeverity_Warning:
        severity_str = "Warning";
        break;
    case Discord_LoggingSeverity_Error:
        severity_str = "Error";
        break;
    case Discord_LoggingSeverity_None:
        severity_str = "None";
        break;
    default:
        severity_str = "unknown";
        break;
    }

    auto msg_view = std::string { reinterpret_cast<const char*>(msg.ptr), msg.size };
    state.discord_api->Discord_Free(msg.ptr);
    mpv_print(state.mpv, std::format("[{}] {}", severity_str, msg_view));
}

struct presence_request
{
    rich_presence_state& state;
    uint64_t generation;
};

void on_discord_update_rich_presence(Discord_ClientResult* result, void* payload)
{
    const auto& request = *static_cast<presence_request*>(payload);
    auto& state = request.state;

    const auto success = state.discord_api->Discord_ClientResult_Successful(result);
    const auto code = success ? 0 : state.discord_api->Discord_ClientResult_ErrorCode(result);
    state.discord_api->Discord_ClientResult_Drop(result);
    if (request.generation!=state.publish_generation) return;
    state.publish_pending = false;
    if (!state.presence_wanted) return;
    if (success)
    {
        state.last_sdk = "Published";
        state.last_published_ms = chrono::duration_cast<chrono::milliseconds>(
            chrono::system_clock::now().time_since_epoch()).count();
        state.is_rpc_visible = true;
        state.retry_backoff_ms = 0;
        state.needs_retry = false;
        return;
    }

    state.last_sdk = std::format("Error {}", code);
    mpv_print(state.mpv, std::format("Rich presence error: {}", code));
    state.last_error_time = chrono::steady_clock::now();
    state.retry_backoff_ms = (state.retry_backoff_ms == 0) ? 1000 : (std::min)(state.retry_backoff_ms * 2, 16000);
    state.needs_retry = true;
}

// Main plugin entry

auto mpv_open_cplugin_impl(mpv_handle* ctx) -> int
{
    auto state = rich_presence_state {};
    state.mpv = ctx;
    state.instance_id = generate_instance_id();

    const auto user_agent = "mpv-rich-presence/" MPVRP_VERSION " (https://github.com/Sirye8/mpv-rich-presence)";
    state.images = std::make_shared<image_loader>([=] { return make_transport(user_agent); },
        [ctx](const image_loader::request& image, bool ready, const std::string& colour)
        {
            const char* command[] = {"script-message-to", image.sender.c_str(), "panel-image", image.url.c_str(), image.file.c_str(), ready ? "yes" : "no", colour.c_str(), nullptr};
            mpv_command_async(ctx, 0, command);
        });
    state.lookup = std::make_shared<lookup_worker>(
        make_transport(user_agent),
        [&state](const std::string& file)
        {
#ifdef _WIN32
            const auto bundled = state.database_path.parent_path() / "runtime" / "fpcalc.exe";
#else
            const auto bundled = state.database_path.parent_path() / "runtime" / "fpcalc";
#endif
            std::error_code missing;
            return run_program(state.mpv, {fs::is_regular_file(bundled, missing) ? path_utf8(bundled) : "fpcalc", "-json", "-length", "120", file});
        });

    // Initialization
    mpv_print(state.mpv, "Pinging mpv_rich_presence for config data...");
    auto ping_args = std::array<const char*, 4> { "script-message-to", "mpv_rich_presence", "ping", nullptr };
    mpv_command(state.mpv, ping_args.data());

    std::atomic<bool> is_ready = false;


    mpv_print(state.mpv, "Initializing Discord Social SDK...");
    auto discord_init = std::jthread { [&state, &is_ready]() {
        try
        {
            auto embedded_fs = cmrc::mpvrp::get_filesystem();
            auto filename = (*embedded_fs.iterate_directory(DISCORD_SDK_DIR).begin()).filename();
            auto embedded_sdk = embedded_fs.open(std::format("{}/{}", DISCORD_SDK_DIR, filename));

            uint64_t sdk_hash = compute_fnv1a64(embedded_sdk.begin(), embedded_sdk.size());
            auto private_dir = get_default_lock_directory();
            if (private_dir.empty()) throw std::runtime_error("No private runtime directory available");
            auto target_dir = private_dir / std::format("sdk_{:016x}", sdk_hash);
            std::error_code ec;
            fs::create_directories(target_dir, ec);

            auto temp_sdk_path = target_dir / filename;
            auto matches_embedded = [&]() {
                if (fs::file_size(temp_sdk_path, ec) != embedded_sdk.size() || ec) return false;
                std::ifstream input(temp_sdk_path, std::ios::binary);
                std::array<char, 16384> buffer;
                size_t offset = 0;
                while (input && offset < embedded_sdk.size())
                {
                    auto count = (std::min)(buffer.size(), embedded_sdk.size()-offset);
                    if (!input.read(buffer.data(), count) ||
                        !std::equal(buffer.begin(),buffer.begin()+count,embedded_sdk.begin()+offset)) return false;
                    offset += count;
                }
                return offset == embedded_sdk.size();
            };

            if (!matches_embedded())
            {
                auto tmp_file = target_dir / std::format("{}.tmp.{}", filename, state.instance_id);
                try
                {
                    std::ofstream temp_sdk;
                    temp_sdk.exceptions(std::ios::failbit | std::ios::badbit);
                    temp_sdk.open(tmp_file, std::ios_base::binary | std::ios_base::trunc);
                    temp_sdk.write(embedded_sdk.begin(), embedded_sdk.size());
                    temp_sdk.flush();
                    temp_sdk.close();

                    fs::rename(tmp_file, temp_sdk_path, ec);
                    if (ec)
                    {
                        if (!matches_embedded())
                        {
                            mpv_print(state.mpv, std::format("Failed to write Discord SDK: {}", ec.message()));
                            fs::remove(tmp_file, ec);
                            return;
                        }
                        fs::remove(tmp_file, ec);
                    }
                }
                catch (const std::exception& e)
                {
                    fs::remove(tmp_file, ec);
                    mpv_print(state.mpv, std::format("Failed to write Discord SDK: {}", e.what()));
                    return;
                }
            }

            // The native path keeps every character. path::string() converts to the ANSI code page and
            // throws for a temp folder it can't represent, such as one under a Japanese user name.
            auto sdk = dll::shared_library { dll::fs::path(fs::absolute(temp_sdk_path).native()) };
            state.discord_api = std::make_shared<discord_api_importer>(sdk);

            state.discord = std::make_unique<discord_client>(state.discord_api);
            state.discord_api->Discord_Client_AddLogCallback(&state.discord->get(), on_discord_log, nullptr, &state, Discord_LoggingSeverity_Warning);

            is_ready = true;
        }
        catch (const std::exception& e)
        {
            mpv_print(state.mpv, std::format("Discord SDK initialization failed: {}", e.what()));
        }
        catch (...)
        {
            mpv_print(state.mpv, "Discord SDK initialization failed with unknown error");
        }
    } };

    // Observe properties
    mpv_observe_property(state.mpv, 1, "metadata", MPV_FORMAT_NONE);
    mpv_observe_property(state.mpv, 1, "media-title", MPV_FORMAT_NONE);
    mpv_observe_property(state.mpv, 2, "user-data/mpv-aura-osd/link", MPV_FORMAT_NODE);
    mpv_observe_property(state.mpv, 3, "user-data/mpv-aura-osd/private", MPV_FORMAT_NODE);
    set_mpv_native(state.mpv, "user-data/mpv-rich-presence/link", {{"version", 1}});
    set_mpv_native(state.mpv, "user-data/mpv-rich-presence/boxes", nlohmann::json::array());
    mpv_observe_property(state.mpv, 0, "pause", MPV_FORMAT_FLAG);
    mpv_observe_property(state.mpv, 0, "seeking", MPV_FORMAT_FLAG);
    mpv_observe_property(state.mpv, 0, "speed", MPV_FORMAT_DOUBLE);
    mpv_observe_property(state.mpv, 0, "paused-for-cache", MPV_FORMAT_FLAG);

    auto hide_rich_presence = [&]() {
        const bool was_wanted = std::exchange(state.presence_wanted,false);
        if ((state.is_rpc_visible || (was_wanted && state.publish_pending)) && is_ready)
        {
            state.discord_api->Discord_Client_ClearRichPresence(&state.discord->get());
            state.is_rpc_visible = false;
            state.last_sdk = "Cleared";
        }
        if (was_wanted)
        {
            state.publish_pending = false;
            state.needs_retry = false;
            ++state.publish_generation;
        }
    };

    auto next_sample = chrono::steady_clock::time_point{};
    auto next_ask_check = chrono::steady_clock::time_point{};
    bool service_started = false;
    bool observed = false;
    std::string observed_title, observed_track_title, observed_artist, observed_album;
    nlohmann::json written_song = nlohmann::json::object();
    uint64_t observed_session = UINT64_MAX;
    bool last_allowed = false;
    bool last_sample_active = false, last_watch_episode = false, last_scrobble = false;
    uint64_t last_eof_session = UINT64_MAX;
    const auto record_watch_eof = [&] {
        if (!state.store || !lookup_allowed(state) || last_eof_session==state.file_session) return;
        auto player=state.store->get("player",state.instance_id);
        const auto total=player.value("total",0);
        if (player.value("session",UINT64_MAX)!=state.file_session || !player.value("watch",false) ||
            !player.value("watch_episode",false) || total<=0 || player.value("media",0)<=0 ||
            player.value("episode",std::string{})!=std::to_string(total)) return;
        const auto account=state.store->tracking_account();
        if (!account.contains("generation") || account.value("expired",false)) return;
        const auto duration=player.value("duration",0.0);
        if (duration<=0) return;
        const auto now=chrono::duration<double>(chrono::system_clock::now().time_since_epoch()).count();
        state.store->put("watch-eof",state.instance_id,{{"account",account.at("generation")},
            {"media",player.at("media")},{"total",total},{"time",now},{"duration",duration},{"speed",player.value("speed",1.0)},
            {"session",state.file_session},{"resume",player.at("tracking").value("resume",true)},
            {"threshold",player.at("tracking").value("threshold",15)}});
        last_eof_session=state.file_session;
    };
    std::string last_sample_episode;
    int last_sample_id = -1;
    double last_sample_speed = 1;
    uint64_t sampled_seek = 0;
    uint64_t last_seek = 0;
    // Records other windows or the helper write are read again only after the database changes,
    // or once a second for time-based values such as pin expiry.
    int seen_data_version = -1;
    chrono::steady_clock::time_point next_data_read{}, next_lease_check{};
    bool list_account = false, lastfm_account = false;
    nlohmann::json pin_cache = nlohmann::json::object(),
        lastfm_track_cache = nlohmann::json::object();
    std::string anilist_user_cache, lastfm_user_cache, mal_user_cache;
    // Main event loop

    while (true)
    {
        // A locked or failing database ends only this pass. The next pass retries.
        try
        {
        const auto wait = state.publish_pending ? 20ms : SLEEP_DURATION;
        auto* event = mpv_wait_event(state.mpv, wait.count() * 1e-3);
        bool should_shutdown = false;
        while (event && event->event_id != MPV_EVENT_NONE)
        {
            if (event->event_id == MPV_EVENT_SHUTDOWN)
            {
                should_shutdown = true;
                break;
            }

            if (event->event_id == MPV_EVENT_PROPERTY_CHANGE)
            {
                const auto* change = static_cast<mpv_event_property*>(event->data);
                if (change && change->name)
                {
                    std::string_view name(change->name);
                    if (event->reply_userdata == 2) state.linked = change->format == MPV_FORMAT_NODE && static_cast<mpv_node*>(change->data)->format == MPV_FORMAT_NODE_MAP;
                    if (event->reply_userdata == 3)
                    {
                        const bool could_look = lookup_allowed(state), was = private_elsewhere(state);
                        state.private_path = change->format == MPV_FORMAT_NODE ? private_path(*static_cast<mpv_node*>(change->data)) : std::string{};
                        if (private_elsewhere(state) && !was) stop_services(state);
                        if (could_look != lookup_allowed(state)) on_eligibility_changed(state);
                        state.force_update = true;
                    }
                    if (name=="speed" || name=="pause" || name=="paused-for-cache" || name=="seeking") ++last_seek;
                }
            }
            if (event->event_id == MPV_EVENT_SEEK || event->event_id == MPV_EVENT_PLAYBACK_RESTART) ++last_seek;
            if (event->event_id == MPV_EVENT_PROPERTY_CHANGE && event->reply_userdata == 1 && !state.current_file_path.empty())
            {
                auto title = get_mpv_osd_string(state.mpv, "media-title");
                auto artist = get_audio_artist(state.mpv);
                auto album = get_mpv_osd_string(state.mpv,"metadata/by-key/album");
                auto track_title = state.media_has_video ? "" : get_mpv_string(state.mpv,"metadata/by-key/title");
                auto channel = get_mpv_osd_string(state.mpv,"metadata/by-key/uploader");
                if (title != state.media_title || track_title != state.track_title ||
                    artist != state.media_artist || album != state.album || channel != state.channel)
                {
                    state.media_title = title;
                    state.track_title = std::move(track_title);
                    state.media_artist = artist;
                    state.album = album;
                    state.channel = std::move(channel);
                    state.force_update = true;
                    describe_file(state, state.media ? std::string(state.media->disk) : std::string{});
                }
            }
            if (event->event_id == MPV_EVENT_CLIENT_MESSAGE)
            {
                handle_client_message(state, (mpv_event_client_message*)event->data);
            }
            else if (event->event_id == MPV_EVENT_FILE_LOADED)
            {
                handle_file_loaded(state);
            }
            else if (event->event_id == MPV_EVENT_END_FILE)
            {
                const auto* end=static_cast<const mpv_event_end_file*>(event->data);
                if (end && end->reason==MPV_END_FILE_REASON_EOF) record_watch_eof();
                publish_ask_offer(state, {});
                ++state.file_session;
                state.folder_exception.clear();
                state.media_has_audio = false;
                state.media_has_video = false;
                state.media_title.clear();
                state.track_title.clear();
                state.media_artist.clear();
                state.current_file_path.clear();
                state.resolved_file_path.clear();
                state.scope_path.clear();
                state.media.reset();
                if (!state.pick.id.empty()) tell_panel(state, "pick-offer", nlohmann::json::object());
                state.pick.id.clear();
                state.pick.closed = state.pick.manual = state.pick.judged = state.pick.holding = false;
                hide_rich_presence();
            }

            event = mpv_wait_event(state.mpv, 0);
        }

        if (should_shutdown)
            break;

        auto now_steady = chrono::steady_clock::now();

        // Playback state inspection across all instances
        double media_time_pos_s = 0.0;
        double media_time_left_s = 0.0;
        int is_media_paused = 0;
        int is_seeking = 0;
        int is_caching = 0, eof_reached = 0;
        double current_speed = 1.0;
        double playtime_left_s = 0.0;

        mpv_get_property(state.mpv, "seeking", MPV_FORMAT_FLAG, &is_seeking);
        mpv_get_property(state.mpv, "time-pos/full", MPV_FORMAT_DOUBLE, &media_time_pos_s);
        mpv_get_property(state.mpv, "time-remaining/full", MPV_FORMAT_DOUBLE, &media_time_left_s);
        mpv_get_property(state.mpv, "pause", MPV_FORMAT_FLAG, &is_media_paused);
        mpv_get_property(state.mpv, "paused-for-cache", MPV_FORMAT_FLAG, &is_caching);
        if (state.store && last_watch_episode && last_eof_session!=state.file_session)
        {
            mpv_get_property(state.mpv,"eof-reached",MPV_FORMAT_FLAG,&eof_reached);
            if (eof_reached) record_watch_eof();
        }

        if (mpv_get_property(state.mpv, "speed", MPV_FORMAT_DOUBLE, &current_speed) < 0 || current_speed <= 0.01)
            current_speed = 1.0;

        if (mpv_get_property(state.mpv, "playtime-remaining", MPV_FORMAT_DOUBLE, &playtime_left_s) < 0 || playtime_left_s <= 0.0)
        {
            if (media_time_left_s > 0.0)
                playtime_left_s = media_time_left_s / current_speed;
            else
                playtime_left_s = 0.0;
        }

        playback media;
        media.video = state.media_has_video;
        media.paused = is_media_paused;
        media.buffering = is_caching;
        media.artist = state.media_artist;
        media.album = state.album;
        media.channel = state.channel;
        media.title = state.media_title;
        media.position = media_time_pos_s;
        media.remaining = media_time_left_s;
        media.speed = current_speed;
        media.playtime_left = playtime_left_s;
        media.now = chrono::duration_cast<chrono::milliseconds>(chrono::system_clock::now().time_since_epoch()).count();
        media.session_start = state.session_start;
        if (update_lookup(state)) state.force_update = true;
        update_pick(state);
        tell_link(state);
        const auto found = state.found;         // kept for the whole pass
        const auto* result = found ? &found->result : nullptr;
        const auto* anime = result && result->anime ? result : nullptr;
        const bool watch_episode = anime && anime->watch;
        const int total = anime ? anime->anime->episodes.value_or(0) : 0;
        const auto episode_review = result ? result->review : std::string{};
        if (anime)
        {
            const auto& entry = *anime->anime;
            media.anime = true;
            media.anime_title = title_of(entry);
            media.english = entry.english;
            media.romaji = entry.romaji;
            media.native = entry.native;
            media.episode = anime->episode;
            media.episode_label = anime->episode_label;
            media.raw_episode = anime->raw_episode;
            // "Episode 172/24" would be wrong, so a number the entry doesn't have stands alone.
            const auto episode = ::tracked_episode(*anime);
            media.total = !episode.empty() && episode.size() < 6 && std::stoi(episode) <= total ? total : 0;
            media.group = anime->group;
            media.cover = entry.cover;
            media.anilist_id = entry.id;
            media.mal_id = entry.mal;
        }
        else media.provider = !state.provider.empty() ? state.provider : result ? result->hit : nlohmann::json::object();
        if (const auto source = text(state.sources, "source"); !media.video && !state.scope_path.starts_with("stream-") &&
            (source == "auto" || source == "musicbrainz" || source == "acoustid"))
            media.track_title = state.track_title;

        // Track playback transitions independently of ownership or publishing
        bool transitioned_to_playing = (state.last_playback_paused == 1 && is_media_paused == 0);
        bool transitioned_to_paused = (state.last_playback_paused != 1 && is_media_paused == 1);
        bool buffering_changed = (is_caching != state.last_caching_state);

        state.last_playback_paused = is_media_paused;
        state.last_caching_state = is_caching;
        if (buffering_changed)
            state.force_update = true;

        if (transitioned_to_paused || (is_media_paused == 1 && state.pause_start_epoch_ms == 0))
        {
            state.pause_start_time = now_steady;
            state.pause_start_epoch_ms = chrono::duration_cast<chrono::milliseconds>(
                chrono::system_clock::now().time_since_epoch()).count();
        }

        media.pause_start = state.pause_start_epoch_ms;

        // A store that failed to open at startup, for example while another window was creating it.
        if (state.store_failed && !state.store && !state.store_setup.empty() && now_steady >= state.store_retry)
        {
            state.store_retry = now_steady + 2s;
            connect_store(state);
            mpv_print(state.mpv, "Saved data is available again.");
        }
        const int data_version = state.store ? state.store->version() : 0;
        if (state.store && (data_version != seen_data_version || now_steady >= next_data_read))
        {
            seen_data_version = data_version;
            next_data_read = now_steady + 1s;
            pin_cache = state.store->get("pin","current");
            lastfm_track_cache = state.lastfm_fields ? state.store->get("lastfm-track", state.instance_id) : nlohmann::json::object();
            anilist_user_cache = state.store->get("account","current").value("name",std::string{});
            list_account = state.store->tracking_account().contains("generation");
            lastfm_user_cache = state.store->get("lastfm-account","current").value("name",std::string{});
            lastfm_account = !lastfm_user_cache.empty();
            mal_user_cache = state.store->get("mal-account","current").value("name",std::string{});
        }
        media.anilist_user = anilist_user_cache;
        media.lastfm_user = lastfm_user_cache;
        media.mal_user = mal_user_cache;
        if (state.store)
        {
            const auto& pin = pin_cache;
            const auto owner = pin.value("owner",std::string{});
            const auto expires = pin.value("expires",uint64_t{});
            state.pinned_elsewhere = !owner.empty() && owner != state.instance_id && expires > media.now;
            state.pinned_here = owner == state.instance_id && expires > media.now;
            const auto timeout = pause_timeout_seconds(media, state.appearance, state.pause_timeout_seconds);
            const bool timed_out = is_media_paused==1 && timeout>0 &&
                now_steady-state.pause_start_time>=chrono::seconds(timeout);
            if (state.pinned_here && state.yield_idle_pin &&
                (!is_window_eligible(state) || timed_out))
            {
                hide_rich_presence();
                release_active_instance(state.instance_id);
                state.store->release_pin(state.instance_id);
                state.pinned_here = false;
                pin_cache = nlohmann::json::object();
            }
            else if (state.pinned_here && expires < media.now + 4000)
            {
                state.store->renew_pin(state.instance_id,media.now+6000);
                pin_cache["expires"] = media.now+6000;
            }
        }

        // Handover on resume: unpausing an eligible instance claims ownership immediately
        bool eligible = is_window_eligible(state);
        if (eligible && transitioned_to_playing)
        {
            if (claim_active_instance(state.instance_id))
            {
                state.last_heartbeat = now_steady;
                state.was_active_instance = true;
                state.force_update = true;
                state.rpc_hidden_by_timeout = false;
            }
            else
            {
                state.was_active_instance = false;
            }
        }

        // Track ownership transitions
        bool currently_active = state.was_active_instance;
        if (now_steady >= next_lease_check)
        {
            // Reading the shared lease file takes a system mutex and several file operations.
            currently_active = is_active_instance(state.instance_id);
            next_lease_check = now_steady + 1s;
        }
        if (currently_active && !state.was_active_instance)
        {
            // Regained active ownership: force an immediate update and lease renewal
            state.force_update = true;
            state.last_heartbeat = chrono::steady_clock::time_point{};
        }
        state.was_active_instance = currently_active;

        if (state.store && state.store_version != data_version)
        {
            auto response = state.store->get("response",state.instance_id);
            auto message = response.value("notice",std::string{});
            if (!message.empty() && message != state.last_notice)
            {
                state.last_notice = message;
                const auto page = response.value("notice_page",std::string{});
                const auto context = response.find("context");
                if ((context == response.end() || context->is_null() || *context == state.file_session)
                    && (!page.empty() || local_permission(state)))
                {
                    const auto notice = response.value("message",std::string{});
                    const char* args[] = {"script-message-to","mpv_rich_presence","notice",notice.c_str(),page.c_str(),nullptr};
                    mpv_command(state.mpv,args);
                }
            }
            state.store_version = data_version;
            // Progress writes from the helper change the database every second. Settings are
            // read again only when the revision kept by the database triggers moves.
            if (state.store->settings_revision() != state.settings_revision)
            {
                auto old = state.correction;
                auto old_appearance = state.appearance;
                auto old_privacy = state.privacy;
                bool old_block = state.hard_block;
                auto old_provider = state.provider;
                auto old_sources = state.sources;
                auto old_filter = state.folder_filter;
                bool was_allowed = lookup_allowed(state);
                read_profiles(state);
                if (old_filter != state.folder_filter)
                {
                    state.folder_exception.clear();
                    state.folder_session_exception = false;
                }
                if (was_allowed != lookup_allowed(state)) on_eligibility_changed(state);
                if (old_block != state.hard_block || old_appearance != state.appearance || old_privacy != state.privacy || old != state.correction || old_provider != state.provider || old_sources != state.sources)
                {
                    state.force_update = true;
                    continue;
                }
            }
        }
        const bool watch = lookup_allowed(state) && state.tracking.value("mode", std::string("off")) != "off";
        bool allowed = lookup_allowed(state);
        // The helper scrobbles a recognized song by its proper name.
        if (state.store)
        {
            auto song = result && text(result->hit, "kind") == "recording" ?
                nlohmann::json{{"session", state.file_session}, {"hit", result->hit}} : nlohmann::json::object();
            if (song != written_song)
            {
                if (song.empty()) state.store->clear("auto", state.instance_id);
                else state.store->put("auto", state.instance_id, song);
                written_song = std::move(song);
            }
        }
        const int tracked_media = media.anilist_id;
        const auto tracked_episode = anime ? ::tracked_episode(*anime) : std::string{};
        // Last.fm counts real listening for eligible files. Private sessions, exclusions and
        // folder filters block it, and hidden sharing blocks it unless the user allows it.
        const bool scrobble = local_permission(state) && state.scrobbling.value("enabled", false)
            && (!media.video || state.scrobbling.value("videos", false))
            && ((state.is_enabled.value_or(false) && state.application_id && !sharing_hidden(state))
                || state.scrobbling.value("while_hidden", false));
        state.scrobble_allowed = scrobble;
        const bool sampling = watch || scrobble;
        if (state.lastfm_fields && state.store)
        {
            const auto& info = lastfm_track_cache;
            const bool current = info.value("session", uint64_t{}) == state.file_session;
            media.plays = current ? info.value("plays", std::string{}) : "";
            media.loved = current && info.value("loved", false) ? "Loved" : "";
        }
        const bool advancing = sampling && !media.paused && !media.buffering && !is_seeking;
        // While paused, buffering or seeking nothing is credited, so the once-a-second sample is
        // written only while playback advances. Pause, seek and other changes still write at once.
        if (state.store && ((sampling && advancing && now_steady >= next_sample) || observed_session != state.file_session || last_scrobble != scrobble
            || (scrobble && (observed_title != media.title || observed_track_title != media.track_title ||
                observed_artist != media.artist || observed_album != media.album))
            || last_allowed != allowed || observed != watch || last_sample_id != tracked_media
            || last_sample_episode != tracked_episode || last_watch_episode != watch_episode
            || (sampling && (advancing != last_sample_active || sampled_seek != last_seek || last_sample_speed != media.speed))))
        {
            next_sample = now_steady + chrono::seconds(1);
            auto seconds = chrono::duration<double>(now_steady.time_since_epoch()).count();
            nlohmann::json sample = {{"session",state.file_session},{"media",tracked_media},
                {"episode",tracked_episode},{"hold",state.pick.holding},
                {"watch_episode",watch_episode},{"total",total},{"pos",media.position},{"seek",last_seek},
                {"scope_path",state.scope_path},{"path",allowed ? state.scope_path : ""},{"speed",media.speed},{"active",advancing},
                {"allowed",allowed},{"watch",watch},{"tracking",state.tracking},{"time",seconds},{"wall",media.now},
                {"match_title",media.anime_title},{"mal",media.mal_id}};
            sample["scrobble"] = scrobble;
            sample["scrobbling"] = state.scrobbling;
            sample["lastfm_info"] = state.lastfm_fields;
            if (watch_episode || scrobble)
            {
                double duration_s=0;
                mpv_get_property(state.mpv,"duration",MPV_FORMAT_DOUBLE,&duration_s);
                sample["duration"]=duration_s;
            }
            if (scrobble)
            {
                sample["title"] = media.title;
                sample["artist"] = media.artist;
                sample["album"] = media.album;
                sample["video"] = media.video;
                if (!media.video) sample["track_title"] = media.track_title;
            }
            state.store->put("player",state.instance_id,sample);
            observed_title = media.title;
            observed_track_title = media.track_title;
            observed_artist = media.artist;
            observed_album = media.album;
            sampled_seek = last_seek;
            last_sample_speed = media.speed;
            last_sample_id = tracked_media;
            last_sample_active = advancing;
            last_scrobble = scrobble;
            last_sample_episode = tracked_episode;
            last_watch_episode = watch_episode;
            observed_session = state.file_session;
            last_allowed = allowed;
            observed = watch;
            // Only accounts need the helper. Recognition does not.
            if (!service_started && ((watch && list_account) || (scrobble && lastfm_account)))
            {
                const char* args[] = {"script-message-to","mpv_rich_presence","start-service",state.instance_id.c_str(),nullptr};
                mpv_command(state.mpv,args);
                service_started = true;
            }
        }
        if (now_steady >= next_ask_check && (watch_episode || !episode_review.empty() || !state.ask_offer.empty()))
        {
            // Each check reads four rows from the shared store; once a second is quick enough for a prompt.
            next_ask_check = now_steady + chrono::seconds(1);
            publish_ask_offer(state, current_ask_proposal(state));
        }
        auto options = state.appearance;
        if (state.privacy.value("mode", std::string("full")) == "generic") options = {{"preset", "private"}};
        if (!state.snapshot_request.empty())
        {
            auto account = state.store ? state.store->tracking_account() : nlohmann::json::object();
            auto episode_watch = nlohmann::json::object();
            const auto viewer = profile_store::viewer_key(account);
            if (state.store && state.panel_page=="AniList" && allowed && !viewer.empty() && watch_episode)
            {
                const auto record = state.store->episode_watch(viewer,media.anilist_id,tracked_episode);
                // The window that counts watch time can differ from the one publishing to Discord.
                const auto owner = record.value("owner",std::string{});
                const bool recent = media.now - record.value("last_watched",0.0) < 10000;
                const std::string counting = owner.empty() || !recent ? "none" : owner == state.instance_id ? "this" : "other";
                if (state.tracking.value("resume",true) ||
                    (record.value("owner",std::string{})==state.instance_id &&
                    record.value("session",uint64_t{})==state.file_session))
                {
                    episode_watch = {{"elapsed",record.value("elapsed",0.0)},
                        {"coverage",record.value("coverage",0.0)},
                        {"first_watched",record.value("first_watched",0.0)}, {"last_watched",record.value("last_watched",0.0)}};
                }
                episode_watch["counting"] = counting;
            }
            auto service = state.store ? state.store->get("response",state.instance_id) : nlohmann::json::object();
            service["search"] = state.lookup->searched();
            const auto card = format_activity(media, options);
            note_card_image(state, card);
            auto snapshot = nlohmann::json{
                {"session", state.file_session}, {"instance", state.instance_id}, {"allowed", lookup_allowed(state)},
                {"configured", state.config_received}, {"owner", eligible && currently_active},{"pinned",state.pinned_here},{"pinned_elsewhere",state.pinned_elsewhere}, {"sdk", state.last_sdk},
                {"last_published",state.last_published_ms},
                {"yield_idle_pin",state.yield_idle_pin},
                {"match", media.anilist_id}, {"episode", tracked_episode}, {"film", anime && anime->film}, {"total", total}, {"title", media.anime_title},
                {"appearance", state.appearance}, {"privacy", state.privacy}, {"tracking", state.tracking},
                {"save_scopes",state.store ? state.store->get("save-scopes","global") : nlohmann::json::object()},
                {"watch_retention",state.store ? state.store->get("watch-retention","global") : nlohmann::json::object()},
                {"anilist_updates",state.store ? state.store->get("anilist-updates","global") : nlohmann::json::object()},
                {"step_progress",state.store ? state.store->get("step-progress",state.instance_id) : nlohmann::json::object()},
                {"private", state.private_session}, {"private_elsewhere", private_elsewhere(state)}, {"hidden_file", state.hidden_file}, {"correction", state.correction},
                {"hidden_until_exit",state.hidden_until_exit},{"track_allowed",watch},{"version",MPVRP_VERSION},
                {"hidden_seconds",std::max<int64_t>(0,chrono::duration_cast<chrono::seconds>(
                    state.hide_until-chrono::steady_clock::now()).count())},{"appearance_scope",state.appearance_scope},
                {"match_scope",state.match_scope},{"source_scope",state.source_scope},
                {"has_file", !state.scope_path.empty()},
                {"has_local_folder", !state.scope_path.empty() && !state.scope_path.starts_with("stream-") &&
                    !utf8_path(state.scope_path).parent_path().empty()},
                {"folder_filter", {
                    {"mode",state.folder_filter.value("mode",state.folder_filter_mode)},
                    {"folders",state.folder_filter.contains("folders") ? state.panel_folders : state.folder_list},
                    {"inherited",state.folder_filter.empty()},
                    {"passes",passes_configured_folders(state)},
                    {"current",state.scope_path.empty() || state.scope_path.starts_with("stream-") ? "" :
                        path_utf8(utf8_path(state.scope_path).parent_path())},
                    {"exception",state.folder_session_exception ? "window" : folder_exception_active(state) ? "file" : "off"}
                }},
                {"service",std::move(service)},
                {"account",std::move(account)},
                {"anilist",state.store ? state.store->get("account","current") : nlohmann::json::object()},{"watch_episode",watch_episode},
                {"episode_review",episode_review},
                {"hosted",state.store && state.panel_page=="Diagnostics" ? state.store->get("service-status","global") : nlohmann::json::object()},
                {"metadata_origin",result ? result->origin : nlohmann::json::object()},
                {"recognition_status", recognition_status(state, allowed)},
                {"why", state.panel_page=="Match evidence" && result ? nlohmann::json{{"reason",result->why},{"doubt",result->doubt},
                    {"chosen",!result->chosen_by.empty()},{"candidates",result->candidates}} : nlohmann::json::object()},
                {"episode_watch",std::move(episode_watch)},{"recognition_options",state.recognition_options},
                {"prompt_options",state.prompt_options},{"personal_options",state.personal_options},
                {"fingerprint_available",result && result->fingerprint_available},
                {"panel_position",state.store ? state.store->get("panel","global").value("position",std::string{}) : ""},
                {"panel_theme",state.store ? state.store->get("panel-theme","global") : nlohmann::json::object()},
                {"panel_options",state.store ? state.store->get("panel-options","global") : nlohmann::json::object()},
                {"system",system_look()},
                {"pending",state.store && (state.panel_page=="AniList" || state.panel_page=="Pending updates" ||
                    state.panel_page=="Now playing" || state.panel_page=="Menu") ?
                    state.store->pending() : nlohmann::json::array()},
                {"sources",state.sources},{"provider",media.anime ? "anilist" :
                    media.provider.value("provider",std::string(media.track_title.empty() ? "local" : "local tags"))},
                {"hard_block",state.hard_block},
                {"scrobbling",state.scrobbling},{"scrobble_allowed",state.scrobble_allowed},
                {"lastfm",state.store && (state.panel_page=="Last.fm" || state.panel_page=="Now playing" || state.panel_page=="Menu" || state.panel_page=="Recent scrobbles")
                    ? nlohmann::json{{"account",state.store->get("lastfm-account","current")},
                        {"listen",state.store->get("listen",state.instance_id)},
                        {"track",state.store->get("lastfm-track",state.instance_id)},
                        {"history",state.store->get("lastfm-history","global")},
                        {"status",state.store->get("lastfm-status","global")},
                        {"queued",state.store->record_counts().value("lastfm-queue",0)}}
                    : nlohmann::json{{"account",state.store ? state.store->get("lastfm-account","current") : nlohmann::json::object()}}},
                {"mal",nlohmann::json{{"account",state.store ? state.store->get("mal-account","current") : nlohmann::json::object()},
                    {"queued",state.store && (state.panel_page=="AniList" || state.panel_page=="Accounts") ? state.store->record_counts().value("mal-queue",0) : 0}}},
                {"record_counts",state.store && (state.panel_page.starts_with("Saved ") || !state.panel_records.empty()) ?
                    state.store->record_counts() : nlohmann::json::object()},
                {"records",state.store && !state.panel_records.empty() ? state.store->records(state.panel_records) : nlohmann::json::array()},
                {"reason", discord_status(state, currently_active, is_ready)},
                {"card", card}, {"nonce", state.snapshot_request}
            }.dump(-1, ' ', false, nlohmann::json::error_handler_t::replace);
            const char* args[] = {"script-message-to", "mpv_rich_presence", "snapshot", snapshot.c_str(), nullptr};
            mpv_command(state.mpv, args);
            state.snapshot_request.clear();
        }

        if (!is_ready)
            continue;

        state.discord_api->Discord_RunCallbacks();

        if (state.discord_api->Discord_Client_GetApplicationId(&state.discord->get()) != state.application_id)
            state.discord_api->Discord_Client_SetApplicationId(&state.discord->get(), state.application_id);


        if (!eligible || !currently_active)
        {
            hide_rich_presence();
            continue;
        }

        // Heartbeat renewal or lease acquisition
        if (now_steady - state.last_heartbeat >= chrono::seconds(2))
        {
            if (acquire_or_renew_active_instance(state.instance_id))
            {
                state.last_heartbeat = now_steady;
            }
            else
            {
                state.was_active_instance = false;
                hide_rich_presence();
                continue;
            }
        }

        // Skip update during seek
        if (is_seeking == 1)
            continue;

        // Pause timeout handling
        if (is_media_paused == 1)
        {
            const auto timeout = pause_timeout_seconds(media, state.appearance, state.pause_timeout_seconds);
            if (timeout > 0)
            {
                auto pause_elapsed = now_steady - state.pause_start_time;
                if (pause_elapsed >= chrono::seconds(timeout))
                {
                    state.rpc_hidden_by_timeout = true;
                    hide_rich_presence();
                    continue;
                }
            }
        }
        else
        {
            state.rpc_hidden_by_timeout = false;
        }

        // Scheduled retry check on previous error
        bool retry_ready = false;
        if (state.needs_retry)
        {
            if (now_steady - state.last_error_time >= chrono::milliseconds(state.retry_backoff_ms))
                retry_ready = true;
            else
                continue;
        }

        // Update detection
        bool pause_changed = (is_media_paused != state.last_published_paused);
        bool buffering_update = buffering_changed;

        bool seek_detected = false;
        if (state.last_reported_pos >= 0.0)
        {
            if (is_media_paused == 0 && is_caching == 0)
            {
                auto elapsed_s = chrono::duration_cast<chrono::milliseconds>(now_steady - state.last_activity_update).count() * 1e-3;
                double expected_pos = state.last_reported_pos + (elapsed_s * current_speed);
                if (std::abs(media_time_pos_s - expected_pos) > (0.5 * current_speed + 0.5) && (now_steady - state.last_activity_update >= 400ms))
                    seek_detected = true;
            }
            else
            {
                if (std::abs(media_time_pos_s - state.last_reported_pos) > 0.5 && (now_steady - state.last_activity_update >= 400ms))
                    seek_detected = true;
            }
        }

        bool periodic_update = (is_media_paused == 0 && is_caching == 0 && (now_steady - state.last_activity_update >= chrono::seconds(15)));
        bool first_update = (state.last_reported_pos < 0.0);
        bool forced = state.force_update;

        if (state.publish_pending && now_steady-state.last_activity_update>=10s)
        {
            state.publish_pending = false;
            ++state.publish_generation;
            state.last_sdk = "Publish acknowledgement timed out";
            state.force_update = forced = true;
        }
        const bool changed = forced || retry_ready || pause_changed || buffering_update ||
            seek_detected || periodic_update || first_update || !state.presence_wanted;
        if (state.publish_pending)
        {
            state.force_update = changed;
            continue;
        }
        if (!changed)
            continue;

        state.force_update = false;
        state.needs_retry = false;
        state.last_published_paused = is_media_paused;
        state.last_reported_pos = media_time_pos_s;
        state.last_activity_update = now_steady;

        state.presence_wanted = state.publish_pending = true;
        auto card = format_activity(media, options);
        note_card_image(state, card);
        auto context = new presence_request{state,++state.publish_generation};
        publish_activity(state, card, on_discord_update_rich_presence, context,
            [](void* data) { delete static_cast<presence_request*>(data); });
        state.store_error.clear();
        }
        catch (const std::exception& e)
        {
            if (state.store_error != e.what())
                mpv_print(state.mpv, std::format("Retrying after an error: {}", e.what()));
            state.store_error = e.what();
            state.store_error_time = chrono::steady_clock::now();
        }
    }

    // Shut down gracefully
    mpv_print(state.mpv, "Shutting down...");

    if (state.store)
    {
        state.store->close_window(state.instance_id);
    }
    hide_rich_presence();
    release_active_instance(state.instance_id);

    return EXIT_SUCCESS;
}

extern "C" MPV_EXPORT auto mpv_open_cplugin(mpv_handle* ctx) -> int
{
    try
    {
        return mpv_open_cplugin_impl(ctx);
    }
    catch (const std::exception& e)
    {
        mpv_print(ctx, std::format("Encountered exception: {}", e.what()));
    }
    return EXIT_FAILURE;
}
