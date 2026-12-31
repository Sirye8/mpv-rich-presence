// SPDX-License-Identifier: AGPL-3.0-or-later
// One background thread that does everything recognition needs: the current file, the user's searches and their choices.
// The player never waits for it, and it frees what it loaded when there has been nothing to do for a while.
#pragma once

#include "mpv_rich_presence/media_lookup.hpp"

#include <atomic>
#include <chrono>
#include <condition_variable>
#include <deque>
#include <memory>
#include <mutex>
#include <thread>

namespace mpvrp
{
    struct lookup_outcome
    {
        lookup_job job;
        lookup_result result;
        choice_scopes scopes;       // what a saved choice for this file would cover
        bool done = false;          // false while a better answer may still follow
    };

    class lookup_worker
    {
    public:
        struct settings
        {
            std::filesystem::path database, titles;
            int cache_hours = 24;
            std::string tmdb_key, acoustid_key;
        };
        struct notice { std::string message; bool again = false; };       // again: a saved choice changed what this file is

        lookup_worker(transport send, media_lookup::fingerprinter fingerprint, std::chrono::milliseconds rest_after = std::chrono::minutes(3));
        ~lookup_worker();
        lookup_worker(const lookup_worker&) = delete;
        lookup_worker& operator=(const lookup_worker&) = delete;

        void setup(settings wanted);
        // Forgets the last answer and looks this file up. Fresh asks the services again instead of using saved answers.
        void look_up(lookup_job job, bool fresh = false);
        void forget();
        bool searching() const;                                 // the current file has no final answer yet
        std::shared_ptr<const lookup_outcome> found() const;    // null until there is one

        // {"id","provider","query","identifier"}. The answer appears in searched() as {"id","state","provider","results","error"}.
        void search(lookup_job job, nlohmann::json request);
        nlohmann::json searched() const;
        // Saves a row of the last search. Scope: file, folder, global, tv-rule or tv-dedicated.
        void select(lookup_job job, std::string request, nlohmann::json candidate, std::string scope);
        // Saves a choice from the prompt for this file or its series. A null candidate goes back to automatic.
        void choose(lookup_job job, nlohmann::json candidate, std::string reach);

        std::vector<notice> notices();                          // each is given once
        bool changed() { return news.exchange(false); }         // something above is new
        bool resting() const { return asleep; }

    private:
        void loop();
        enum class ended { finished, interrupted, retry };
        ended work(const lookup_job& job, int mine, bool fresh);
        media_lookup& ready(bool fresh, std::function<bool()> cancelled);
        void publish(int mine, lookup_outcome outcome);
        void tell(std::string message, bool again = false);
        void add(std::function<void()> task);
        void rest();
        std::string save_selected(const lookup_job& job, const nlohmann::json& row, const std::string& provider, const std::string& scope);

        // Used by the worker thread only.
        live_web net;
        std::unique_ptr<recognition::title_list> titles;
        std::unique_ptr<profile_store> store;
        std::unique_ptr<media_lookup> lookup;
        media_lookup::fingerprinter fingerprint;

        mutable std::mutex lock;
        std::condition_variable wake;
        settings current, used;     // used: what the open database and lists belong to
        std::atomic<bool> stop{false};
        std::optional<lookup_job> wanted;
        bool wanted_fresh = false;
        std::atomic<int> ticket{0};             // names the file being looked up; an answer for another one is dropped
        std::deque<std::function<void()>> tasks;
        std::atomic<bool> interrupted{false};   // the user asked for something while a file is being looked up
        std::shared_ptr<const lookup_outcome> latest;
        std::string open_path;                  // of the file being looked up
        nlohmann::json last_search = nlohmann::json::object();
        std::vector<notice> messages;
        std::atomic<bool> news{false}, asleep{true};
        std::chrono::milliseconds rest_after;
        std::thread thread;                     // last, so it starts when the rest is ready
    };
}
