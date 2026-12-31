// SPDX-License-Identifier: AGPL-3.0-or-later
#define NOMINMAX
#include "mpv_rich_presence/live_web.hpp"
#include "mpv_rich_presence/string_utils.hpp"

#include <cpr/cpr.h>

#include <algorithm>
#include <chrono>
#include <cmath>
#include <ctime>
#include <format>
#include <regex>
#include <thread>

using nlohmann::json;
using namespace std::literals;

namespace mpvrp
{
    using recognition::anime_ref;
    using recognition::unavailable;

    namespace
    {
        constexpr auto media_fields = "id idMal format status episodes duration popularity averageScore startDate{year} seasonYear "
            "title{romaji english native} synonyms coverImage{large} "
            "relations{edges{relationType(version:2) node{id type format}}}";
        constexpr size_t largest_answer = 4'000'000;

        const json& child(const json& object, const char* name)
        {
            static const json none;
            const auto at = object.is_object() ? object.find(name) : object.end();
            return at == object.end() ? none : *at;
        }
        std::string text(const json& object, const char* name)
        {
            const auto& value = child(object, name);
            return value.is_string() ? value.get<std::string>() : std::string{};
        }
        double number(const json& object, const char* name)
        {
            const auto& value = child(object, name);
            return value.is_number() ? value.get<double>() : 0;
        }

        std::string encode(std::string_view value)
        {
            constexpr char hex[] = "0123456789ABCDEF";
            std::string out;
            for (const char c : value)
            {
                const auto byte = static_cast<unsigned char>(c);
                if (byte < 0x80 && (std::isalnum(byte) || "_.-~"sv.find(c) != std::string_view::npos)) out += c;
                else { out += '%'; out += hex[byte >> 4]; out += hex[byte & 15]; }
            }
            return out;
        }

        std::string decode(std::string_view value)
        {
            std::string out;
            const auto digit = [](char c) { return c <= '9' ? c - '0' : (c | 32) - 'a' + 10; };
            for (size_t i = 0; i < value.size(); ++i)
                if (value[i] == '%' && i + 2 < value.size()) { out += static_cast<char>(digit(value[i + 1]) * 16 + digit(value[i + 2])); i += 2; }
                else out += value[i];
            return out;
        }

        // The film service's own shape, from an answer of TMDB itself.
        json shape_film(const json& item)
        {
            json out = json::object();
            for (const auto* name : {"id", "title", "name", "release_date", "first_air_date", "poster_path", "original_language", "origin_country",
                "popularity", "vote_count", "vote_average", "genre_ids", "genres", "runtime", "number_of_episodes", "number_of_seasons"})
                if (item.contains(name)) out[name] = item[name];
            out["original_title"] = !text(item, "original_title").empty() ? text(item, "original_title") : text(item, "original_name");
            const auto imdb = text(item, "imdb_id");
            out["imdb_id"] = imdb.empty() ? text(child(item, "external_ids"), "imdb_id") : imdb;
            const auto& other = child(item, "alternative_titles");
            for (const auto* name : {"titles", "results"})
                if (const auto& rows = child(other, name); rows.is_array())
                {
                    out["alternative_titles"] = json::array();
                    for (const auto& row : rows) if (const auto title = text(row, "title"); !title.empty() && out["alternative_titles"].size() < 60) out["alternative_titles"].push_back(title);
                    break;
                }
            return out;
        }

