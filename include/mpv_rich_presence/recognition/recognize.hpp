// SPDX-License-Identifier: AGPL-3.0-or-later
// One entry point: which of anime, film, show, song or nothing a file is.
// Anime comes from AniList only; the film database only adds evidence.
#pragma once

#include "mpv_rich_presence/recognition/anime_match.hpp"
#include "mpv_rich_presence/recognition/film_match.hpp"
#include "mpv_rich_presence/recognition/music_match.hpp"

namespace mpvrp::recognition
{
    // What the player already knows about the open file.
    struct file_facts
    {
        struct track { std::string codec, language; int channels = 0; };
        std::vector<std::string> tags;      // names only
        std::vector<track> audio;
        int width = 0, height = 0, rotation = 0, subtitles = 0, chapters = 0;
        double fps = 0;
    };

    struct personal_check { enum verdict { home, release, unsure } is = unsure; double points = 0; std::vector<std::string> reasons; };
    personal_check judge_personal(const std::optional<file_facts>& facts, const std::vector<std::string>& folders, double minutes, const std::string& file);

    // What the user allows a file to be. Automatic is everything.
    enum class only { everything, anime, films, movie, show, song };

    struct media_file
    {
        std::string name;
        std::vector<std::string> folders;           // nearest first
        double seconds = 0;
        std::vector<std::string> siblings;
        song_tags tags;
        std::optional<file_facts> facts;
        double usual = 0;                           // minutes the other episodes of the folder have, 0 when unknown
        only kinds = only::everything;
        bool check_personal = true;
    };

    enum class media_kind { none, anime, movie, show, song };

    struct answer
    {
        media_kind kind = media_kind::none;
        std::string why;
        std::optional<anime_result> anime;
        std::optional<film_result> film;
        std::optional<song_result> song;
        std::optional<std::pair<double, double>> compared;      // anime against film, when both fitted
        bool personal = false;
        int anime_requests = 0, film_requests = 0;
    };

    bool japanese_animation(const nlohmann::json& details);
    answer recognize(const media_file& file, web& net, title_list& list);
    // How much doubt there is: 0 none, 1 real doubt, 2 some, 3 a little. "Only real doubt" asks at 1, "Balanced" up to 2, "Ask often" up to 3.
    int doubt(const answer& result);
    bool is_audio(std::string_view file);
    // The usual length of the other episodes, going by file sizes. 0 when that says nothing.
    double usual_length(double minutes, double size, std::vector<double> sizes);
}
