// SPDX-License-Identifier: AGPL-3.0-or-later
#include "mpv_rich_presence/store.hpp"
#include <algorithm>
#include <chrono>
#include <ctime>
#include "mpv_rich_presence/string_utils.hpp"
#include <memory>
#include <stdexcept>

using nlohmann::json;
namespace fs = std::filesystem;

namespace
{
    void check(sqlite3* db, int code)
    {
        if (code != SQLITE_OK) throw std::runtime_error(sqlite3_errmsg(db));
    }

    using statement = std::unique_ptr<sqlite3_stmt, decltype(&sqlite3_finalize)>;
    statement prepare(sqlite3* db, std::string_view sql, const std::initializer_list<std::string>& args = {})
    {
        sqlite3_stmt* raw = nullptr;
        check(db, sqlite3_prepare_v2(db, sql.data(), static_cast<int>(sql.size()), &raw, nullptr));
        statement stmt(raw, sqlite3_finalize);
        int i = 0;
        for (const auto& arg : args)
            check(db, sqlite3_bind_text(raw, ++i, arg.c_str(), -1, SQLITE_TRANSIENT));
        return stmt;
    }

    std::string column(sqlite3_stmt* stmt, int index)
    {
        return reinterpret_cast<const char*>(sqlite3_column_text(stmt, index));
    }

    void execute(sqlite3* db, const char* sql, const std::initializer_list<std::string>& args)
    {
        auto stmt = prepare(db, sql, args);
        if (sqlite3_step(stmt.get()) != SQLITE_DONE) throw std::runtime_error(sqlite3_errmsg(db));
    }
}

namespace mpvrp
{
    profile_store::profile_store(const fs::path& path, const fs::path& legacy)
    {
        fs::create_directories(path.parent_path());
        const auto utf8 = path.u8string();
        try
        {
            int opened = sqlite3_open_v2(reinterpret_cast<const char*>(utf8.c_str()), &db,
                                      SQLITE_OPEN_READWRITE | SQLITE_OPEN_CREATE, nullptr);
            check(db, opened);
            sqlite3_busy_timeout(db, 1500);
            // WAL lets one window read while another writes, which removes most "database busy" waits.
            // The mode is saved in the file, and older versions open it as is. Switching needs a
            // moment with no reader; if another window is busy, keep the current mode until next start.
            sqlite3_exec(db, "PRAGMA journal_mode=WAL", nullptr, nullptr, nullptr);
            auto existing_version = prepare(db, "PRAGMA main.user_version");
            const bool uninitialized = sqlite3_step(existing_version.get()) == SQLITE_ROW
                && sqlite3_column_int(existing_version.get(), 0) == 0;
            existing_version.reset();
            const bool migrate = uninitialized && !legacy.empty() && legacy != path && fs::is_regular_file(legacy);
            if (migrate) execute(db, "ATTACH DATABASE ? AS legacy", {path_utf8(legacy)});
            check(db, sqlite3_exec(db, "BEGIN IMMEDIATE", nullptr, nullptr, nullptr));
            auto version = prepare(db, "PRAGMA main.user_version");
            if (sqlite3_step(version.get()) != SQLITE_ROW || sqlite3_column_int(version.get(), 0) > 1)
                throw std::runtime_error("Unsupported saved data version");
            const bool initialize = sqlite3_column_int(version.get(), 0) == 0;
            version.reset();
            execute(db, "CREATE TABLE IF NOT EXISTS main.records(category TEXT, scope TEXT, value TEXT NOT NULL, PRIMARY KEY(category,scope))", {});
            // Every writer bumps the settings revision through these triggers, so windows reload
            // their settings only when one changes rather than after each progress write.
            check(db, sqlite3_exec(db,
                "CREATE TABLE IF NOT EXISTS main.revisions(name TEXT PRIMARY KEY, value INTEGER NOT NULL);"
                "INSERT OR IGNORE INTO main.revisions VALUES('settings',0);"
                "CREATE TRIGGER IF NOT EXISTS main.settings_inserted AFTER INSERT ON records "
                "WHEN new.category IN ('privacy','exclude','appearance','match','provider','recognition-options','sources','tracking','scrobbling','folder-filter','panel') "
                "BEGIN UPDATE revisions SET value=value+1 WHERE name='settings'; END;"
                "CREATE TRIGGER IF NOT EXISTS main.settings_updated AFTER UPDATE ON records "
                "WHEN new.category IN ('privacy','exclude','appearance','match','provider','recognition-options','sources','tracking','scrobbling','folder-filter','panel') OR old.category IN ('privacy','exclude','appearance','match','provider','recognition-options','sources','tracking','scrobbling','folder-filter','panel') "
                "BEGIN UPDATE revisions SET value=value+1 WHERE name='settings'; END;"
                "CREATE TRIGGER IF NOT EXISTS main.settings_deleted AFTER DELETE ON records "
                "WHEN old.category IN ('privacy','exclude','appearance','match','provider','recognition-options','sources','tracking','scrobbling','folder-filter','panel') "
                "BEGIN UPDATE revisions SET value=value+1 WHERE name='settings'; END;"
                // Databases made before 3.0 keep the triggers above as they are, so newer records have their own.
                "CREATE TRIGGER IF NOT EXISTS main.choices_added AFTER INSERT ON records WHEN new.category IN ('recognition-prompt','personal-videos','choice') "
                "BEGIN UPDATE revisions SET value=value+1 WHERE name='settings'; END;"
                "CREATE TRIGGER IF NOT EXISTS main.choices_changed AFTER UPDATE ON records WHEN new.category IN ('recognition-prompt','personal-videos','choice') "
                "BEGIN UPDATE revisions SET value=value+1 WHERE name='settings'; END;"
                "CREATE TRIGGER IF NOT EXISTS main.choices_removed AFTER DELETE ON records WHEN old.category IN ('recognition-prompt','personal-videos','choice') "
                "BEGIN UPDATE revisions SET value=value+1 WHERE name='settings'; END;",
                nullptr, nullptr, nullptr));
            if (migrate && initialize)
            {
                // Session-only tokens and jobs belong to the old process.
                execute(db, "INSERT OR IGNORE INTO main.records SELECT category,scope,value FROM legacy.records "
                            "WHERE category NOT IN ('player','response','job','auto','cancel','refresh','flight','pin') "
                            "AND (category!='account' OR json_extract(value,'$.persistent')=1)", {});
            }
            // Older resets inserted a global lookup block that cannot be set from the panel.
            execute(db, "DELETE FROM main.records WHERE category='privacy' AND scope='global' "
                        "AND json_extract(value,'$.mode')='hidden' "
                        "AND json_type(value,'$.block_lookup')='true'", {});
            check(db, sqlite3_exec(db, "PRAGMA main.user_version=1; COMMIT;", nullptr, nullptr, nullptr));
            if (migrate) execute(db, "DETACH DATABASE legacy", {});
        }
        catch (...) { sqlite3_close(db); throw; }
    }

