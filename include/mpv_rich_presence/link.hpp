// SPDX-License-Identifier: AGPL-3.0-or-later
// What other scripts in the same player may know about the open file. It is published in user-data/mpv-rich-presence.
#pragma once

#include "mpv_rich_presence/media_lookup.hpp"

namespace mpvrp
{
    struct link_state
    {
        std::string path;                       // as mpv has it, empty without a file
        bool allowed = false;                   // the web may be asked about this file
        bool hidden = false;                    // private, excluded or hidden: nothing about it may be kept
        bool looking = false;
        const lookup_result* found = nullptr;
        nlohmann::json saved;                   // a title that was saved by hand, used before what was found
    };
    // Unknown fields are left out. Without a file it is empty.
    nlohmann::json playing_info(const link_state& now);
    // The address of its cover, empty without one.
    std::string playing_cover(const link_state& now);
    // The name its cover is kept under.
    std::string cover_name(const std::string& url);
}