        json shape_tvmaze(const json& show)
        {
            json out{{"source", "tvmaze"}, {"id", child(show, "id")}, {"name", text(show, "name")}, {"first_air_date", text(show, "premiered")},
                {"vote_count", std::round(std::pow(10., number(show, "weight") / 25))}, {"link", text(show, "url")}, {"show_type", text(show, "type")},
                {"imdb_id", text(child(show, "externals"), "imdb")}, {"genres", json::array()}, {"genre_ids", json::array()}};
            for (const auto& genre : child(show, "genres")) if (genre.is_string()) out["genres"].push_back({{"name", genre}});
            const auto type = text(show, "type");
            if (type == "Animation") out["genre_ids"].push_back(16);
            const auto language = text(show, "language");
            out["language"] = language;
            out["original_language"] = language == "Japanese" ? "ja" : language == "English" ? "en" : "";
            for (const auto* name : {"network", "webChannel"})
                if (const auto& channel = child(show, name); channel.is_object())
                {
                    out["network"] = text(channel, "name");
                    if (const auto country = text(child(channel, "country"), "code"); !country.empty()) out["origin_country"] = json::array({country});
                    break;
                }
            if (const auto minutes = number(show, "averageRuntime")) out["runtime"] = minutes;
            static const std::regex image(R"(https://static\.tvmaze\.com/[\w./-]{1,200})");
            for (const auto* size : {"original", "medium"})
                if (const auto cover = text(child(show, "image"), size); std::regex_match(cover, image)) { out["cover"] = cover; break; }
            if (const auto rating = number(child(show, "rating"), "average")) out["vote_average"] = rating;
            if (const auto& other = child(child(show, "_embedded"), "akas"); other.is_array())
            {
                out["alternative_titles"] = json::array();
                for (const auto& row : other) if (const auto name = text(row, "name"); !name.empty()) out["alternative_titles"].push_back(name);
            }
            return out;
        }
    }

    transport make_transport(std::string user_agent)
    {
        struct connections { std::map<std::string, std::unique_ptr<cpr::Session>> open; std::mutex lock; };
        auto shared = std::make_shared<connections>();
        return [shared, user_agent = std::move(user_agent)](const web_request& request, const std::function<bool()>& cancelled)
        {
            const auto host_end = request.url.find('/', request.url.find("://") + 3);
            const auto host = request.url.substr(0, host_end) + (request.head ? " head" : "");
            cpr::Session* session;
            {
                std::lock_guard lock(shared->lock);
                auto& slot = shared->open[host];
                if (!slot) slot = std::make_unique<cpr::Session>();
                session = slot.get();
            }
            session->SetUrl(cpr::Url{request.url});
            cpr::Header header{{"User-Agent", user_agent}, {"Accept", request.accept.empty() ? "application/json" : request.accept}};
            if (!request.token.empty()) header["Authorization"] = "Bearer " + request.token;
            if (!request.body.empty()) header["Content-Type"] = request.body.starts_with('{') ? "application/json" : "application/x-www-form-urlencoded";
            session->SetHeader(header);
            session->SetRedirect(cpr::Redirect{false});
            session->SetConnectTimeout(cpr::ConnectTimeout{5000});
            session->SetTimeout(cpr::Timeout{request.timeout_ms});
            session->SetProgressCallback(cpr::ProgressCallback{[&](auto, auto got, auto, auto, auto) { return !cancelled() && got < static_cast<decltype(got)>(largest_answer); }});
            if (!request.body.empty()) session->SetBody(cpr::Body{request.body});
            const auto r = request.head ? session->Head() : request.body.empty() ? session->Get() : session->Post();
            session->SetProgressCallback(cpr::ProgressCallback{[](auto, auto, auto, auto, auto) { return true; }});
            web_reply out;
            if (r.error) return out;
            out.status = r.status_code;
            out.text = r.text;
            if (const auto at = r.header.find("Retry-After"); at != r.header.end()) out.retry_after = std::atoi(at->second.c_str());
            if (const auto at = r.header.find("Location"); at != r.header.end()) out.location = at->second;
            if (const auto at = r.header.find(request.head ? "Content-Type" : "X-Relay-Reason"); at != r.header.end()) out.reason = at->second;
            return out;
        };
    }

    live_web::~live_web() { if (suggestions.valid()) suggestions.wait(); }

