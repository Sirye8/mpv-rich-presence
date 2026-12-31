// SPDX-License-Identifier: AGPL-3.0-or-later
#include "mpv_rich_presence/lookup_worker.hpp"
#include "mpv_rich_presence/json_fields.hpp"
#include "mpv_rich_presence/recognition/name.hpp"
#include "mpv_rich_presence/recognition/text.hpp"

#include <algorithm>
#include <set>

#ifdef _WIN32
#include <malloc.h>
#elif defined(__GLIBC__)
#include <malloc.h>
#endif

using nlohmann::json;
using namespace std::chrono_literals;

namespace mpvrp
{
    namespace
    {
        constexpr std::chrono::seconds pauses[] = {0s, 5s, 15s, 60s, 300s};      // before each attempt while a service is down
    }

    lookup_worker::lookup_worker(transport send, media_lookup::fingerprinter fingerprint_, std::chrono::milliseconds rest_after_)
        : net(std::move(send)), fingerprint(std::move(fingerprint_)), rest_after(rest_after_), thread([this] { loop(); }) {}

    lookup_worker::~lookup_worker()
    {
        { std::lock_guard hold(lock); stop = true; }
        wake.notify_all();
        thread.join();
    }

    void lookup_worker::setup(settings next)
    {
        std::lock_guard hold(lock);
        current = std::move(next);
    }

    void lookup_worker::look_up(lookup_job job, bool fresh)
    {
        {
            std::lock_guard hold(lock);
            ++ticket;
            latest.reset();
            open_path = job.path;
            wanted = std::move(job);
            wanted_fresh = fresh;
        }
        wake.notify_all();
    }

    void lookup_worker::forget()
    {
        std::lock_guard hold(lock);
        ++ticket;
        latest.reset();
        wanted.reset();
        open_path.clear();
    }

    bool lookup_worker::searching() const { std::lock_guard hold(lock); return !latest || !latest->done; }
    std::shared_ptr<const lookup_outcome> lookup_worker::found() const { std::lock_guard hold(lock); return latest; }
    json lookup_worker::searched() const { std::lock_guard hold(lock); return last_search; }
    std::vector<lookup_worker::notice> lookup_worker::notices() { std::lock_guard hold(lock); return std::exchange(messages, {}); }

    void lookup_worker::tell(std::string message, bool again)
    {
        { std::lock_guard hold(lock); messages.push_back({std::move(message), again}); }
        news = true;
    }

    void lookup_worker::add(std::function<void()> task)
    {
        {
            std::lock_guard hold(lock);
            tasks.push_back(std::move(task));
            interrupted = true;
        }
        wake.notify_all();
    }

    void lookup_worker::publish(int mine, lookup_outcome outcome)
    {
        {
            std::lock_guard hold(lock);
            if (ticket != mine) return;
            latest = std::make_shared<const lookup_outcome>(std::move(outcome));
        }
        news = true;
    }

    media_lookup& lookup_worker::ready(bool fresh, std::function<bool()> cancelled)
    {
        settings now;
        { std::lock_guard hold(lock); now = current; }
        if (now.database != used.database) store.reset();
        if (now.titles != used.titles) titles.reset();
        if (!store && !now.database.empty()) try { store = std::make_unique<profile_store>(now.database); } catch (...) {}
        if (!titles)
        {
            const auto path = now.titles.u8string();
            titles = std::make_unique<recognition::title_list>(std::string(path.begin(), path.end()));
        }
        used = now;
        live_web::options options;
        options.cache_hours = now.cache_hours;
        options.fresh = fresh;
        options.tmdb_key = now.tmdb_key;
        net.begin(store.get(), options, std::move(cancelled));
        lookup = std::make_unique<media_lookup>(net, *titles, store.get(), fingerprint);
        return *lookup;
    }

