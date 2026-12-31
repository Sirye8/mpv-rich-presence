// SPDX-License-Identifier: AGPL-3.0-or-later
#pragma once

#include <filesystem>
#include <nlohmann/json.hpp>
#include <sqlite3.h>

namespace mpvrp
{
    class profile_store
    {
        sqlite3* db = nullptr;
    public:
        explicit profile_store(const std::filesystem::path& path,
                               const std::filesystem::path& legacy = {});
        ~profile_store();
        profile_store(const profile_store&) = delete;
        profile_store& operator=(const profile_store&) = delete;
        void renew_pin(const std::string& owner, uint64_t expiry);
        void release_pin(const std::string& owner);
        void close_window(const std::string& owner);
        bool blocked(const std::string& path) const;
        bool has_watch_records() const;
        int version() const;
        int settings_revision() const;
        nlohmann::json get(const std::string& category, const std::string& scope) const;
        nlohmann::json episode_watch(const std::string& viewer, int media, const std::string& episode) const;
        // The account whose list is tracked. backend.py's tracker() makes the same choice.
        nlohmann::json tracking_account() const;
        // The first part of that account's record keys, empty when none is connected.
        static std::string viewer_key(const nlohmann::json& account);
        void put(const std::string& category, const std::string& scope, const nlohmann::json& value);
        void put_catalog(const std::string& key, const nlohmann::json& value, int64_t expires,
                         const nlohmann::json& epoch);
        void trim_catalog(int most);
        // Every window shares one limit per service. Takes the next free place and says how many seconds to wait for it.
        double take_turn(const std::string& service, double spacing, int per_minute = 0, int cost = 1);
        int prune_expired(int64_t now);
        nlohmann::json record_counts() const;
        nlohmann::json records(const std::string& category) const;
        nlohmann::json pending() const;
        nlohmann::json effective(const std::string& category, const std::string& path, std::string* winning_scope = nullptr) const;
        void save(const std::string& category, const std::string& scope, const nlohmann::json& patch);
        void clear(const std::string& category, const std::string& scope);
        // AniList's rate-limit wait, shared by every window: hold after a 429, held while it lasts.
        void hold_anilist(int seconds);
        bool anilist_held() const;
    };
}