    void live_web::begin(profile_store* saved_data, options next, std::function<bool()> stop)
    {
        if (suggestions.valid()) suggestions.wait();
        suggestions = {};
        expected.clear();
        store = saved_data;
        wanted = std::move(next);
        cancelled = std::move(stop);
        film_down = backup = false;
        if (wanted.fresh || recent.size() > 64) recent.clear();
        epoch = json::object();
        try { if (store) epoch = store->get("generation", "cache"); }
        catch (...) {}
    }

    void live_web::rest()
    {
        if (suggestions.valid()) suggestions.wait();
        suggestions = {};
        recent.clear();
        store = nullptr;
        cancelled = [] { return false; };
    }

    void live_web::check() const { if (cancelled()) throw unavailable("cancelled"); }

    void live_web::wait(double seconds) const
    {
        const auto until = std::chrono::steady_clock::now() + std::chrono::duration<double>(std::clamp(seconds, 0., 90.));
        while (true)
        {
            check();
            const auto left = until - std::chrono::steady_clock::now();
            if (left <= 0s) return;
            std::this_thread::sleep_for(std::min<std::chrono::duration<double>>(left, 100ms));
        }
    }

    void live_web::turn(const std::string& service, double spacing, int per_minute, int cost)
    {
        check();
        double seconds = spacing;
        if (store) try { seconds = store->take_turn(service, spacing, per_minute, cost); } catch (...) {}
        wait(seconds);
    }

    json live_web::saved(const std::string& key)
    {
        if (const auto at = recent.find(key); at != recent.end()) return at->second;
        if (wanted.fresh || !store || wanted.cache_hours <= 0) return {};
        try
        {
            const auto entry = store->get("cache", key);
            const auto expires = entry.value("expires", int64_t{}), fetched = entry.value("fetched", int64_t{});
            if (std::min<int64_t>(expires, fetched + int64_t{wanted.cache_hours} * 3600) > std::time(nullptr)) return entry.at("catalog");
        }
        catch (...) {}
        return {};
    }

    void live_web::save(const std::string& key, const json& value, bool empty)
    {
        if (wanted.fresh || !store || wanted.cache_hours <= 0) recent[key] = value;
        if (!store || wanted.cache_hours <= 0) return;
        try { store->put_catalog(key, value, std::time(nullptr) + (empty ? 300 : wanted.cache_hours * 3600), epoch); }
        catch (...) {}      // the answer is still used, only not kept
    }

    void live_web::note(const std::string& service, const std::string& state, int retry_after)
    {
        const auto now = static_cast<int64_t>(std::time(nullptr));
        auto& last = states[service];
        if (last.first == state && now - last.second < 60) return;
        last = {state, now};
        json entry{{"state", state}, {"time", now}, {"retry_after", retry_after ? json(retry_after) : json(nullptr)}};
        try { if (store) store->save("service-status", "global", {{service, std::move(entry)}}); }
        catch (...) {}
    }

    // One request, tried again once when the service asks for patience.
    web_reply live_web::ask(const std::string& service, const web_request& request)
    {
        for (int attempt = 0;; ++attempt)
        {
            check();
            const auto reply = send(request, cancelled);
            check();
            if (reply.status == 429)
            {
                const auto seconds = std::clamp(reply.retry_after ? reply.retry_after : 60, 1, 300);
                note(service, "Rate limited", seconds);
                if (service == "anilist" && store) try { store->hold_anilist(seconds); } catch (...) {}
                if (attempt || seconds > 65) throw unavailable(service + " is busy");
                wait(seconds);
                continue;
            }
            note(service, reply.status >= 200 && reply.status < 400 ? "OK" : reply.reason == "not-configured" ? "Not configured" :
                reply.status == 404 || reply.status == 400 || reply.status == 410 ? "OK" : reply.status == 0 || reply.status >= 500 ? "Unreachable" : "Rejected");
            return reply;
        }
    }

