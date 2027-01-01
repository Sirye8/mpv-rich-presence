// SPDX-License-Identifier: AGPL-3.0-or-later
// From a played file to what it is: the user's own choices first, then files beside it, then recognition, then the details to show.
#pragma once

#include "mpv_rich_presence/live_web.hpp"
#include "mpv_rich_presence/recognition/recognize.hpp"

#include <filesystem>
#include <functional>
#include <optional>
#include <string>
#include <vector>

namespace mpvrp
{
    struct lookup_job
    {
        int load_id = 0;
        std::string path;                       // as saved rules know it, empty for a stream
        std::string disk;                       // the same file with its letters as the folder has them
        std::string name;                       // the file name, or the title a local stream gives
        std::string title, track_title, artist, album, album_artist, date, isrc, recording, release, tmdb, embedded_title, channel, page;
        bool video = false, remote = false, local_stream = false, live = false;
        double seconds = 0;
        std::optional<recognition::file_facts> facts;
        std::string source = "auto";
        nlohmann::json correction = nlohmann::json::object();
        nlohmann::json options = nlohmann::json::object();      // the saved recognition options
        std::string acoustid_key;
        bool last_try = false;                  // no later attempt follows, so half an answer is better than none

        bool same_file(const lookup_job& other) const;
    };

    struct lookup_result
    {
        // An anime from AniList.
        recognition::anime_ref anime;
        std::string episode, raw_episode, episode_label, group, review;
        int progress = 0;                       // what the list would be set to
        int entry_episode = 0;                  // which episode of that entry it is, 0 when that is not certain
        bool numbered = false;                  // raw_episode is a plain episode number of the series
        bool film = false, watch = false;
        // Anything else.
        nlohmann::json hit = nlohmann::json::object();

        bool unavailable = false, ambiguous = false, fingerprint_available = false;
        bool skipped = false;                   // the user does not want this recognized
        bool personal = false;
        nlohmann::json origin = nlohmann::json::object();       // which sidecar file gave which field
        std::string why, chosen_by;             // chosen_by: the saved rule that decided, empty when recognition did
        nlohmann::json chosen;                  // the choice that was saved there
        int doubt = 0;
        nlohmann::json candidates = nlohmann::json::array();    // best first
    };

    // Where a choice for this file is kept. Series choices belong to one folder and one name, so nothing else can match them.
    struct choice_scopes { std::string file, season, series, label; bool episodes = false; };
    choice_scopes scopes_of(const lookup_job& job);
    // Saves what the user picked: a candidate, or {"provider":"none"} to leave it unrecognized. "file" or "series".
    nlohmann::json choice_of(const nlohmann::json& candidate, const std::string& label);
    void save_choice(profile_store& store, const lookup_job& job, const nlohmann::json& candidate, const std::string& reach);

    class media_lookup
    {
    public:
        using publisher = std::function<void(const lookup_result&)>;
        using fingerprinter = std::function<std::string(const std::string& path)>;      // fpcalc's answer

        media_lookup(live_web& net, recognition::title_list& list, profile_store* store, fingerprinter fingerprint = {})
            : net(net), list(list), store(store), fingerprint(std::move(fingerprint)) {}

        // Calls publish with each better answer, the last one being final.
        void run(const lookup_job& job, const publisher& publish);
        // The user's own search. Rows have the shape of lookup_result::candidates.
        nlohmann::json search(const lookup_job& job, const std::string& provider, const std::string& query, int identifier);
        // What the card needs of a picked row.
        nlohmann::json details(const lookup_job& job, const nlohmann::json& row);

        struct numbers { std::optional<int> season, episode, last; std::string airdate; };
        static numbers numbers_of(const lookup_job& job);

    private:
        lookup_result video(const lookup_job& job);
        void music(const lookup_job& job, const publisher& publish);
        bool pinned(const lookup_job& job, lookup_result& out);
        bool chosen(const lookup_job& job, lookup_result& out);
        bool folder_rule(const lookup_job& job, lookup_result& out);
        bool daily_show(const lookup_job& job, lookup_result& out);
        recognition::answer recognized(const lookup_job& job, recognition::media_file file);
        nlohmann::json film_hit(bool show, int id, const numbers& at, const nlohmann::json& known);
        nlohmann::json fingerprinted(const lookup_job& job);
        nlohmann::json fingerprint_rows(const lookup_job& job);
        nlohmann::json album_release(const std::string& artist, const std::string& album, const std::string& date);
        std::string cover_of(const nlohmann::json& hit, bool& failed);

        live_web& net;
        recognition::title_list& list;
        profile_store* store;
        fingerprinter fingerprint;
    };

    std::string tmdb_image(const nlohmann::json& path, const char* size);
    // How TV folder rules keep a name: with apostrophes dropped, and with them taken as spaces.
    std::vector<std::string> title_forms(const std::string& name);
    std::string folder_of(const lookup_job& job);
}
