// SPDX-License-Identifier: AGPL-3.0-or-later
// Regular films and shows, scored the same way as anime, from the film relay's answers.
#pragma once

#include "mpv_rich_presence/recognition/name.hpp"
#include "mpv_rich_presence/recognition/spacing.hpp"
#include "mpv_rich_presence/recognition/web.hpp"

namespace mpvrp::recognition
{
    struct film_candidate
    {
        double score = 0, title_score = 0;
        int id = 0;
        std::string title;
        std::optional<int> year;
        evidence points;
        nlohmann::json details;         // as the relay gave it
    };

    struct film_result
    {
        file_name name;
        bool matched = false, show = false, tie = false;
        film_candidate hit;
        std::string why;
        std::vector<film_candidate> top;        // the best three, which the decisions look at
        std::vector<film_candidate> others;     // the next ones, only for a list to pick from
        int requests = 0;
    };

    // The name decides between film and show unless the user already did.
    enum class film_kind { by_name, movie, show };
    film_result match_film(const std::string& file, double minutes, web& net, title_list& list, film_kind kind = film_kind::by_name);
    std::string split_capitals(const std::string& text);        // "LostInTranslation" is "Lost In Translation"
    std::optional<double> film_length(const nlohmann::json& details);
}
