// SPDX-License-Identifier: AGPL-3.0-or-later
// Every service recognition asks, answering from made-up entries.
#pragma once

#include "mpv_rich_presence/json_fields.hpp"
#include "mpv_rich_presence/live_web.hpp"

#include <algorithm>
#include <mutex>
#include <regex>

namespace mpvrp
{
    struct fixture_web
    {
        // AniList media; films, shows and TVmaze shows in the short form of recognition_suite.py; MusicBrainz and AcoustID answers.
        nlohmann::json anime = nlohmann::json::array(), hidden_anime = nlohmann::json::array(), movies = nlohmann::json::array(), shows = nlohmann::json::array(), tvmaze = nlohmann::json::array(),
            recordings = nlohmann::json::array(), releases = nlohmann::json::array(), acoustid = nlohmann::json::array();
        std::vector<std::string> covers, down;       // cover addresses that exist, and services that do not answer
        std::vector<web_request> asked;
        std::mutex lock;

        transport send() { return [this](const web_request& r, const std::function<bool()>&) { std::lock_guard hold(lock); asked.push_back(r); return answer(r); }; }
        size_t count(const std::string& part) const { return static_cast<size_t>(std::count_if(asked.begin(), asked.end(), [&](const auto& r) { return r.url.find(part) != std::string::npos; })); }

    private:
        static web_reply good(const nlohmann::json& value) { return {200, value.dump()}; }
        static web_reply missing() { return {404, "{}"}; }
        static nlohmann::json tmdb(const nlohmann::json& e, bool show)
        {
            nlohmann::json out{{"id", e["id"]}, {show ? "name" : "title", e["name"]}, {show ? "first_air_date" : "release_date", text(e, "year").empty() ? "" : text(e, "year") + "-03-01"},
                {"original_title", text(e, "original").empty() ? text(e, "name") : text(e, "original")}, {"original_language", text(e, "language").empty() ? "en" : text(e, "language")},
                {"popularity", e.value("popularity", 20.)}, {"vote_count", e.value("votes", 2000)}, {"runtime", child(e, "runtime")}, {"genres", nlohmann::json::array()}, {"genre_ids", nlohmann::json::array()},
                {"poster_path", child(e, "poster_path")}, {"imdb_id", text(e, "imdb")}};
            const std::regex comma(", ");
            const auto genres = text(e, "genre");
            for (std::sregex_token_iterator at(genres.begin(), genres.end(), comma, -1), end; at != end; ++at) if (at->length())
            {
                out["genres"].push_back({{"name", at->str()}});
                if (*at == "Animation") out["genre_ids"].push_back(16);
            }
            return out;
        }
        static nlohmann::json maze(const nlohmann::json& e)
        {
            return {{"id", e["id"]}, {"name", e["name"]}, {"premiered", text(e, "year").empty() ? "" : text(e, "year") + "-03-01"}, {"type", text(e, "show_type")}, {"language", "English"}, {"weight", 90},
                {"url", "https://www.tvmaze.com/shows/" + e["id"].dump()}, {"genres", nlohmann::json::array()}, {"averageRuntime", child(e, "runtime")}};
        }
        static const nlohmann::json* by_id(const nlohmann::json& list, const std::string& id)
        {
            const auto at = std::find_if(list.begin(), list.end(), [&](const auto& e) { return e["id"].dump() == id; });
            return at == list.end() ? nullptr : &*at;
        }
        static std::string numbered(const std::string& season, const std::string& episode)
        {
            const auto two = [](const std::string& s) { return s.size() < 2 ? "0" + s : s; };
            return "S" + two(season) + "E" + two(episode);
        }

