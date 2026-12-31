// SPDX-License-Identifier: AGPL-3.0-or-later
// The background thread: answers arrive for the open file only, the user's own requests go first, and it goes to rest.
#include "fixture_web.hpp"
#include "mpv_rich_presence/lookup_worker.hpp"

#include <filesystem>
#include <iostream>

using namespace mpvrp;
using namespace std::chrono_literals;
using nlohmann::json;
namespace fs = std::filesystem;

// A drive of its own on each system, outside the user's home folder.
#ifdef _WIN32
#define DRIVE "Z:"
#else
#define DRIVE "/mnt/z"
#endif

static int failed = 0;
#define CHECK(condition) do { if (!(condition)) { ++failed; std::cerr << __FILE__ << ':' << __LINE__ << ": " #condition "\n"; } } while (false)

static bool soon(const std::function<bool()>& ready, std::chrono::seconds most = 20s)
{
    const auto until = std::chrono::steady_clock::now() + most;
    while (!ready()) { if (std::chrono::steady_clock::now() > until) return false; std::this_thread::sleep_for(10ms); }
    return true;
}

int main()
{
    const auto dir = fs::temp_directory_path() / ("mpvrp-worker-" + std::to_string(std::chrono::steady_clock::now().time_since_epoch().count()));
    fs::create_directories(dir);
    {
        fixture_web net;
        const auto anime = [](int id, const std::string& name) { return json{{"id", id}, {"title", {{"romaji", name}}}, {"synonyms", json::array()}, {"format", "TV"}, {"episodes", 12}, {"duration", 24},
            {"popularity", 5000}, {"averageScore", 80}, {"startDate", {{"year", 2020}}}, {"relations", {{"edges", json::array()}}}}; };
        net.anime = json::array({anime(1, "First Fixture"), anime(2, "Second Fixture")});
        net.shows = json::array({{{"id", 9}, {"name", "Other Name"}, {"year", "2020"}, {"numbering", "S01E03"}, {"episode_title", "Third"}}});
        std::atomic<bool> slow{false};
        const auto direct = net.send();
        profile_store store(dir / "a.sqlite3");
        lookup_worker worker([&](const web_request& r, const std::function<bool()>& cancelled)
        {
            for (int i = 0; slow && !cancelled() && i < 500; ++i) std::this_thread::sleep_for(10ms);
            return cancelled() ? web_reply{} : direct(r, cancelled);
        }, {}, 300ms);
        worker.setup({dir / "a.sqlite3", dir / "none.sqlite3", 24, "", ""});
        const auto file = [](const std::string& name) { lookup_job job; job.path = DRIVE "/x/" + name; job.name = name; job.video = true; job.seconds = 1440; return job; };

        CHECK(!worker.found() && worker.searching() && worker.resting());
        worker.look_up(file("[Group] First Fixture - 03 [1080p].mkv"));
        CHECK(soon([&] { return !worker.searching(); }));
        CHECK(worker.changed() && !worker.changed());
        CHECK(worker.found()->result.anime && worker.found()->result.anime->id == 1 && !worker.resting());

        // The file changes while a service is slow: only the new file's answer is ever seen.
        store.trim_catalog(0);
        slow = true;
        worker.look_up(file("[Group] First Fixture - 04 [1080p].mkv"), true);
        std::this_thread::sleep_for(50ms);
        CHECK(!worker.found());
        slow = false;
        worker.look_up(file("[Group] Second Fixture - 05 [1080p].mkv"));
        CHECK(soon([&] { return !worker.searching(); }));
        CHECK(worker.found()->result.anime->id == 2 && worker.found()->result.episode == "5");
        worker.forget();
        CHECK(!worker.found());

        // A search by hand goes first, and the interrupted lookup still finishes.
        store.trim_catalog(0);
        slow = true;
        auto job = file("Second Fixture S01E03.mkv");
        job.options = {{"tv_rules", true}};
        worker.look_up(job, true);
        std::this_thread::sleep_for(50ms);
        slow = false;
        worker.search(job, {{"id", "1"}, {"provider", "tmdb-tv"}, {"query", "other name"}});
        CHECK(worker.searched()["state"] == "searching");
        CHECK(soon([&] { return worker.searched()["state"] == "ready"; }));
        CHECK(worker.searched()["results"].size() == 1);
        CHECK(soon([&] { return !worker.searching(); }) && worker.found()->result.anime->id == 2);

        // Saving what was found, for the file and for the folder.
        const auto row = worker.searched()["results"][0];
        const auto saved = [&](const std::string& request, const json& candidate, const std::string& scope)
        {
            worker.select(job, request, candidate, scope);
            std::vector<lookup_worker::notice> said;
            soon([&] { said = worker.notices(); return !said.empty(); });
            return said.empty() ? lookup_worker::notice{} : said[0];
        };
        CHECK(saved("1", row, "folder").message == "Save this TV episode for the current file.");
        CHECK(saved("0", row, "file").message == "Search again for this file.");
        CHECK(saved("1", {{"id", 777}, {"provider", "tmdb-tv"}}, "file").message == "Search again for this file.");
        CHECK(saved("1", row, "file").message == "Match saved.");
        CHECK(store.get("provider", "file:" + job.path).value("episode_title", "") == "Third" && store.get("match", "file:" + job.path).value("not_anime", false));
        const auto rule = saved("1", row, "tv-rule");
        CHECK(rule.message == "TV rule saved for matching files in this folder." && rule.again);
        worker.look_up(job);
        CHECK(soon([&] { return !worker.searching(); }) && worker.found()->result.chosen_by == "tv-rule");
        job.options = json::object();
        CHECK(saved("1", row, "tv-rule").message.starts_with("Enable TV folder rules"));
        worker.search(job, {{"id", "2"}, {"provider", "anilist"}, {"query", "first"}});
        CHECK(soon([&] { return worker.searched()["state"] == "ready"; }));
        store.put("match", "folder:" DRIVE "/x", {{"id", 5}, {"episode", 4}, {"offset", 1}});
        CHECK(saved("2", worker.searched()["results"][0], "folder").message == "Match saved.");
        const auto match = store.get("match", "folder:" DRIVE "/x");
        CHECK(match["id"] == 1 && !match.contains("episode") && match["offset"] == 1);

        // A choice from the prompt, and taking it back.
        worker.choose(job, {{"provider", "none"}}, "series");
        std::vector<lookup_worker::notice> said;
        CHECK(soon([&] { said = worker.notices(); return !said.empty(); }) && said[0].again);
        worker.look_up(job);
        CHECK(soon([&] { return !worker.searching(); }) && worker.found()->result.skipped);
        worker.choose(job, nullptr, "series");
        CHECK(soon([&] { return !worker.notices().empty(); }));
        worker.look_up(job);
        CHECK(soon([&] { return !worker.searching(); }) && worker.found()->result.anime);

        // Nothing to do: everything is freed, and the next file still works.
        CHECK(soon([&] { return worker.resting(); }, 5s));
        worker.look_up(file("[Group] First Fixture - 06 [1080p].mkv"));
        CHECK(soon([&] { return !worker.searching(); }) && worker.found()->result.anime->id == 1);

        // Services down: said so at once, tried again by itself, and closing does not wait for them.
        { std::lock_guard hold(net.lock); net.down = {"anilist", "metadata", "tvmaze", "wikidata"}; }
        store.trim_catalog(0);
        worker.look_up(file("[Group] Second Fixture - 07 [1080p].mkv"), true);
        CHECK(soon([&] { return !worker.searching(); }) && worker.found()->result.unavailable);
        { std::lock_guard hold(net.lock); net.down.clear(); }
        CHECK(soon([&] { const auto now = worker.found(); return now && now->result.anime; }));
        slow = true;
        worker.look_up(file("[Group] First Fixture - 08 [1080p].mkv"), true);
        std::this_thread::sleep_for(50ms);
    }
    std::error_code ignored;
    fs::remove_all(dir, ignored);
    if (!failed) std::cout << "lookup worker tests passed\n";
    return failed ? 1 : 0;
}