    profile_store::~profile_store() { sqlite3_close(db); }

    void profile_store::renew_pin(const std::string& owner, uint64_t expiry)
    {
        execute(db, "UPDATE records SET value=json_set(value,'$.expires',CAST(? AS INTEGER)) WHERE category='pin' "
                    "AND scope='current' AND json_extract(value,'$.owner')=?", {std::to_string(expiry),owner});
    }

    void profile_store::release_pin(const std::string& owner)
    {
        execute(db, "DELETE FROM records WHERE category='pin' AND scope='current' "
                    "AND json_extract(value,'$.owner')=?", {owner});
    }

    void profile_store::close_window(const std::string& owner)
    {
        execute(db, "DELETE FROM records WHERE (category='pin' AND json_extract(value,'$.owner')=?) OR "
                    "(category IN ('player','response','auto','cancel','refresh','search-request','signin-request','signin-cancel',"
                    "'listen','lastfm-track','lastfm-cancel','mal-cancel','step-cancel','step-progress') AND scope=?) OR "
                    "(category='job' AND json_extract(value,'$.window')=?) OR "
                    "(category='account' AND json_extract(value,'$.persistent')=0 AND json_extract(value,'$.window')=?)",
                    {owner,owner,owner,owner});
    }

    bool profile_store::has_watch_records() const
    {
        auto stmt = prepare(db, "SELECT 1 FROM records WHERE category IN "
                            "('watch','pending','skipped','history','cycle','watch-eof','watch-finished','watch-completed') LIMIT 1");
        return sqlite3_step(stmt.get()) == SQLITE_ROW;
    }

    int profile_store::version() const
    {
        auto stmt = prepare(db, "PRAGMA data_version");
        if (sqlite3_step(stmt.get()) != SQLITE_ROW) throw std::runtime_error(sqlite3_errmsg(db));
        return sqlite3_column_int(stmt.get(), 0);
    }