    json live_web::answer(const std::string& service, const web_request& request)
    {
        const auto reply = ask(service, request);
        if (reply.status == 404 || reply.status == 400) return {};
        if (reply.status != 200) throw unavailable(service + " did not answer");
        auto out = json::parse(reply.text, nullptr, false);
        if (out.is_discarded()) throw unavailable(service + " gave an unexpected answer");
        return out;
    }

    // AniList ----------------------------------------------------------------------

    json live_web::anilist(const std::string& query, const json& variables, int cost)
    {
        for (int waited = 0; store;)      // another window was told to wait
        {
            double until = 0;
            try { until = store->get("rate-limit", "anilist").value("until", 0.); } catch (...) { break; }
            const auto left = until - static_cast<double>(std::time(nullptr));
            if (left <= 0 || left > 300) break;
            if (left > 65 || ++waited > 2) throw unavailable("AniList is busy");
            wait(left);
        }
        turn("anilist", .1, 25, cost);      // of the 30 it allows, some are left for the list updates
        web_request request;
        request.url = "https://graphql.anilist.co";
        request.body = json{{"query", query}, {"variables", variables}}.dump(-1, ' ', false, json::error_handler_t::replace);
        const auto data = child(answer("anilist", request), "data");
        if (!data.is_object()) throw unavailable("AniList did not answer");
        return data;
    }

    std::vector<std::vector<anime_ref>> live_web::search_anime(const std::vector<std::string>& queries)
    {
        std::vector<std::vector<anime_ref>> out(queries.size());
        std::vector<size_t> missing;
        for (size_t i = 0; i < queries.size(); ++i)
        {
            const auto ids = saved("anilist-search/" + queries[i]);
            bool complete = ids.is_array();
            if (complete)
                for (const auto& id : ids)
                {
                    const auto entry = recognition::read_anime(saved("anilist-media/" + id.dump()));
                    if (!entry) { complete = false; break; }
                    out[i].push_back(entry);
                }
            if (!complete) { out[i].clear(); missing.push_back(i); }
        }
        for (size_t from = 0; from < missing.size(); from += 5)
        {
            const std::vector<size_t> part(missing.begin() + static_cast<ptrdiff_t>(from), missing.begin() + static_cast<ptrdiff_t>(std::min(from + 5, missing.size())));
            std::string names, searches;
            json variables = json::object();
            for (size_t k = 0; k < part.size(); ++k)
            {
                names += std::format("{}$q{}:String", k ? "," : "", k);
                searches += std::format("q{0}:Page(perPage:10){{media(search:$q{0},type:ANIME){{{1}}}}} ", k, media_fields);
                variables[std::format("q{}", k)] = queries[part[k]];
            }
            const auto data = anilist("query(" + names + "){" + searches + "}", variables, static_cast<int>(part.size()));
            for (size_t k = 0; k < part.size(); ++k)
            {
                const auto& media = child(child(data, std::format("q{}", k).c_str()), "media");
                if (!media.is_array()) throw unavailable("AniList did not answer");
                auto ids = json::array();
                for (const auto& m : media)
                    if (auto entry = recognition::read_anime(m))
                    {
                        ids.push_back(entry->id);
                        save("anilist-media/" + std::to_string(entry->id), m, false);
                        out[part[k]].push_back(std::move(entry));
                    }
                save("anilist-search/" + queries[part[k]], ids, ids.empty());
            }
        }
        return out;
    }

