// SPDX-License-Identifier: AGPL-3.0-or-later
// Reads one case per line and prints what the plugin would make of it. The services are stand-ins.
#include "fixture_web.hpp"
#include "mpv_rich_presence/media_lookup.hpp"

#include <iostream>

using nlohmann::json;
using namespace mpvrp;

static json run(const json& test, recognition::title_list& titles)
{
    fixture_web net;
    net.anime = test.at("default_page");
    for (const auto& [id, entry] : test.at("by_id").items()) net.hidden_anime.push_back(entry);
    const auto hits = test.value("hits", json::object());
    net.movies = hits.value("tmdb-movie", json::array());
    net.shows = hits.value("tmdb-tv", json::array());
    net.tvmaze = hits.value("tvmaze", json::array());
    for (const auto& song : hits.value("musicbrainz", json::array()))
        net.recordings.push_back({{"id", song["id"]}, {"title", song["name"]}, {"length", song["duration_ms"]}, {"artist-credit", json::array({{{"name", song["artist"]}, {"joinphrase", ""}}})},
            {"releases", json::array({{{"id", "release"}, {"title", song["album"]}, {"release-group", {{"id", "group"}, {"title", song["album"]}}}}})}});
    for (const auto& song : hits.value("acoustid", json::array()))
        net.acoustid.push_back({{"score", song["score"]}, {"recordings", json::array({{{"id", song["id"]}, {"title", song["name"]}, {"artists", json::array({{{"name", song["artist"]}}})}}})}});
    if (test.value("anime_offline", false)) net.down = {"anilist", "metadata", "tvmaze", "wikidata"};

    const auto tags = test.value("tags", json::object());
    lookup_job job;
    job.name = test.at("filename");
    const auto folder = test.value("folder", std::string{});
    job.path = "Z:/no such folder/" + (folder.empty() ? "" : folder + "/") + job.name;
    job.title = tags.value("title", job.name);
    job.embedded_title = tags.value("title", std::string{});
    job.video = test.at("video");
    job.seconds = test.at("duration");
    if (!job.video)
    {
        job.track_title = tags.value("title", std::string{});
        job.artist = tags.value("artist", std::string{});
        job.album = tags.value("album", std::string{});
    }
    job.source = test.value("source", std::string("auto"));
    job.correction = test.value("correction", json::object());
    job.options = test.value("options", json::object());
    job.last_try = true;

    live_web web(net.send());
    live_web::options quick;
    quick.pauses = false;
    web.begin(nullptr, quick, [] { return false; });
    media_lookup lookup(web, titles, nullptr, [](const std::string&) { return R"({"duration":191,"fingerprint":"AQAA"})"; });
    lookup_result found;
    lookup.run(job, [&](const lookup_result& result) { found = result; });
    json requests = json::array();
    for (const auto& r : net.asked) requests.push_back(r.url);
    return {{"provider", found.anime ? "anilist" : !found.hit.empty() ? found.hit.value("provider", std::string{}) : found.unavailable ? "unavailable" : "local"},
        {"id", found.anime ? found.anime->id : 0}, {"progress", found.progress}, {"episode", found.episode}, {"label", found.episode_label}, {"name", found.hit.value("name", std::string{})},
        {"numbering", found.hit.value("numbering", std::string{})}, {"watch", found.watch}, {"film", found.film}, {"review", found.review}, {"why", found.why}, {"doubt", found.doubt},
        {"candidates", found.candidates.size()}, {"requests", requests}};
}

int main(int argc, char** argv)
{
    recognition::title_list titles(argc > 1 ? argv[1] : "");
    for (std::string line; std::getline(std::cin, line);)
    {
        try { std::cout << run(json::parse(line), titles).dump() << '\n'; }
        catch (const std::exception& error) { std::cout << json{{"error", error.what()}}.dump() << '\n'; }
    }
}
