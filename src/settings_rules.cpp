// This file is part of mpv-rich-presence.
// Copyright (c) 2026 Alden Wu.
// Copyright (c) 2026 Youssef M. (Sirye8).
//
// mpv-rich-presence is free software: you can redistribute it and/or modify it
// under the terms of the GNU Affero General Public License as published by the
// Free Software Foundation, either version 3 of the License, or (at your
// option) any later version.
//
// mpv-rich-presence is distributed in the hope that it will be useful, but
// WITHOUT ANY WARRANTY; without even the implied warranty of MERCHANTABILITY or
// FITNESS FOR A PARTICULAR PURPOSE. See the GNU Affero General Public License
// for more details.
//
// You should have received a copy of the GNU Affero General Public License
// along with mpv-rich-presence. If not, see <https://www.gnu.org/licenses/>.

#include "mpv_rich_presence/settings_rules.hpp"

#include <algorithm>
#include <cstdint>
#include <map>
#include <regex>
#include <set>
#include <string>

namespace mpvrp
{
    bool valid_source(const nlohmann::json& value)
    {
        return value == "auto" || value == "local" || value == "anime" || value == "movie-tv" || value == "movie" || value == "tv"
            || value == "original" || value == "tmdb-movie" || value == "tmdb-tv" || value == "tvmaze"
            || value == "wikidata" || value == "musicbrainz" || value == "acoustid" || value == "stream";
    }

