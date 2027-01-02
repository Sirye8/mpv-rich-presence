// This file is part of mpv-rich-presence.
// Copyright (c) 2026 Alden Wu.
// Copyright (c) 2026 Youssef M. (Sirye8).
//
// mpv-rich-presence is free software: you can redistribute it and/or modify it
// under the terms of the GNU Affero General Public License as published by the
// Free Software Foundation, either version 3 of the License, or (at your
// option) any later version.
//
// mpv-rich-presence is distributed in the hope that it will be useful, but
// WITHOUT ANY WARRANTY; without even the implied warranty of MERCHANTABILITY or
// FITNESS FOR A PARTICULAR PURPOSE. See the GNU Affero General Public License
// for more details.
//
// You should have received a copy of the GNU Affero General Public License
// along with mpv-rich-presence. If not, see <https://www.gnu.org/licenses/>.

#pragma once

#include <mpv/client.h>

#include <chrono>
#include <memory>
#include <optional>
#include <set>
#include <string>
#include <vector>

#include "mpv_rich_presence/store.hpp"
#include "mpv_rich_presence/activity.hpp"
#include "mpv_rich_presence/discord_api.hpp"
#include "mpv_rich_presence/discord_utils.hpp"

namespace mpvrp
{
    class image_loader;
    class lookup_worker;
    struct lookup_job;
    struct lookup_outcome;

    struct rich_presence_state
    {
        mpv_handle* mpv = nullptr;

        std::unique_ptr<discord_client> discord = nullptr;
        std::shared_ptr<discord_api_importer> discord_api = nullptr;

        std::optional<bool> is_enabled = std::nullopt;
        uint64_t application_id = 0;
        uint64_t session_start = 0, file_session = 0;
        std::unique_ptr<profile_store> store;
        std::filesystem::path database_path;
        int catalog_cache_hours = 24;
        bool store_failed = false, hidden_until_exit = false;
        std::string appearance_scope = "configuration", match_scope = "configuration", source_scope = "configuration";
        int store_version = -1;
        int settings_revision = -1;
        std::string privacy_scope = "configuration";
        // The last saved-data error in the main loop; passes retry until one succeeds.
        std::string store_error;
        std::chrono::steady_clock::time_point store_error_time{};
        std::string scope_path, last_sdk = "Waiting";
        bool hard_block = false;
        // Saved rules could not all be read for this file; nothing is shared until they are.
        bool profiles_unread = false;
        // The database paths from setup, kept so a store that failed to open is retried.
        nlohmann::json store_setup;
        std::chrono::steady_clock::time_point store_retry{};
        bool pinned_elsewhere = false, pinned_here = false;
        bool yield_idle_pin = false;
        bool private_session = false, hidden_file = false;
        // The path that mpv-aura-osd says is private, or nothing. Never saved.
        std::string private_path;
        std::chrono::steady_clock::time_point hide_until{};
        std::string config_preset = "original";
        std::string config_source = "auto";
        nlohmann::json appearance = nlohmann::json::object(), privacy = nlohmann::json::object();
        nlohmann::json sources = nlohmann::json::object();
        nlohmann::json provider = nlohmann::json::object();
        std::string provider_scope;
        nlohmann::json correction = nlohmann::json::object(), tracking = nlohmann::json::object();
        std::string snapshot_request, panel_page, panel_records, last_notice;
        std::string ask_offer, ask_payload, dismissed_ask;
        std::string card_image; // the artwork the prompts know about
        // What other scripts in this player were told. The cover is only loaded while one of them asks for it.
        nlohmann::json told_playing;
        bool linked = false;
        std::string link_cover, link_cover_file, link_cover_colour;
        // Settings changed from the panel, newest last, as they were before.
        struct settings_change { std::string category, scope; nlohmann::json before; std::chrono::steady_clock::time_point time; };
        std::vector<settings_change> undo;
        bool config_received = false;

        bool media_has_audio = false;
        bool media_has_video = false;
        std::string album, channel;
        std::string media_artist = "";
        std::string media_title = "";
        std::string track_title;

        // Recognition. The worker looks files up on its own thread; everything here belongs to the main loop.
        std::shared_ptr<image_loader> images;        // avatars and covers for the panel
        std::shared_ptr<lookup_worker> lookup;
        std::shared_ptr<lookup_job> media;                      // what the player says about the open file
        std::shared_ptr<const lookup_job> asked;                // what was last sent to the worker
        std::shared_ptr<const lookup_outcome> found;            // its answer for that
        bool look_again = false, ask_services = false;          // the second one skips saved answers
        std::string lookup_page;                                // the panel page that hears about a saved choice
        nlohmann::json recognition_options = nlohmann::json::object();
        nlohmann::json prompt_options = nlohmann::json::object(), personal_options = nlohmann::json::object();

        // The prompt that asks which title a file is.
        struct
        {
            std::string id;                                     // the offer on screen, empty without one
            std::shared_ptr<const lookup_outcome> of;           // what was last judged
            bool check_saved = false;                           // settings changed, maybe the choice this file has
            bool judged = false, closed = false, manual = false, holding = false;
            std::string search;                                 // a search it waits for
            std::set<std::string> quiet;                        // series that stay quiet until mpv closes
            int count = 0;
            std::string listing;                                // the search that fills the picker when the answer came without titles
            nlohmann::json listed;
        } pick;

        int last_playback_paused = -1;
        int last_published_paused = -1;
        int last_caching_state = 0;
        bool was_active_instance = false;
        bool publish_pending = false, presence_wanted = false;
        uint64_t publish_generation = 0;
        uint64_t last_published_ms = 0;
        double last_reported_pos = -1.0;
        std::chrono::steady_clock::time_point last_activity_update;

        int pause_timeout_seconds = 1800;
        // Last.fm scrobbling settings for the current file, and whether card templates use Last.fm fields.
        nlohmann::json scrobbling = nlohmann::json::object();
        bool lastfm_fields = false;
        bool scrobble_allowed = false;
        std::chrono::steady_clock::time_point pause_start_time;
        uint64_t pause_start_epoch_ms = 0;
        bool rpc_hidden_by_timeout = false;

        std::string folder_filter_mode = "disabled";
        std::vector<std::string> folder_list;
        std::vector<std::string> panel_folders;
        nlohmann::json folder_filter = nlohmann::json::object();
        std::string folder_exception;
        bool folder_session_exception = false;

        std::string current_file_path;
        // current_file_path resolved once per file. Resolving can reach a network drive, so the
        // folder filter, which runs many times a second, reads this instead.
        std::string resolved_file_path;

        std::string instance_id = "";

        // Presence state tracking
        bool is_rpc_visible = false;
        bool force_update = false;
        bool needs_retry = false;
        std::chrono::steady_clock::time_point last_error_time;
        int retry_backoff_ms = 0;
        std::chrono::steady_clock::time_point last_heartbeat;

        ~rich_presence_state()
        {
            lookup.reset();         // waits for the thread
            discord.reset();
            discord_api.reset();
        }
    };
}
