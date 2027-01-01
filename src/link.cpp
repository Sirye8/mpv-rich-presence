// SPDX-License-Identifier: AGPL-3.0-or-later
#include "mpv_rich_presence/link.hpp"
#include "mpv_rich_presence/json_fields.hpp"
#include "mpv_rich_presence/recognition/anime_match.hpp"

#include <algorithm>
#include <charconv>
#include <cctype>
#include <format>
#include <regex>

using nlohmann::json;

namespace mpvrp
{
    namespace
    {
        bool matched(const link_state& now)
        {
            return !now.path.empty() && now.allowed && !now.hidden && !now.looking && (!now.saved.empty() || (now.found && (now.found->anime || !now.found->hit.empty())));
        }
        const json& title_in(const link_state& now) { return now.saved.empty() ? now.found->hit : now.saved; }
        bool is_anime(const link_state& now) { return now.saved.empty() && now.found->anime; }

        // The whole text as a number, 0 when it is something else.
        int whole_number(const std::string& text)
        {
            int out = 0;
            const auto [end, error] = std::from_chars(text.data(), text.data() + text.size(), out);
            return error == std::errc{} && end == text.data() + text.size() ? out : 0;
        }
        void keep(json& out, const char* name, const std::string& value) { if (!value.empty()) out[name] = value; }
        void keep(json& out, const char* name, int value) { if (value > 0) out[name] = value; }

        const char* kind_of(const json& hit)
        {
            const auto kind = text(hit, "kind"), provider = text(hit, "provider");
            if (kind == "recording" || provider == "musicbrainz" || provider == "acoustid") return "song";
            if (kind == "tv" || provider == "tmdb-tv" || provider == "tvmaze") return "series";
            if (kind == "movie" || provider == "tmdb-movie") return "movie";
            return nullptr;
        }

        void add_anime(json& out, const lookup_result& found)
        {
            const auto& entry = *found.anime;
            out["kind"] = "anime";
            keep(out, "title", !entry.romaji.empty() ? entry.romaji : !entry.english.empty() ? entry.english : entry.native);
            keep(out, "year", recognition::year_of(entry).value_or(0));
            keep(out["ids"], "anilist", entry.id);
            keep(out["ids"], "mal", entry.mal);
            if (found.film) return;
            keep(out, "episode", found.entry_episode);
            if (!found.entry_episode && found.numbered) keep(out, "absolute", whole_number(found.raw_episode));
        }

        void add_other(json& out, const json& hit, const char* kind)
        {
            static const std::regex recording(R"(https://musicbrainz\.org/recording/([0-9a-f-]{36}))"), numbers(R"(S(\d{1,4})E(\d{1,4})(?:-E\d+)?)");
            out["kind"] = kind;
            keep(out, "title", text(hit, "name"));
            const auto year = hit.find("year");
            if (year != hit.end()) keep(out, "year", year->is_number_integer() ? year->get<int>() : whole_number(text(hit, "year")));
            std::smatch at;
            if (kind == std::string("song"))
            {
                keep(out, "track", text(hit, "name"));
                keep(out, "artist", text(hit, "artist"));
                keep(out, "album", text(hit, "album"));
                if (const auto link = text(hit, "link"); std::regex_match(link, at, recording)) out["ids"]["musicbrainz"] = at[1].str();
                return;
            }
            const auto provider = text(hit, "provider");
            const auto id = hit.find("id");
            if (id != hit.end() && id->is_number_integer() && (provider == "tvmaze" || provider.starts_with("tmdb"))) keep(out["ids"], provider == "tvmaze" ? "tvmaze" : "tmdb", id->get<int>());
            keep(out["ids"], "imdb", text(hit, "imdb"));
            if (const auto numbering = text(hit, "numbering"); std::regex_match(numbering, at, numbers))
            {
                out["season"] = std::stoi(at[1]);       // specials are season 0
                out["episode"] = std::stoi(at[2]);
            }
            keep(out, "episode_title", text(hit, "episode_title"));
        }
    }

    json playing_info(const link_state& now)
    {
        if (now.path.empty()) return json::object();
        json out{{"path", now.path}, {"allowed", now.allowed && !now.hidden}, {"private", now.hidden}, {"state", "none"}};
        if (!now.allowed || now.hidden) return out;
        if (now.looking) { out["state"] = "looking"; return out; }
        if (!matched(now)) return out;
        if (is_anime(now)) add_anime(out, *now.found);
        else if (const auto kind = kind_of(title_in(now))) add_other(out, title_in(now), kind);
        else return out;
        out["state"] = "matched";
        if (out.contains("ids") && out["ids"].empty()) out.erase("ids");
        // The same answers the not-sure prompt asks about by default.
        if (now.saved.empty() && now.found->chosen_by.empty() && (now.found->doubt == 1 || now.found->doubt == 2)) out["doubt"] = true;
        return out;
    }

    std::string playing_cover(const link_state& now)
    {
        if (!matched(now)) return {};
        const auto url = is_anime(now) ? now.found->anime->cover : kind_of(title_in(now)) ? text(title_in(now), "cover") : std::string{};
        return url.starts_with("https://") ? url : std::string{};
    }

    std::string cover_name(const std::string& url)
    {
        uint64_t hash = 14695981039346656037ull;
        for (const unsigned char c : url) hash = (hash ^ c) * 1099511628211ull;
        auto end = url.substr(0, url.find_first_of("?#"));
        end = end.size() > 5 ? end.substr(end.size() - 5) : end;
        std::ranges::transform(end, end.begin(), [](unsigned char c) { return static_cast<char>(std::tolower(c)); });
        return std::format("{:016x}{}", hash, end.ends_with(".png") ? ".png" : end.ends_with(".webp") ? ".webp" : ".jpg");
    }
}
