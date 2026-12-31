// SPDX-License-Identifier: AGPL-3.0-or-later
// The internet side of recognition, driven by made-up answers instead of the real services.
#include "mpv_rich_presence/live_web.hpp"

#include <chrono>
#include <filesystem>
#include <iostream>

using namespace mpvrp;
using nlohmann::json;

static int failed = 0;
#define CHECK(condition) do { if (!(condition)) { ++failed; std::cerr << __FILE__ << ':' << __LINE__ << ": " #condition "\n"; } } while (false)

namespace
{
    struct fake
    {
        std::vector<web_request> asked;
        std::function<web_reply(const web_request&)> reply;
        std::mutex lock;
        transport send() { return [this](const web_request& r, const std::function<bool()>&) { std::lock_guard hold(lock); asked.push_back(r); return reply(r); }; }
        size_t count(const std::string& part) const { size_t n = 0; for (const auto& r : asked) n += r.url.find(part) != std::string::npos; return n; }
    };
    json media(int id, const std::string& name)
    {
        return {{"id", id}, {"idMal", id + 1}, {"title", {{"romaji", name}, {"english", nullptr}, {"native", nullptr}}}, {"format", "TV"}, {"episodes", 12},
            {"duration", 24}, {"popularity", 100}, {"averageScore", 80}, {"startDate", {{"year", 2020}}}, {"seasonYear", 2020}, {"synonyms", json::array()},
            {"coverImage", {{"large", "https://example.test/a.jpg"}}}, {"relations", {{"edges", json::array()}}}, {"status", "FINISHED"}};
    }
    web_reply good(const json& value) { return {200, value.dump()}; }
    template <class F> bool refuses(F&& f) { try { f(); return false; } catch (const recognition::unavailable&) { return true; } }
    double seconds(std::chrono::steady_clock::time_point since) { return std::chrono::duration<double>(std::chrono::steady_clock::now() - since).count(); }
}