    std::vector<anime_ref> live_web::anime_by_id(const std::vector<int>& ids)
    {
        std::map<int, anime_ref> found;
        auto missing = json::array();
        for (const auto id : ids)
        {
            const auto entry = saved("anilist-media/" + std::to_string(id));
            if (entry.is_null()) missing.push_back(id);
            else if (auto m = recognition::read_anime(entry)) found[id] = std::move(m);     // false: AniList has no such entry
        }
        for (size_t from = 0; from < missing.size(); from += 50)
        {
            const json part(std::vector<json>(missing.begin() + static_cast<ptrdiff_t>(from), missing.begin() + static_cast<ptrdiff_t>(std::min(from + 50, missing.size()))));
            const auto data = anilist(std::format("query($ids:[Int]){{Page(perPage:50){{media(id_in:$ids,type:ANIME){{{}}}}}}}", media_fields), {{"ids", part}}, 1);
            const auto& media = child(child(data, "Page"), "media");
            if (!media.is_array()) throw unavailable("AniList did not answer");
            for (const auto& m : media)
                if (auto entry = recognition::read_anime(m))
                {
                    save("anilist-media/" + std::to_string(entry->id), m, false);
                    found[entry->id] = std::move(entry);
                }
            for (const auto& id : part) if (!found.contains(id.get<int>())) save("anilist-media/" + id.dump(), false, false);
        }
        std::vector<anime_ref> out;
        for (const auto id : ids) if (const auto at = found.find(id); at != found.end() && at->second) out.push_back(at->second);
        return out;
    }

    std::map<int, std::vector<std::string>> live_web::anime_episodes(const std::vector<int>& ids)
    {
        std::map<int, std::vector<std::string>> out;
        auto missing = json::array();
        const auto read = [&](int id, const json& titles) { auto& list = out[id]; for (const auto& t : titles) if (t.is_string()) list.push_back(t.get<std::string>()); };
        for (const auto id : ids)
            if (const auto titles = saved("anilist-episodes/" + std::to_string(id)); titles.is_array()) read(id, titles);
            else missing.push_back(id);
        for (size_t from = 0; from < missing.size(); from += 50)
        {
            const json part(std::vector<json>(missing.begin() + static_cast<ptrdiff_t>(from), missing.begin() + static_cast<ptrdiff_t>(std::min(from + 50, missing.size()))));
            const auto data = anilist("query($ids:[Int]){Page(perPage:50){media(id_in:$ids,type:ANIME){id streamingEpisodes{title}}}}", {{"ids", part}}, 1);
            for (const auto& id : part)
            {
                auto titles = json::array();
                for (const auto& m : child(child(data, "Page"), "media"))
                    if (child(m, "id") == id) for (const auto& e : child(m, "streamingEpisodes")) if (const auto title = text(e, "title"); !title.empty()) titles.push_back(title);
                save("anilist-episodes/" + id.dump(), titles, false);
                read(id.get<int>(), titles);
            }
        }
        return out;
    }

    // Kitsu ------------------------------------------------------------------------

    static web_request kitsu_request(const std::string& query)
    {
        web_request request;
        request.url = "https://kitsu.io/api/edge/anime?filter%5Btext%5D=" + encode(query) +
            "&page%5Blimit%5D=8&fields%5Banime%5D=canonicalTitle%2Cmappings&include=mappings&fields%5Bmappings%5D=externalSite%2CexternalId";
        request.accept = "application/vnd.api+json";
        return request;
    }

    std::vector<int> live_web::read_suggestions(const web_reply& reply)
    {
        const auto data = json::parse(reply.text, nullptr, false);
        std::map<std::string, std::string> known;
        for (const auto& row : child(data, "included")) if (text(child(row, "attributes"), "externalSite") == "anilist/anime") known[text(row, "id")] = text(child(row, "attributes"), "externalId");
        std::vector<int> out;
        for (const auto& row : child(data, "data"))
            for (const auto& mapping : child(child(child(row, "relationships"), "mappings"), "data"))
                if (const auto at = known.find(text(mapping, "id")); at != known.end())
                    if (const auto id = std::atoi(at->second.c_str()); id > 0) { out.push_back(id); break; }
        return out;
    }

    void live_web::expect_suggestions(const std::string& query)
    {
        if (query.empty() || query == expected || suggestions.valid() || !saved("kitsu/" + query).is_null()) return;
        expected = query;
        suggestions = std::async(std::launch::async, [send = send, request = kitsu_request(query), stop = cancelled] { return send(request, stop); });
    }

