// SPDX-License-Identifier: AGPL-3.0-or-later
// Songs: one lenient MusicBrainz search, then separate scores for title, artist, length and album.
#pragma once

#include "mpv_rich_presence/recognition/spacing.hpp"
#include "mpv_rich_presence/recognition/web.hpp"

namespace mpvrp::recognition
{
    struct song_tags { std::string title, artist, album, isrc; };

    struct song_candidate
    {
        double score = 0, title_score = 0;
        std::optional<double> artist_score;
        std::string id, title, artist;
        evidence points;
        size_t releases = 0;
        nlohmann::json details;         // the recording as MusicBrainz gave it
    };

    struct song_result
    {
        bool matched = false;
        song_candidate hit;
        std::string why;
        std::vector<song_candidate> rows;       // best first
        int requests = 0;
    };

    song_result match_song(const std::string& file, const song_tags& tags, double seconds, web& net, title_list& list);
    std::string tidy_song(const std::string& text);             // without "(Official Video)", "- 2011 Remaster" and the like
    std::string credited(const nlohmann::json& recording);      // the artists as they are written on it
}
