// SPDX-License-Identifier: AGPL-3.0-or-later
// Finds the AniList entry of a file, then settles season and episode inside its franchise.
#pragma once

#include "mpv_rich_presence/recognition/name.hpp"
#include "mpv_rich_presence/recognition/spacing.hpp"
#include "mpv_rich_presence/recognition/web.hpp"

#include <functional>

namespace mpvrp::recognition
{
    struct anime_candidate
    {
        double score = 0, title = 0;
        anime_ref entry;
        aspects parts;
        evidence points;
        std::string text;               // the entry's name that fitted
    };

    struct anime_result
    {
        file_name name;
        anime_ref entry;                // empty when nothing was matched
        std::optional<int> episode, progress, guess;
        std::string why;
        double score = 0;
        bool watch = false;             // may count as watched
        std::vector<anime_candidate> rows;
        int requests = 0;
    };

    struct anime_options
    {
        std::vector<std::string> siblings;                  // the other files of the folder
        double usual = 0;                                   // how long they are, 0 when unknown
        std::function<bool(bool first)> known;              // the film database is certain, so stop searching
        bool last_try = false;
    };

    anime_result match_anime(std::string file, const std::vector<std::string>& folders, double minutes, web& net, title_list& list, const anime_options& options = {});

    // The user picked this entry: no search, only which episode of it the file is. Later entries are followed when the number goes past its end.
    anime_result place_anime(const anime_ref& entry, std::string file, const std::vector<std::string>& folders, double minutes, int offset, web& net, title_list& list, const anime_options& options = {});

    double popularity(const anime& entry);
    bool related(const anime& a, const anime& b);
    bool is_series(const std::string& format);
    std::optional<int> year_of(const anime& entry);
}
