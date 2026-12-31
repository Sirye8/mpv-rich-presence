// SPDX-License-Identifier: AGPL-3.0-or-later
// Puts missing spaces back and takes wrong ones out. AniList, the film database and MusicBrainz only find
// whole words, so "LOOKBACK" or "Cho bits" bring nothing.
#pragma once

#include "mpv_rich_presence/recognition/titles.hpp"

namespace mpvrp::recognition
{
    class spacing
    {
    public:
        explicit spacing(title_list& list) : list(list) {}
        std::string spaced(const std::string& text);        // glued words apart, empty when there is nothing to cut
        std::string part(const std::string& text);          // the part of a glued name that is surely real words
        std::string regrouped(const std::string& text);     // unknown letters take the short word after them
        std::string mended(const std::string& text);        // one word cut in two, joined again
        std::string joined(const std::string& text);        // a short name without its spaces
        bool sure(const std::string& text);
        bool known(const std::string& word);
    private:
        std::pair<double, std::vector<std::string>> pieces(const std::string& word);
        bool clean(std::vector<std::string> parts);
        bool is_word(const std::string& word);
        title_list& list;
    };
}