    // Only a helper: when it does not answer, the search goes on without it.
    std::vector<int> live_web::suggest_anime(const std::string& query)
    {
        const auto key = "kitsu/" + query;
        if (const auto ids = saved(key); ids.is_array()) return ids.get<std::vector<int>>();
        web_reply reply;
        if (suggestions.valid())
        {
            reply = suggestions.get();
            if (query != expected) reply = {};
        }
        if (!reply.status)
        {
            check();
            reply = send(kitsu_request(query), cancelled);
        }
        expected.clear();
        check();
        if (reply.status != 200 && reply.status != 400 && reply.status != 404) return {};
        const auto ids = reply.status == 200 ? read_suggestions(reply) : std::vector<int>{};
        save(key, ids, ids.empty());
        return ids;
    }

    // Films and shows ----------------------------------------------------------------

    json live_web::film(const std::string& path)
    {
        if (backup) return backup_film(path);
        const auto at = path.find("?query=");
        if (at != std::string::npos && decode(std::string_view(path).substr(at + 7, path.find('&', at) - at - 7)).size() > 180) return json::object();
        const auto key = "film" + path;
        if (auto known = saved(key); !known.is_null()) return known;
        const bool own = !wanted.tmdb_key.empty();
        web_request request;
        request.url = (own ? "https://api.themoviedb.org/3" : "https://mpv-anilist-login.si-based.workers.dev/metadata") + path;
        request.token = wanted.tmdb_key;
        const bool episode = path.find("/episode/") != std::string::npos;
        if (own && at == std::string::npos && !episode) request.url += "?append_to_response=external_ids,alternative_titles";
        json out;
        try
        {
            turn(own ? "tmdb" : "tmdb-relay", .05, own ? 0 : 29);
            out = answer(own ? "tmdb" : "tmdb-relay", request);
        }
        catch (const unavailable&)
        {
            check();
            film_down = true;
            throw;
        }
        if (!out.is_object()) out = json::object();
        else if (own && at != std::string::npos)
        {
            json rows = json::array();
            for (const auto& row : child(out, "results")) if (rows.size() < 10) rows.push_back(shape_film(row));
            out = {{"results", std::move(rows)}};
        }
        else if (own && !episode) out = shape_film(out);
        else if (own) out = {{"name", text(out, "name")}, {"still_path", child(out, "still_path")}, {"runtime", child(out, "runtime")}};
        save(key, out, out.empty() || (at != std::string::npos && child(out, "results").empty()));
        return out;
    }

    json live_web::tvmaze(const std::string& path)
    {
        const auto key = "tvmaze" + path;
        if (auto known = saved(key); !known.is_null()) return known;
        turn("tvmaze", .5);
        web_request request;
        request.url = "https://api.tvmaze.com" + path;
        auto out = answer("tvmaze", request);
        if (out.is_null()) out = json::object();
        save(key, out, out.empty());
        return out;
    }