    bool valid_settings(const std::string& category, const nlohmann::json& values)
    {
        if (!values.is_object() || values.size() > 32) return false;
        for (const auto& [key, val] : values.items())
        {
            if (val.is_null()) continue;
            if (category == "appearance")
            {
                if (key.ends_with("_layout"))
                {
                    if (val.contains(key) || !val.is_object() || !valid_settings(category,val)) return false;
                }
                else if (key == "buttons")
                {
                    if (!val.is_array() || val.size()>2) return false;
                    for (auto& b : val)
                        if (!b.is_object() || !b.contains("url") || !b.at("url").is_string() ||
                            !b.contains("label") || !b.at("label").is_string()) return false;
                }
                else if (key == "button_slots" && val == false) continue;
                else if (key == "large_image")
                { if (!(val=="cover" || val=="still" || val=="mpv" || val=="custom" || val=="off")) return false; }
                else if (key == "small_image")
                { if (!(val=="status" || val=="provider" || val=="off")) return false; }
                else if (key == "while_paused")
                { if (!(val=="keep" || val=="generic" || val=="hide")) return false; }
                else if (key == "pause_timeout")
                { if (!val.is_number_integer() || val<0 || val>1440) return false; }
                else if (key == "button_slots")
                {
                    static const std::set<std::string> sites{"off","provider","custom","anilist","myanimelist","tmdb","imdb",
                        "tvmaze","wikidata","musicbrainz","lastfm","stream","search-youtube","search-google",
                        "anilist-profile","myanimelist-profile","lastfm-profile"};
                    if (!val.is_array() || val.size()>2) return false;
                    for (auto& slot : val)
                    {
                        if (!slot.is_object() || slot.size()>4) return false;
                        for (const auto& [field, text] : slot.items())
                        {
                            if (!text.is_string() || text.get_ref<const std::string&>().size()>512) return false;
                            if ((field=="site" || field=="fallback") && !sites.contains(text.get<std::string>())) return false;
                            if (field=="fallback" && text=="custom") return false;
                            if (field!="site" && field!="fallback" && field!="label" && field!="url") return false;
                        }
                        if (!slot.contains("site")) return false;
                    }
                }
                else if (key == "preset" || key == "language" || key == "numbering" || key == "timer" || key == "compact"
                    || key == "headline" || key.ends_with("_template") || key.ends_with("_url"))
                { if (!val.is_string()) return false; }
                else if (!val.is_boolean()) return false;
            }
            if (category == "sources" && !(key == "source" && valid_source(val))) return false;
            if (category == "recognition-options" &&
                !(((key=="tv_rules" || key=="sidecar_metadata" || key=="confirm_fingerprint") && val.is_boolean())
                    || (key=="fingerprint" && (val=="auto" || val=="ask" || val=="off")))) return false;
            if (category == "recognition-prompt" &&
                !(((key=="enabled" || key=="hold") && val.is_boolean())
                    || (key=="level" && (val=="doubt" || val=="balanced" || val=="often"))
                    || (key=="about" && (val=="all" || val=="videos" || val=="music"))
                    || (key=="start" && (val=="full" || val=="small"))
                    || (key=="view" && (val=="list" || val=="grid"))
                    || (key=="titles" && val.is_number_integer() && val>=0 && val<=8)
                    || (key=="seconds" && val.is_number_integer() && val>=0 && val<=600)
                    || (key=="position" && (val=="top-left" || val=="top-center" || val=="top-right" || val=="bottom-left" || val=="bottom-center" || val=="bottom-right")))) return false;
            if (category == "personal-videos")
            {
                if (key=="mode") { if (!(val=="ignore" || val=="ask" || val=="media")) return false; }
                else if (key!="folders" || !val.is_array() || val.size()>256
                    || !std::ranges::all_of(val,[](const nlohmann::json& path) { return path.is_string() && path.get_ref<const std::string&>().size()<=4096; })) return false;
            }
            if (category == "panel" && !(key == "position" && (val == "top-left" || val == "top-center" ||
                val == "top-right" || val == "bottom-left" || val == "bottom-center" || val == "bottom-right"))) return false;
            if (category == "watch-retention" && !(key=="months" && val.is_number_integer() && val>=0 && val<=120)) return false;
            if (category == "anilist-updates" && !(((key=="step" || key=="dates" || key=="score_prompt" || key=="retry_busy") && val.is_boolean()) ||
                (key=="already_done" && (val=="label" || val=="remove")) ||
                (key=="changed" && (val=="rebuild" || val=="conflict")) ||
                (key=="list" && (val=="anilist" || val=="myanimelist" || val=="both")) ||
                (key=="view" && (val=="rows" || val=="covers")) ||
                (key=="disagree" && (val=="ask" || val=="anilist" || val=="myanimelist")) ||
                (key=="score_format" && (val=="account" || val=="POINT_100" || val=="POINT_10_DECIMAL" ||
                    val=="POINT_10" || val=="POINT_5" || val=="POINT_3")))) return false;
            if (category == "save-scopes" && !((key=="Appearance" || key=="Recognition & folders" || key=="Privacy & windows" || key=="AniList" || key=="Last.fm") &&
                (val=="global" || val=="folder" || val=="file"))) return false;
            if (category=="panel-theme")
            {
                static const std::regex rgb("[0-9A-Fa-f]{6}");
                if (!((key=="preset" && (val=="frosted" || val=="glass" || val=="midnight" || val=="graphite" || val=="light" || val=="contrast" || val=="custom")) ||
                    ((key=="background" || key=="accent") && val.is_string() &&
                        std::regex_match(val.get_ref<const std::string&>(),rgb)) ||
                    (key=="opacity" && val.is_number_integer() && val>=40 && val<=100) ||
                    (key=="strength" && val.is_number_integer() && val>=2 && val<=32) ||
                    (key=="method" && (val=="frosted" || val=="classic" || val=="gaussian" || val=="box")) ||
                    (key=="blur" && val.is_boolean()) ||
                    // Set by High contrast and kept when it is customized.
                    (key=="contrast" && val.is_boolean()))) return false;
            }
            if (category=="panel-options")
            {
                static const std::regex rgb("[0-9A-Fa-f]{6}");
                static const std::map<std::string, std::set<std::string>> choices{
                    {"density",{"comfortable","compact"}}, {"card_size",{"small","medium","large"}}, {"motion",{"springy","calm","off"}}, {"speed",{"relaxed","normal","fast"}},
                    {"accent",{"cover","card","windows","theme","custom"}}, {"scheme",{"theme","windows"}}, {"prompts",{"pill","corners"}},
                    {"pill_place",{"top-left","top-center","top-right","bottom-left","bottom-center","bottom-right"}},
                    {"sharing_mode",{"full","generic"}}, {"tracking_mode",{"manual","ask","auto"}}};
                static const std::map<std::string, std::pair<int,int>> numbers{
                    {"width",{280,1200}}, {"height",{200,2400}}, {"x",{0,1000}}, {"y",{0,1000}}, {"zoom",{60,200}},
                    {"pill_x",{0,1000}}, {"pill_y",{0,1000}}};
                const auto name = [](const nlohmann::json& text) { return text.is_string() && text.get_ref<const std::string&>().size() <= 64; };
                if (const auto found = choices.find(key); found != choices.end())
                { if (!val.is_string() || !found->second.contains(val.get<std::string>())) return false; }
                else if (const auto range = numbers.find(key); range != numbers.end())
                { if (!val.is_number_integer() || val < range->second.first || val > range->second.second) return false; }
                else if (key=="accent_color")
                { if (!val.is_string() || !std::regex_match(val.get_ref<const std::string&>(),rgb)) return false; }
                else if (key=="home_order" || key=="home_hidden")
                { if (!val.is_array() || val.size()>40 || !std::ranges::all_of(val,name)) return false; }
                else if (key=="home_sizes")
                {
                    if (!val.is_object() || val.size()>40) return false;
                    for (const auto& [part, size] : val.items())
                        if (part.size()>64 || !(size=="small" || size=="medium" || size=="large")) return false;
                }
                else if (key!="magnetic" && key!="lift" && key!="resume" && key!="lock_place" && key!="lock_size" && key!="lock_layout" && key!="lock_all" && key!="remember" && key!="follow_aura" && key!="update_check" && key!="update_auto" && key!="light_video") return false;
                else if (!val.is_boolean()) return false;
            }
            if (category == "match" && !((key == "id" && val.is_number_integer() && val > 0 && val <= INT32_MAX)
                || (key == "offset" && val.is_number_integer() && val >= -9999 && val <= 9999)
                || (key == "episode" && val.is_number_integer() && val > 0 && val <= 9999)
                || (key == "not_anime" && val.is_boolean()))) return false;
            if (category == "exclude" && !(key == "blocked" && val.is_boolean())) return false;
            if (category == "scrobbling" && !(((key == "enabled" || key == "now_playing" || key == "while_hidden" || key == "videos")
                && val.is_boolean()) || (key == "threshold" && val.is_number_integer() && (val == 0 || (val >= 10 && val <= 100))))) return false;
            if (category == "privacy" && !(key == "mode" && (val == "hidden" || val == "generic" || val == "full"))) return false;
            if (category == "tracking" && !((key == "mode" && (val == "off" || val == "manual" || val == "ask" || val == "auto"))
                || (key == "threshold" && val.is_number_integer() && val >= 1 && val <= 1440)
                || (key == "ask_timing" && (val == "threshold" || val == "end" || val == "leave"))
                || (key == "ask_position" && (val == "top-left" || val == "top-center" || val == "top-right"
                    || val == "bottom-left" || val == "bottom-center" || val == "bottom-right"))
                || (key == "ask_leave_position" && (val == "center" || val == "top-left" || val == "top-center" || val == "top-right"
                    || val == "bottom-left" || val == "bottom-center" || val == "bottom-right"))
                || (key == "ask_timeout" && val.is_number_integer() && (val == 0 || (val >= 5 && val <= 300)))
                || ((key == "without_sharing" || key == "resume" || key == "rewatch" || key == "keep_pending" || key=="coverage") && val.is_boolean()))) return false;
        }
        return true;
    }
}