        web_reply answer(const web_request& r)
        {
            for (const auto& service : down) if (r.url.find(service) != std::string::npos) return {};
            std::smatch m;
            if (r.url.find("graphql.anilist.co") != std::string::npos)
            {
                const auto body = nlohmann::json::parse(r.body);
                nlohmann::json data = nlohmann::json::object();
                for (const auto& [name, value] : body["variables"].items())
                    if (name == "ids" || name == "id")
                    {
                        data["Page"]["media"] = nlohmann::json::array();
                        for (const auto* list : {&anime, &hidden_anime}) for (const auto& e : *list)
                            if (name == "id" ? e.value("idMal", 0) == value : std::find(value.begin(), value.end(), e["id"]) != value.end())
                                if (auto& found = data["Page"]["media"]; std::none_of(found.begin(), found.end(), [&](const auto& f) { return f["id"] == e["id"]; })) found.push_back(e);
                    }
                    else data[name]["media"] = anime;
                return good({{"data", data}});
            }
            if (r.url.find("kitsu.io") != std::string::npos) return good({{"data", nlohmann::json::array()}});
            if (r.url.find("/metadata/") != std::string::npos)
            {
                static const std::regex search(R"(.*/search/(movie|tv)\?.*)"), entry(R"(.*/(movie|tv)/(\d+))"), episode(R"(.*/tv/(\d+)/season/(\d+)/episode/(\d+))");
                if (std::regex_match(r.url, m, search))
                {
                    nlohmann::json rows = nlohmann::json::array();
                    for (const auto& e : m[1] == "tv" ? shows : movies) rows.push_back(tmdb(e, m[1] == "tv"));
                    return good({{"results", rows}});
                }
                if (std::regex_match(r.url, m, episode))
                {
                    const auto* e = by_id(shows, m[1]);
                    if (!e || text(*e, "numbering") != numbered(m[2], m[3])) return missing();
                    return good({{"name", text(*e, "episode_title").empty() ? "An Episode" : text(*e, "episode_title")}, {"runtime", child(*e, "runtime")}, {"still_path", child(*e, "still_path")}});
                }
                if (std::regex_match(r.url, m, entry)) if (const auto* e = by_id(m[1] == "tv" ? shows : movies, m[2])) return good(tmdb(*e, m[1] == "tv"));
                return missing();
            }
            if (r.url.find("api.tvmaze.com") != std::string::npos)
            {
                static const std::regex entry(R"(.*/shows/(\d+)\?embed=akas)"), episode(R"(.*/shows/(\d+)/episodebynumber\?season=(\d+)&number=(\d+))"), date(R"(.*/shows/(\d+)/episodesbydate\?date=(.*))");
                if (r.url.find("/search/shows") != std::string::npos)
                {
                    nlohmann::json rows = nlohmann::json::array();
                    for (const auto& e : tvmaze) rows.push_back({{"show", maze(e)}});
                    return good(rows);
                }
                if (std::regex_match(r.url, m, entry)) if (const auto* e = by_id(tvmaze, m[1])) return good(maze(*e));
                if (std::regex_match(r.url, m, episode)) if (const auto* e = by_id(tvmaze, m[1]); e && text(*e, "numbering") == numbered(m[2], m[3])) return good({{"name", text(*e, "episode_title")}});
                if (std::regex_match(r.url, m, date)) if (const auto* e = by_id(tvmaze, m[1]); e && text(*e, "numbering") == m[2]) return good(nlohmann::json::array({{{"name", text(*e, "episode_title")}}}));
                return missing();
            }
            if (r.url.find("wikidata.org") != std::string::npos) return good({{"search", nlohmann::json::array()}});
            if (r.url.find("musicbrainz.org") != std::string::npos)
            {
                if (r.url.find("/artist/") != std::string::npos) return good({{"artists", nlohmann::json::array()}});
                if (r.url.find("/release/") != std::string::npos) return good({{"releases", releases}});
                return good({{"recordings", recordings}});
            }
            if (r.url.find("acoustid.org") != std::string::npos) return good({{"status", "ok"}, {"results", acoustid}});
            if (r.url.find("coverartarchive.org") != std::string::npos)
            {
                if (std::none_of(covers.begin(), covers.end(), [&](const auto& c) { return r.url.find(c) != std::string::npos; })) return missing();
                web_reply out{200};
                out.reason = "image/jpeg";
                return out;
            }
            return missing();
        }
    };
}