    void profile_store::hold_anilist(int seconds)
    {
        // Seconds since the epoch, as the helper writes them. A shorter wait never replaces a longer one.
        const auto until = std::to_string(std::time(nullptr) + std::clamp(seconds, 1, 300));
        execute(db, "INSERT INTO records VALUES('rate-limit','anilist',json_object('until',CAST(? AS REAL))) "
                    "ON CONFLICT(category,scope) DO UPDATE SET value=json_set(value,'$.until',"
                    "max(coalesce(json_extract(value,'$.until'),0),CAST(? AS REAL)))", {until, until});
    }

    bool profile_store::anilist_held() const
    {
        const auto until = get("rate-limit", "anilist").value("until", 0.0);
        const auto now = static_cast<double>(std::time(nullptr));
        // A wait more than five minutes away came from a wrong clock or a damaged row.
        return until > now && until - now <= 300;
    }

    int profile_store::settings_revision() const
    {
        auto stmt = prepare(db, "SELECT value FROM revisions WHERE name='settings'");
        return sqlite3_step(stmt.get()) == SQLITE_ROW ? sqlite3_column_int(stmt.get(), 0) : -1;
    }

    static constexpr auto saved_records = " FROM records WHERE (category IN "
        "('appearance','exclude','privacy','match','tracking','sources','provider','panel','panel-theme','panel-options','folder-filter','cache','tv-rule','recognition-options','recognition-prompt','personal-videos','choice','save-scopes','watch-retention','anilist-updates','scrobbling','lastfm-queue','lastfm-history','mal-queue') "
        "OR (category IN ('watch','pending','history','skipped','entry') AND substr(scope,1,instr(scope,'/')-1)=?)) ";

    json profile_store::tracking_account() const
    {
        auto anilist = get("account", "current");
        const auto chosen = get("anilist-updates", "global").value("list", std::string{});
        if (chosen == "anilist" || (chosen != "myanimelist" && anilist.contains("id"))) return anilist;
        auto account = get("mal-account", "current");
        if (!account.contains("generation")) return chosen == "myanimelist" ? json::object() : anilist;
        const auto id = account.value("id", json(nullptr));
        account["id"] = "mal:" + (id.is_number_integer() && id != 0 ? id.dump() : account.value("name", std::string{}));
        account["site"] = "myanimelist";
        return account;
    }

    std::string profile_store::viewer_key(const json& account)
    {
        const auto id = account.value("id", json(nullptr));
        if (id.is_string()) return id.get<std::string>();
        return id.is_number_integer() && id > 0 ? id.dump() : std::string{};
    }

    json profile_store::record_counts() const
    {
        auto result = json::object();
        auto stmt = prepare(db, std::string("SELECT category,count(*)") + saved_records + "GROUP BY category", {viewer_key(tracking_account())});
        int code;
        while ((code = sqlite3_step(stmt.get())) == SQLITE_ROW)
            result[column(stmt.get(),0)] = sqlite3_column_int(stmt.get(),1);
        if (code != SQLITE_DONE) throw std::runtime_error(sqlite3_errmsg(db));
        return result;
    }

    json profile_store::records(const std::string& category) const
    {
        auto result = json::array();
        auto stmt = prepare(db, std::string("SELECT category,scope,value") + saved_records + "AND category=? ORDER BY scope", {viewer_key(tracking_account()),category});
        int code;
        while ((code = sqlite3_step(stmt.get())) == SQLITE_ROW)
        {
            auto row = json{{"category",column(stmt.get(),0)},{"scope",column(stmt.get(),1)}};
            if (row.at("category") == "match") row["fields"] = json::parse(column(stmt.get(),2));
            if (row.at("category") == "choice")
            {
                row["choice"] = json::parse(column(stmt.get(),2));
                row["label"] = row["choice"].value("label",std::string{});
            }
            if (row.at("category") == "lastfm-queue")
            {
                const auto entry = json::parse(column(stmt.get(),2));
                row["artist"] = entry.value("artist",std::string{});
                row["track"] = entry.value("track",std::string{});
                row["timestamp"] = entry.value("timestamp",0.0);
            }
            if (row.at("category") == "lastfm-history")
                row["tracks"] = json::parse(column(stmt.get(),2)).value("tracks",json::array()).size();
            if (row.at("category") == "cache")
            {
                const auto entry = json::parse(column(stmt.get(),2));
                row["expires"] = entry.value("expires",0.0);
                auto kind = column(stmt.get(),1);
                row["label"] = kind.substr(0,kind.find('/'));
            }
            result.push_back(row);
        }
        if (code != SQLITE_DONE) throw std::runtime_error(sqlite3_errmsg(db));
        return result;
    }