int main()
{
    const auto dir = std::filesystem::temp_directory_path() / ("mpvrp-lookup-" + std::to_string(std::chrono::steady_clock::now().time_since_epoch().count()));
    std::filesystem::create_directories(dir);
    const auto never = [] { return false; };
    {
        profile_store store(dir / "a.sqlite3"), other(dir / "a.sqlite3");

        // Windows share one place in line, and a limit per minute.
        CHECK(store.take_turn("line", 1) < .2);
        CHECK(other.take_turn("line", 1) > .7);
        for (int i = 0; i < 3; ++i) CHECK((i % 2 ? store : other).take_turn("minute", 0, 3) < 1);
        CHECK(store.take_turn("minute", 0, 3) > 55);
        CHECK(store.take_turn("five", 0, 25, 5) < 1);
        store.put("rate", "wrong clock", {{"next", 9e12}, {"times", {9e12}}});
        CHECK(store.take_turn("wrong clock", 1, 5) < 1);

        // Several searches travel together, and the next window needs no request at all.
        fake net;
        net.reply = [](const web_request& r)
        {
            const auto body = json::parse(r.body);
            json data;
            for (const auto& [name, value] : body["variables"].items())
                if (name == "ids")
                {
                    data["Page"]["media"] = json::array();
                    for (const auto& id : value) if (id != 404) data["Page"]["media"].push_back(media(id, "By id"));
                }
                else data[name]["media"] = value == "nothing" ? json::array() : json::array({media(7, "Seven")});
            return good({{"data", data}});
        };
        live_web web(net.send());
        web.begin(&store, {}, never);
        auto found = web.search_anime({"seven", "nothing"});
        CHECK(net.asked.size() == 1 && found.size() == 2 && found[0].size() == 1 && found[1].empty());
        CHECK(found[0][0]->id == 7 && found[0][0]->mal == 8 && found[0][0]->rating == 80 && found[0][0]->cover == "https://example.test/a.jpg");
        live_web second(net.send());
        second.begin(&other, {}, never);
        found = second.search_anime({"seven", "nothing"});
        CHECK(net.asked.size() == 1 && found[0].size() == 1 && found[1].empty());
        CHECK(second.anime_by_id({7})[0]->id == 7 && net.asked.size() == 1);
        CHECK(second.anime_by_id({7, 9, 404}).size() == 2 && net.asked.size() == 2);
        CHECK(second.anime_by_id({404}).empty() && net.asked.size() == 2);        // known not to exist
        second.begin(&other, {24, true, {}}, never);
        second.search_anime({"seven"});
        second.search_anime({"seven"});
        CHECK(net.asked.size() == 3);           // a fresh lookup asks again, but only once

        // An answer that arrives after the saved data was cleared is not saved.
        second.begin(&other, {}, never);
        store.put("generation", "cache", {{"id", "new"}});
        second.search_anime({"late"});
        CHECK(store.get("cache", "anilist-search/late").empty());

        // Busy for a moment: wait and ask again. Busy for long: give up, and tell the other windows.
        int busy = 1;
        net.asked.clear();
        const auto normal = net.reply;
        net.reply = [&](const web_request& r) { if (busy-- > 0) { web_reply wait{429}; wait.retry_after = 1; return wait; } return normal(r); };
        web.begin(&store, {}, never);
        const auto start = std::chrono::steady_clock::now();
        CHECK(web.search_anime({"patience"})[0].size() == 1 && seconds(start) >= .9);
        net.reply = [&](const web_request&) { web_reply wait{429}; wait.retry_after = 200; return wait; };
        CHECK(refuses([&] { web.search_anime({"much later"}); }));
        const auto before = net.asked.size();
        second.begin(&other, {}, never);
        CHECK(refuses([&] { second.search_anime({"other window"}); }) && net.asked.size() == before);
        store.put("rate-limit", "anilist", json::object());

        // Offline, broken and wrong answers are all "try later", never a crash and never saved.
        for (const auto& bad : {web_reply{0}, web_reply{500, "{}"}, web_reply{200, "<html>"}, web_reply{200, "[]"}, web_reply{200, R"({"data":null})"}, web_reply{403, "{}"}})
        {
            net.reply = [&](const web_request&) { return bad; };
            web.begin(&store, {}, never);
            CHECK(refuses([&] { web.search_anime({"broken"}); }));
        }
        CHECK(store.get("cache", "anilist-search/broken").empty());

        // The next file stops a wait at once.
        bool stop = false;
        net.reply = [&](const web_request&) { stop = true; web_reply wait{429}; wait.retry_after = 50; return wait; };
        store.put("rate-limit", "anilist", json::object());
        web.begin(&store, {}, [&] { return stop; });
        const auto cancelled_at = std::chrono::steady_clock::now();
        CHECK(refuses([&] { web.search_anime({"changed file"}); }) && seconds(cancelled_at) < 1);
        store.put("rate-limit", "anilist", json::object());
    }
    {
        profile_store store(dir / "b.sqlite3");
        fake net;
        live_web web(net.send());

        // Kitsu only gives AniList ids, starts early, and is never needed.
        net.reply = [](const web_request&)
        {
            return good(json::parse(R"({"data":[{"id":"1","relationships":{"mappings":{"data":[{"id":"5"},{"id":"6"}]}}},{"id":"2"}],
                "included":[{"id":"5","attributes":{"externalSite":"thetvdb","externalId":"99"}},{"id":"6","attributes":{"externalSite":"anilist/anime","externalId":"21"}}]})"));
        };
        web.begin(&store, {}, never);
        web.expect_suggestions("one piece");
        CHECK(web.suggest_anime("one piece") == std::vector<int>{21} && net.asked.size() == 1);
        CHECK(web.suggest_anime("one piece") == std::vector<int>{21} && net.asked.size() == 1);
        CHECK(net.asked[0].url.find("filter%5Btext%5D=one%20piece&") != std::string::npos);
        net.reply = [](const web_request&) { return web_reply{503}; };
        CHECK(web.suggest_anime("down").empty() && store.get("cache", "kitsu/down").empty());

        // The film relay, then TVmaze and Wikidata when it is away.
        net.asked.clear();
        net.reply = [](const web_request& r) { return r.url.find("/movie/5") != std::string::npos ? web_reply{404} : good({{"results", {{{"id", 1}, {"title", "Heat"}}}}}); };
        web.begin(&store, {}, never);
        CHECK(web.film("/search/movie?query=Heat")["results"].size() == 1);
        CHECK(web.film("/search/movie?query=Heat")["results"].size() == 1 && net.asked.size() == 1);
        CHECK(net.asked[0].token.empty() && net.asked[0].url.find("workers.dev/metadata/search/movie?query=Heat") != std::string::npos);
        CHECK(web.film("/movie/5").empty());
        CHECK(web.film("/search/movie?query=" + std::string(200, 'a')).empty() && net.asked.size() == 2);
        net.reply = [](const web_request& r)
        {
            if (r.url.find("workers.dev") != std::string::npos) { web_reply off{503}; off.reason = "not-configured"; return off; }
            if (r.url.find("/search/shows") != std::string::npos)
                return good(json::parse(R"([{"show":{"id":3,"name":"Lost","type":"Scripted","language":"English","premiered":"2004-09-22","weight":95,"genres":["Drama"],"externals":{"imdb":"tt0411008"},
                    "network":{"name":"ABC","country":{"code":"US"}},"averageRuntime":45,"url":"https://www.tvmaze.com/shows/3","image":{"original":"https://static.tvmaze.com/a/b.jpg"}}},{"show":null}])"));
            if (r.url.find("wbsearchentities") != std::string::npos) return good(json::parse(R"({"search":[{"id":"Q1"},{"id":"Q2"}]})"));
            return good(json::parse(R"({"entities":{"Q1":{"labels":{"en":{"value":"Heat"}},"aliases":{},"sitelinks":{"a":{},"b":{}},"claims":{"P31":[{"mainsnak":{"datavalue":{"value":{"id":"Q11424"}}}}],
                "P577":[{"mainsnak":{"datavalue":{"value":{"time":"+1995-12-15T00:00:00Z"}}}}],"P345":[{"mainsnak":{"datavalue":{"value":"tt0113277"}}}]}},"Q2":{"labels":{"en":{"value":"heat"}},"claims":{}}}})"));
        };
        web.begin(&store, {}, never);
        CHECK(refuses([&] { web.film("/search/tv?query=Lost"); }) && web.film_down);
        CHECK(store.get("service-status", "global")["tmdb-relay"]["state"] == "Not configured");
        web.backup = true;
        auto rows = web.film("/search/tv?query=Lost")["results"];
        CHECK(rows.size() >= 1 && rows[0]["name"] == "Lost" && rows[0]["origin_country"][0] == "US" && rows[0]["cover"] == "https://static.tvmaze.com/a/b.jpg" && rows[0]["source"] == "tvmaze");
        CHECK(web.film("/search/tv?query=Lost&first_air_date_year=1990")["results"].empty());
        rows = web.film("/search/movie?query=Heat")["results"];
        CHECK(rows.size() == 1 && rows[0]["release_date"] == "1995-12-15" && rows[0]["imdb_id"] == "tt0113277");

        // A key of the user's own goes to TMDB, in the same shape as the relay.
        profile_store own(dir / "c.sqlite3");
        net.asked.clear();
        net.reply = [](const web_request&) { return good(json::parse(R"({"id":4,"name":"Dark","original_name":"Dark","first_air_date":"2017-12-01","overview":"long","external_ids":{"imdb_id":"tt5753856"},
            "alternative_titles":{"results":[{"title":"Oscuridad"}]}})")); };
        web.begin(&own, {24, false, "secret"}, never);
        const auto show = web.film("/tv/4");
        CHECK(net.asked[0].token == "secret" && net.asked[0].url.starts_with("https://api.themoviedb.org/3/tv/4?") && net.asked[0].url.find("secret") == std::string::npos);
        CHECK(show["original_title"] == "Dark" && show["imdb_id"] == "tt5753856" && show["alternative_titles"][0] == "Oscuridad" && !show.contains("overview"));

        // Covers: only the archive's own addresses are followed.
        net.reply = [](const web_request& r)
        {
            web_reply out{302};
            if (r.url.find("ia800.us.archive.org") != std::string::npos) { out.status = 200; out.reason = "image/jpeg"; }
            else out.location = r.url.find("/bad/") != std::string::npos ? "https://archive.org.example.test/x.jpg" : "http://ia800.us.archive.org/x.jpg";
            return out;
        };
        CHECK(web.cover_art("release", "good") == "https://ia800.us.archive.org/x.jpg");
        CHECK(web.cover_art("release", "bad/bad").empty());
        CHECK(net.count("example.test") == 0);

        // Nothing is kept when saving is off.
        net.reply = [](const web_request&) { return good({{"count", 0}, {"recordings", json::array()}}); };
        web.begin(&own, {0, false, {}}, never);
        web.music("recording", "recording:\"a b\"", 3);
        CHECK(own.get("cache", "music/recording/?query=recording%3A%22a%20b%22&limit=3").empty());
        own.trim_catalog(1);
        CHECK(own.record_counts().value("cache", 0) <= 1);
        web.rest();
    }
    std::error_code ignored;
    std::filesystem::remove_all(dir, ignored);
    std::cout << (failed ? "lookup tests failed\n" : "lookup tests passed\n");
    return failed != 0;
}