    // Films on Wikidata, in the film service's shape. A film with many articles about it is a known one.
    json live_web::wikidata(const std::string& query)
    {
        const auto key = "wikidata/" + query;
        if (auto known = saved(key); !known.is_null()) return known;
        const std::string base = "https://www.wikidata.org/w/api.php?format=json&";
        const bool by_id = std::regex_match(query, std::regex(R"(Q[1-9]\d{0,9})"));
        std::string ids = query;
        web_request request;
        if (!by_id)
        {
            turn("wikidata", .5);
            request.url = base + "action=wbsearchentities&language=en&uselang=en&type=item&limit=12&search=" + encode(query);
            const auto found = answer("wikidata", request);
            ids.clear();
            for (const auto& row : child(found, "search")) if (const auto id = text(row, "id"); !id.empty()) ids += (ids.empty() ? "" : "|") + id;
        }
        json out = json::array();
        if (!ids.empty())
        {
            turn("wikidata", .5);
            request.url = base + "action=wbgetentities&props=labels%7Caliases%7Cclaims%7Csitelinks&languages=en&ids=" + encode(ids);
            const auto found = answer("wikidata", request);
            const auto& entities = child(found, "entities");
            for (size_t from = 0; from < ids.size();)
            {
                const auto end = std::min(ids.find('|', from), ids.size());
                const auto id = ids.substr(from, end - from);
                from = end + 1;
                const auto& item = child(entities, id.c_str());
                const auto values = [&](const char* property)
                {
                    std::vector<json> result;
                    for (const auto& statement : child(child(item, "claims"), property))
                        if (text(statement, "rank") != "deprecated") result.push_back(child(child(child(statement, "mainsnak"), "datavalue"), "value"));
                    return result;
                };
                const auto kinds = values("P31");
                const bool cartoon = std::any_of(kinds.begin(), kinds.end(), [](const auto& v) { return text(v, "id") == "Q202866" || text(v, "id") == "Q20650540" || text(v, "id") == "Q29168811"; });
                if (!cartoon && std::none_of(kinds.begin(), kinds.end(), [](const auto& v) { return text(v, "id") == "Q11424" || text(v, "id") == "Q24869"; })) continue;
                std::string date;
                for (const auto& v : values("P577")) if (const auto time = text(v, "time"); time.size() > 11 && (date.empty() || time.substr(1, 10) < date)) date = time.substr(1, 10);
                json film{{"source", "wikidata"}, {"id", std::atoi(id.c_str() + 1)}, {"title", text(child(child(item, "labels"), "en"), "value")}, {"release_date", date},
                    {"vote_count", 40 * child(item, "sitelinks").size()}, {"link", "https://www.wikidata.org/wiki/" + id}, {"alternative_titles", json::array()}, {"genre_ids", json::array()}};
                if (cartoon) film["genre_ids"].push_back(16);
                for (const auto& v : values("P1476")) if (const auto title = text(v, "text"); !title.empty()) { film["original_title"] = title; film["original_language"] = text(v, "language"); break; }
                for (const auto& alias : child(child(item, "aliases"), "en")) if (const auto name = text(alias, "value"); !name.empty()) film["alternative_titles"].push_back(name);
                for (const auto& v : values("P2047")) if (const auto minutes = std::atof(text(v, "amount").c_str()); minutes > 0 && text(v, "unit").ends_with("Q7727")) { film["runtime"] = minutes; break; }
                for (const auto& v : values("P345")) if (v.is_string()) { film["imdb_id"] = v; break; }
                if (!film["title"].get_ref<const std::string&>().empty()) out.push_back(std::move(film));
            }
        }
        save(key, out, out.empty());
        return out;
    }

    // The same questions as film(), answered by TVmaze for shows and Wikidata for films.
    json live_web::backup_film(const std::string& path)
    {
        static const std::regex search(R"(/search/(movie|tv)\?query=([^&]+)(?:&(?:year|first_air_date_year)=(\d{4}))?)"),
            entry(R"(/(movie|tv)/(\d+))"), episode(R"(/tv/(\d+)/season/(\d+)/episode/(\d+))");
        std::smatch m;
        if (std::regex_match(path, m, search))
        {
            json rows = json::array();
            const auto query = m[2].str();
            if (m[1] == "tv") { for (const auto& row : tvmaze("/search/shows?q=" + query)) if (rows.size() < 10) rows.push_back(shape_tvmaze(child(row, "show"))); }
            else rows = wikidata(decode(query));
            if (const auto year = std::atoi(m[3].str().c_str()))
                std::erase_if(rows.get_ref<json::array_t&>(), [&](const json& row)
                {
                    const auto date = text(row, "release_date") + text(row, "first_air_date");
                    return std::abs(std::atoi(date.substr(0, 4).c_str()) - year) > 1;
                });
            return {{"results", std::move(rows)}};
        }
        if (std::regex_match(path, m, entry))
        {
            if (m[1] == "tv") { const auto show = tvmaze("/shows/" + m[2].str() + "?embed=akas"); return show.empty() ? json::object() : shape_tvmaze(show); }
            const auto rows = wikidata("Q" + m[2].str());
            return rows.empty() ? json::object() : rows[0];
        }
        if (std::regex_match(path, m, episode))
        {
            const auto found = tvmaze("/shows/" + m[1].str() + "/episodebynumber?season=" + m[2].str() + "&number=" + m[3].str());
            if (found.empty()) return json::object();
            return {{"name", text(found, "name")}, {"runtime", child(found, "runtime")}, {"still", text(child(found, "image"), "original")}};
        }
        return json::object();
    }

