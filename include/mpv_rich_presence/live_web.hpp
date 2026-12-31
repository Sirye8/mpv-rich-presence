// SPDX-License-Identifier: AGPL-3.0-or-later
// The internet side of recognition: AniList, the film service, Kitsu, MusicBrainz, and TVmaze and Wikidata as a backup.
// Belongs to one worker thread. Answers and request limits are shared with other windows through the saved data.
#pragma once

#include "mpv_rich_presence/recognition/web.hpp"
#include "mpv_rich_presence/store.hpp"

#include <functional>
#include <future>
#include <string>

namespace mpvrp
{
    struct web_request
    {
        std::string url, body, accept, token;
        int timeout_ms = 8000;
        bool head = false;
        size_t limit = 4'000'000;     // a longer answer counts as no answer
    };
    struct web_reply { long status = 0; std::string text, location, reason; int retry_after = 0; };
    using transport = std::function<web_reply(const web_request&, const std::function<bool()>& cancelled)>;

    class live_web : public recognition::web
    {
    public:
        explicit live_web(transport send) : send(std::move(send)) {}
        ~live_web() override;

        // Set before each file. A fresh lookup asks everything again instead of using saved answers.
        struct options
        {
            int cache_hours = 24;
            bool fresh = false;
            std::string tmdb_key;
            bool pauses = true;     // tests with made-up answers have no service to spare
        };
        void begin(profile_store* store, options wanted, std::function<bool()> cancelled);

        std::vector<std::vector<recognition::anime_ref>> search_anime(const std::vector<std::string>& queries) override;
        std::vector<recognition::anime_ref> anime_by_id(const std::vector<int>& ids) override;
        std::map<int, std::vector<std::string>> anime_episodes(const std::vector<int>& ids) override;
        std::vector<int> suggest_anime(const std::string& query) override;
        void expect_suggestions(const std::string& query) override;
        nlohmann::json film(const std::string& path) override;
        nlohmann::json music(const std::string& what, const std::string& query, int limit) override;

        recognition::anime_ref anime_by_mal(int id);
        static std::string encoded(const std::string& text);        // for an address
        // MusicBrainz by id: "recording/<id>?inc=releases". Empty when there is no such thing.
        nlohmann::json music_entry(const std::string& path);
        nlohmann::json tvmaze(const std::string& path);
        nlohmann::json wikidata(const std::string& query);
        nlohmann::json acoustid(const std::string& key, const std::string& fingerprint, int duration);
        // The front cover of a release or release group on the Cover Art Archive, or an empty text.
        std::string cover_art(const std::string& group, const std::string& id);

        // The film service did not answer, so film() may be answered by TVmaze and Wikidata instead.
        bool film_down = false;
        bool backup = false;
        void rest();                        // forget what is only in memory
        void check() const;                 // throws when the file changed

    private:
        nlohmann::json saved(const std::string& key);
        void save(const std::string& key, const nlohmann::json& value, bool empty);
        web_reply ask(const std::string& service, const web_request& request);
        nlohmann::json answer(const std::string& service, const web_request& request);      // null for 404
        void wait(double seconds) const;
        void turn(const std::string& service, double spacing, int per_minute = 0, int cost = 1);
        nlohmann::json anilist(const std::string& query, const nlohmann::json& variables, int cost);
        nlohmann::json backup_film(const std::string& path);
        void note(const std::string& service, const std::string& state, int retry_after = 0);
        static std::vector<int> read_suggestions(const web_reply& reply);

        transport send;
        profile_store* store = nullptr;
        options wanted;
        std::function<bool()> cancelled = [] { return false; };
        nlohmann::json epoch;
        std::map<std::string, nlohmann::json> recent;       // this lookup's answers when they are not read from the saved data
        std::map<std::string, std::pair<std::string, int64_t>> states;
        std::string expected;
        std::future<web_reply> suggestions;
    };

    // Sends requests with one kept-alive connection per server. Call the returned function's copy from one thread at a time,
    // except for Kitsu, which has a connection of its own.
    transport make_transport(std::string user_agent);
}