    bool profile_store::blocked(const std::string& path) const
    {
        auto stmt = prepare(db, "SELECT 1 FROM records WHERE category='exclude' AND json_extract(value,'$.blocked')=1 "
                       "AND (scope='global' OR scope='file:'||? OR (substr(scope,1,7)='folder:' AND instr(?,rtrim(substr(scope,8),'/')||'/')=1)) LIMIT 1",
                       {path,path});
        int code = sqlite3_step(stmt.get());
        if (code == SQLITE_ROW) return true;
        if (code == SQLITE_DONE) return false;
        throw std::runtime_error(sqlite3_errmsg(db));
    }

    json profile_store::pending() const
    {
        auto rows = json::array();
        auto stmt = prepare(db, "SELECT scope,value FROM records WHERE category='pending' AND "
            "json_extract(value,'$.account')=? ORDER BY rowid", {tracking_account().value("generation",std::string{})});
        int code;
        while ((code = sqlite3_step(stmt.get())) == SQLITE_ROW)
        {
            auto proposal = json::parse(column(stmt.get(),1));
            auto base = proposal.value("base",json::object());
            rows.push_back({{"key",column(stmt.get(),0)},{"title",proposal.value("title",std::string{})},
                {"media",proposal.value("media",base.value("media",0))},{"episode",proposal.at("episode")},
                {"before",proposal.value("before",0)},{"offline",proposal.value("offline",false)},
                {"base",std::move(base)},{"revision",proposal.value("revision",std::string{})},
                {"status",proposal.value("status",json(nullptr))},{"repeat_count",proposal.value("repeat_count",json(nullptr))},
                {"start_rewatch",proposal.value("start_rewatch",false)},
                {"needs_review",proposal.value("needs_review",false)},
                {"review",proposal.value("review",json(nullptr))}});
        }
        if (code != SQLITE_DONE) throw std::runtime_error(sqlite3_errmsg(db));
        return rows;
    }

    json profile_store::effective(const std::string& category, const std::string& path, std::string* winning_scope) const
    {
        auto result = json::object();
        if (winning_scope) *winning_scope = "configuration";
        auto stmt = prepare(db, "SELECT scope,value FROM records WHERE category=? ORDER BY "
                                "CASE WHEN scope='global' THEN 0 WHEN scope LIKE 'folder:%' THEN 1 ELSE 2 END,length(scope)", {category});
        int code;
        while ((code = sqlite3_step(stmt.get())) == SQLITE_ROW)
        {
            auto scope = column(stmt.get(),0);
            if (scope == "global" || (!path.empty() && (scope == "file:" + path ||
                (scope.starts_with("folder:") && path.starts_with(scope.back()=='/' ? scope.substr(7) : scope.substr(7) + "/")))))
            {
                if (winning_scope) *winning_scope = scope == "global" ? "global" :
                    scope.starts_with("file:") ? "file override" : "folder profile";
                auto patch = json::parse(column(stmt.get(),1));
                if (category == "appearance" && patch.contains("preset")) result = json::object();
                if (category == "appearance")
                    for (const auto& [key, value] : patch.items())
                        if (key.ends_with("_layout") && value.is_object() && value.contains("preset")) result.erase(key);
                result.merge_patch(patch);
            }
        }
        if (code != SQLITE_DONE) throw std::runtime_error(sqlite3_errmsg(db));
        return result;
    }

    json profile_store::get(const std::string& category, const std::string& scope) const
    {
        auto stmt = prepare(db, "SELECT value FROM records WHERE category=? AND scope=?", {category,scope});
        const int code = sqlite3_step(stmt.get());
        if (code == SQLITE_ROW) return json::parse(column(stmt.get(), 0));
        if (code != SQLITE_DONE) throw std::runtime_error(sqlite3_errmsg(db));
        return json::object();
    }

    json profile_store::episode_watch(const std::string& viewer, int media, const std::string& episode) const
    {
        const auto series = viewer + "/" + std::to_string(media);
        auto stmt = prepare(db, "SELECT value FROM records WHERE category='watch' AND scope=? || "
                                "COALESCE((SELECT json_extract(value,'$.number') FROM records "
                                "WHERE category='cycle' AND scope=?),0)", {series + "/" + episode + "/",series});
        const int code = sqlite3_step(stmt.get());
        if (code == SQLITE_ROW) return json::parse(column(stmt.get(), 0));
        if (code != SQLITE_DONE) throw std::runtime_error(sqlite3_errmsg(db));
        return json::object();
    }