    // Music --------------------------------------------------------------------------

    json live_web::music(const std::string& what, const std::string& query, int limit)
    {
        return music_entry(what + "/?query=" + encode(query) + "&limit=" + std::to_string(limit));
    }

    json live_web::music_entry(const std::string& path)
    {
        const auto key = "music/" + path;
        if (auto known = saved(key); !known.is_null()) return known;
        json out;
        for (int attempt = 0;; ++attempt)
        {
            turn("musicbrainz", 1.1);
            web_request request;
            request.url = "https://musicbrainz.org/ws/2/" + path + (path.find('?') == std::string::npos ? "?" : "&") + "fmt=json";
            request.timeout_ms = 12000;
            const auto reply = ask("musicbrainz", request);
            if (reply.status == 503 && !attempt) { wait(2); continue; }      // its way to ask for a slower pace
            if (reply.status == 400 || reply.status == 404) { out = json::object(); break; }
            out = json::parse(reply.text, nullptr, false);
            if (reply.status != 200 || out.is_discarded()) throw unavailable("MusicBrainz did not answer");
            break;
        }
        save(key, out, out.empty() || out.value("count", 1) == 0);
        return out;
    }

    json live_web::acoustid(const std::string& client, const std::string& fingerprint, int duration)
    {
        turn("acoustid", .5);
        web_request request;
        request.url = "https://api.acoustid.org/v2/lookup";
        request.body = "client=" + encode(client) + "&meta=recordings%20releasegroups&duration=" + std::to_string(duration) + "&fingerprint=" + encode(fingerprint);
        const auto out = answer("acoustid", request);
        if (text(out, "status") != "ok") throw unavailable("AcoustID rejected the lookup. Check your key and try again.");
        return out;
    }

    std::string live_web::cover_art(const std::string& group, const std::string& id)
    {
        const auto key = "cover/" + group + "/" + id;
        if (const auto known = saved(key); known.is_string()) return known.get<std::string>();
        auto address = "https://coverartarchive.org/" + group + "/" + id + "/front-250";
        std::string found;
        static const std::regex allowed(R"(https?://((?:[a-z0-9-]+\.)*(?:archive|coverartarchive)\.org)(/[^#]*)(?:#.*)?)", std::regex::icase);
        for (int hop = 0; hop < 4; ++hop)
        {
            web_request request;
            request.url = address;
            request.head = true;
            request.accept = "image/*";
            request.timeout_ms = 10000;
            const auto reply = ask("cover-art", request);
            if (reply.status == 200) { if (reply.reason.starts_with("image/")) found = address; break; }
            if (reply.status == 404 || reply.status == 410) break;
            if (reply.status < 300 || reply.status >= 400 || reply.location.empty()) throw unavailable("the Cover Art Archive did not answer");
            std::smatch target;
            if (!std::regex_match(reply.location, target, allowed)) break;
            address = "https://" + target[1].str() + target[2].str();
        }
        save(key, found, found.empty());
        return found;
    }
}
