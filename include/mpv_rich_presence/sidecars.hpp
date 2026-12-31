// SPDX-License-Identifier: AGPL-3.0-or-later
// Small files beside a video that say what it is: .mpv-rp.json, and the .nfo files of media libraries.
#pragma once

#include <filesystem>
#include <optional>
#include <string>
#include <string_view>

#include <nlohmann/json.hpp>

namespace mpvrp
{
    struct sidecar
    {
        std::string kind, title, imdb;      // kind is "movie", "tv" or empty
        int tmdb = 0, year = 0;
        std::optional<int> season, episode;
        nlohmann::json origin = nlohmann::json::object();       // which file gave each field
    };

    sidecar read_nfo(std::string_view text, bool* episode_file = nullptr);
    // Everything the files beside this video say, the nearest file first.
    sidecar find_sidecars(const std::filesystem::path& video);
}