    void lookup_worker::rest()
    {
        net.rest();
        lookup.reset();
        titles.reset();
        store.reset();
        recognition::regex::release_all();
#ifdef _WIN32
        _heapmin();
#elif defined(__GLIBC__)
        malloc_trim(0);
#endif
        asleep = true;
    }

    lookup_worker::ended lookup_worker::work(const lookup_job& job, int mine, bool fresh)
    {
        lookup_outcome out;
        out.job = job;
        try
        {
            auto& here = ready(fresh, [this, mine] { return stop || ticket != mine || interrupted; });
            out.scopes = scopes_of(job);
            here.run(job, [&](const lookup_result& result)
            {
                out.result = result;
                if (!result.unavailable && (result.anime || !result.hit.empty())) publish(mine, out);
            });
        }
        catch (const recognition::unavailable&) { out.result.unavailable = true; }
        catch (const std::exception&) { out.result = {}; out.result.why = "this file could not be read"; }      // a broken name ends here, not in the player
        if (ticket != mine || stop) return ended::finished;
        if (interrupted) return ended::interrupted;
        out.done = true;
        const bool again = out.result.unavailable;
        publish(mine, std::move(out));
        return again ? ended::retry : ended::finished;
    }

    void lookup_worker::loop()
    {
        std::optional<lookup_job> job;
        int mine = 0;
        size_t attempt = 0;
        bool fresh = false;
        auto due = std::chrono::steady_clock::now();
        while (true)
        {
            std::function<void()> task;
            {
                std::unique_lock hold(lock);
                const auto something = [&] { return stop || wanted || !tasks.empty(); };
                if (job) wake.wait_until(hold, due, something);
                else if (asleep) wake.wait(hold, something);
                else if (!wake.wait_for(hold, rest_after, something))
                {
                    hold.unlock();
                    rest();
                    continue;
                }
                if (stop) break;
                if (!tasks.empty())
                {
                    task = std::move(tasks.front());
                    tasks.pop_front();
                }
                else
                {
                    interrupted = false;
                    if (wanted)
                    {
                        job = std::exchange(wanted, std::nullopt);
                        mine = ticket;
                        attempt = 0;
                        fresh = wanted_fresh;
                    }
                    else if (ticket != mine) job.reset();
                }
            }
            asleep = false;
            if (task)
            {
                try { task(); }
                catch (const std::exception&) { tell("The provider could not finish this search."); }
                continue;
            }
            if (!job) continue;
            job->last_try = attempt >= 2;
            const auto end = work(*job, mine, std::exchange(fresh, false));
            due = std::chrono::steady_clock::now();
            if (end == ended::interrupted) continue;
            if (end == ended::retry && ++attempt < std::size(pauses)) due += pauses[attempt];
            else job.reset();
        }
        rest();
    }

    void lookup_worker::search(lookup_job job, json request)
    {
        const auto id = text(request, "id");
        {
            std::lock_guard hold(lock);
            last_search = {{"id", id}, {"state", "searching"}, {"results", json::array()}};
            open_path = job.path;
        }
        add([this, job = std::move(job), request = std::move(request), id]
        {
            const auto replaced = [this, id, path = job.path] { std::lock_guard hold(lock); return text(last_search, "id") != id || open_path != path; };
            if (replaced()) return;
            const auto provider = text(request, "provider");
            json answer{{"id", id}, {"state", "ready"}, {"provider", provider == "myanimelist" ? "anilist" : provider}, {"results", json::array()}};
            try
            {
                auto rows = ready(false, [this, replaced] { return stop || replaced(); }).search(job, provider, text(request, "query"), static_cast<int>(number(request, "identifier")));
                if (rows.size() > 24) rows.erase(rows.begin() + 24, rows.end());
                answer["results"] = std::move(rows);
            }
            catch (const std::exception& error)
            {
                answer["state"] = "failed";
                answer["error"] = provider == "acoustid" ? error.what() : "The provider could not finish this search.";
            }
            {
                std::lock_guard hold(lock);
                if (text(last_search, "id") != id) return;
                last_search = std::move(answer);
            }
            news = true;
        });
    }

