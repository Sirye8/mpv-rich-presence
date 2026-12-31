// SPDX-License-Identifier: AGPL-3.0-or-later
// Reads a file name and its folders into title, season, episode, kind, year and leftovers.
#pragma once

#include <optional>
#include <string>
#include <string_view>
#include <utility>
#include <vector>

namespace mpvrp::recognition
{
    struct file_name
    {
        std::string title, subtitle, raw, whole;
        std::string kind;               // ova, ona, special, movie or empty
        std::string format;             // the format AniList itself writes behind a name
        std::optional<int> season, part, episode, last, year, soft, absolute, low, split;
        std::vector<std::string> alts;
        double minutes = 0;
        double usual = 0;               // how long the other episodes in the folder are, 0 when unknown
        bool half = false;              // episode 5.5
        bool extra = false;             // opening, trailer, menu
        bool final = false, fansub = false, scene = false, marked = false, sure = false, bare = false;
        bool guessed = false;           // only a folder gave the season
    };

    struct season_words { std::string title; std::optional<int> season, part; bool final = false; };

    file_name read_name(std::string_view stem, bool is_file = true, bool extras = true);
    // The file and its folders, nearest first.
    std::pair<file_name, std::vector<file_name>> read_names(std::string file, const std::vector<std::string>& folders = {}, double minutes = 0);
    // A file inside a disc copy is named by the folder the disc is in.
    std::pair<std::string, std::vector<std::string>> outside_disc(std::string file, std::vector<std::string> folders);
    season_words take_season(std::string text);
    // A recording, a download or a lesson, going by the name alone.
    bool private_name(std::string_view file, const file_name& name, bool in_folders = false);
    bool generic_name(std::string_view text);
    bool technical(std::string_view text);          // has a release tag such as 1080p
    std::string tidy(std::string_view text);        // single spaces, no separators at the ends
    std::string without_extension(std::string_view file);
    std::string trim(std::string_view text);
    int number(std::string_view digits);
    int roman(std::string_view text);               // ii to vi, 0 for anything else
}