    // Linux file names need not be UTF-8. Replace bad bytes instead of throwing, so saving never stops the plugin.
    static std::string text(const json& value)
    {
        return value.dump(-1, ' ', false, json::error_handler_t::replace);
    }

    void profile_store::put(const std::string& category, const std::string& scope, const json& value)
    {
        execute(db, "INSERT INTO records VALUES(?,?,?) ON CONFLICT(category,scope) "
                    "DO UPDATE SET value=excluded.value WHERE records.value<>excluded.value",
                {category,scope,text(value)});
    }

    void profile_store::put_catalog(const std::string& key, const json& value, int64_t expires, const json& epoch)
    {
        execute(db, "INSERT INTO records SELECT 'cache',?,? WHERE "
                    "json(COALESCE((SELECT value FROM records WHERE category='generation' AND scope='cache'),'{}'))=json(?) "
                    "ON CONFLICT(category,scope) DO UPDATE SET value=excluded.value",
                {key,text(json{{"catalog",value},{"expires",expires},{"fetched",std::time(nullptr)}}),text(epoch)});
    }

    void profile_store::trim_catalog(int most)
    {
        execute(db, "DELETE FROM records WHERE category='cache' AND scope IN ("
                    "SELECT scope FROM records WHERE category='cache' "
                    "ORDER BY json_extract(value,'$.expires') DESC LIMIT -1 OFFSET CAST(? AS INTEGER))", {std::to_string(most)});
    }

    double profile_store::take_turn(const std::string& service, double spacing, int per_minute, int cost)
    {
        check(db, sqlite3_exec(db, "BEGIN IMMEDIATE", nullptr, nullptr, nullptr));
        try
        {
            const auto now = std::chrono::duration<double>(std::chrono::system_clock::now().time_since_epoch()).count();
            auto row = get("rate", service);
            auto when = row.value("next", 0.0);
            std::vector<double> times;
            if (const auto at = row.find("times"); at != row.end() && at->is_array())
                for (const auto& time : *at) if (time.is_number()) times.push_back(time.get<double>());
            // A place more than two minutes away came from a wrong clock.
            std::erase_if(times, [&](double time) { return time <= now - 60 || time > now + 120; });
            when = when > now + 120 ? now : std::max(now, when);
            for (int i = 0; i < cost; ++i)
            {
                const auto full = static_cast<int>(times.size()) - per_minute;
                if (per_minute > 0 && full >= 0) when = std::max(when, times[static_cast<size_t>(full)] + 60);
                times.push_back(when);
            }
            if (per_minute <= 0) times.clear();
            row["next"] = when + spacing;
            row["times"] = times;
            put("rate", service, row);
            check(db, sqlite3_exec(db, "COMMIT", nullptr, nullptr, nullptr));
            return when - now;
        }
        catch (...)
        {
            sqlite3_exec(db, "ROLLBACK", nullptr, nullptr, nullptr);
            throw;
        }
    }

    int profile_store::prune_expired(int64_t now)
    {
        // Expired lookups are never served, so they only take space.
        execute(db, "DELETE FROM records WHERE category IN ('cache','flight') "
                    "AND json_extract(value,'$.expires') < CAST(? AS INTEGER)", {std::to_string(now)});
        return sqlite3_changes(db);
    }

    void profile_store::save(const std::string& category, const std::string& scope, const json& patch)
    {
        std::string base = "value";
        if (category == "appearance")
        {
            for (const auto* key : {"anime_layout","audio_layout","video_layout","movie_layout",
                                    "tv_layout","recording_layout","stream_layout"})
                if (patch.contains(key) && patch.at(key).is_object() && patch.at(key).contains("preset"))
                    base = "json_remove(" + base + ",'$." + key + "')";
        }
        const auto sql = "INSERT INTO records VALUES(?,?,json_patch('{}',?)) ON CONFLICT(category,scope) DO UPDATE "
                        "SET value=json_patch(" + base + ",excluded.value)";
        execute(db, sql.c_str(), {category,scope,text(patch)});
    }

    void profile_store::clear(const std::string& category, const std::string& scope)
    {
        execute(db, "DELETE FROM records WHERE category=? AND scope=?", {category,scope});
    }
}
