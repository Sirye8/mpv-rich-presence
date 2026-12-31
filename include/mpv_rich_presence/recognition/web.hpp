// SPDX-License-Identifier: AGPL-3.0-or-later
// Everything recognition asks the internet for, so the rules can be tested with saved answers.
#pragma once

#include "mpv_rich_presence/recognition/score.hpp"

#include <nlohmann/json.hpp>

#include <map>
#include <stdexcept>

namespace mpvrp::recognition
{
    // No answer now: offline, busy or cancelled. The file is tried again later.
    struct unavailable : std::runtime_error { using std::runtime_error::runtime_error; };

    anime_ref read_anime(const nlohmann::json& media);      // one AniList entry, empty when it is not one

    class web
    {
    public:
        virtual ~web() = default;
        // AniList: one list of entries per search, then entries and streaming episode names by id.
        virtual std::vector<std::vector<anime_ref>> search_anime(const std::vector<std::string>& queries) = 0;
        virtual std::vector<anime_ref> anime_by_id(const std::vector<int>& ids) = 0;
        virtual std::map<int, std::vector<std::string>> anime_episodes(const std::vector<int>& ids) = 0;
        // Kitsu's forgiving search only suggests AniList ids. It never supplies a match or any shown data.
        virtual std::vector<int> suggest_anime(const std::string& query) = 0;
        // This search is likely to follow, so it may already start.
        virtual void expect_suggestions(const std::string&) {}
        // The film relay: "/search/movie?query=...", "/movie/12", "/tv/1/season/1/episode/2". An empty object when there is no such thing.
        virtual nlohmann::json film(const std::string& path) = 0;
        // MusicBrainz: what is "recording" or "artist".
        virtual nlohmann::json music(const std::string& what, const std::string& query, int limit) = 0;
    };
}