    void lookup_worker::select(lookup_job job, std::string request, json candidate, std::string scope)
    {
        add([this, job = std::move(job), request = std::move(request), candidate = std::move(candidate), scope = std::move(scope)]
        {
            // The panel names a row; what is saved is the row as the service gave it.
            json row;
            std::string provider;
            {
                std::lock_guard hold(lock);
                if (text(last_search, "id") == request && open_path == job.path)
                    for (const auto& r : child(last_search, "results")) if (child(r, "id") == child(candidate, "id") && text(r, "provider") == text(candidate, "provider")) { row = r; break; }
                provider = text(last_search, "provider");
            }
            if (row.is_null() || provider.empty()) return tell("Search again for this file.");
            try
            {
                const auto message = save_selected(job, row, provider, scope);
                tell(message, scope.starts_with("tv-"));
            }
            catch (const std::exception&) { tell("The provider could not finish this search."); }
        });
    }

    std::string lookup_worker::save_selected(const lookup_job& job, const json& row, const std::string& provider, const std::string& scope)
    {
        auto& here = ready(false, [this] { return stop.load(); });
        if (!store) return "Saved data busy. Try again.";
        const auto folder = "folder:" + folder_of(job);
        const auto place = scope == "global" ? "global" : scope == "file" ? "file:" + job.path : folder;
        if (scope != "global" && job.path.empty()) return "Open a local file first.";
        if (provider == "anilist")
        {
            auto saved = store->get("match", place);
            if (child(saved, "id") != row["id"]) saved.erase("episode");
            saved.update({{"id", row["id"]}, {"not_anime", false}});
            store->put("match", place, saved);
            return "Match saved.";
        }
        const bool show = provider == "tmdb-tv" || provider == "tvmaze";
        if (show && scope.starts_with("tv-"))
        {
            const auto at = media_lookup::numbers_of(job);
            const auto n = recognition::read_name(job.name);
            if (!flag(job.options, "tv_rules") || n.title.empty() || (!at.episode && at.airdate.empty())) return "Enable TV folder rules and open a file named with its series and episode.";
            const bool dedicated = scope == "tv-dedicated";
            std::set<std::string> names;
            for (const auto& name : {n.title, text(row, "name")}) for (const auto& form : title_forms(name)) if (!form.empty()) names.insert(form);
            auto rules = store->get("tv-rule", folder);
            if (dedicated) for (auto& [key, rule] : rules.items()) if (rule.is_object()) rule["dedicated"] = false;
            const auto year = text(row, "year");
            rules[provider + ":" + row["id"].dump()] = {{"provider", provider}, {"hit", row}, {"year", !year.empty() ? year : n.year.value_or(0) ? std::to_string(*n.year) : ""}, {"dedicated", dedicated}, {"titles", names}};
            store->put("tv-rule", folder, rules);
            return "TV rule saved for matching files in this folder.";
        }
        if (show && scope != "file") return "Save this TV episode for the current file.";
        const auto hit = here.details(job, row);
        if (hit.empty()) return "The provider could not finish this search.";
        store->put("provider", place, hit);
        store->put("match", place, {{"not_anime", true}});
        return "Match saved.";
    }

    void lookup_worker::choose(lookup_job job, json candidate, std::string reach)
    {
        add([this, job = std::move(job), candidate = std::move(candidate), reach = std::move(reach)]
        {
            ready(false, [this] { return stop.load(); });
            if (!store) return tell("Saved data busy. Try again.");
            if (candidate.is_object()) save_choice(*store, job, candidate, reach);
            else
            {
                const auto scopes = scopes_of(job);
                for (const auto& scope : {scopes.file, scopes.season, scopes.series}) if (!scope.empty()) store->clear("choice", scope);
            }
            tell(candidate.is_null() ? "Back to automatic recognition." : text(candidate, "provider") == "none" ? "Not recognized from now on." : "Choice saved.", true);
        });
    }
}
