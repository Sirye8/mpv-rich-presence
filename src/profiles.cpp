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

#include "mpv_rich_presence/profiles.hpp"

#include "mpv_rich_presence/string_utils.hpp"

namespace mpvrp
{
    bool passes_configured_folders(const rich_presence_state& state)
    {
        const auto mode = state.folder_filter.find("mode");
        const auto& active_mode = mode == state.folder_filter.end() ? state.folder_filter_mode : mode->get_ref<const std::string&>();
        return passes_resolved_folder_filter(state.resolved_file_path, active_mode,
            state.folder_filter.contains("folders") ? state.panel_folders : state.folder_list);
    }

    bool folder_exception_active(const rich_presence_state& state)
    {
        return !state.scope_path.empty() && !state.scope_path.starts_with("stream-") &&
            (state.folder_session_exception || state.folder_exception == state.scope_path);
    }

    std::string private_path(const mpv_node& node)
    {
        if (node.format != MPV_FORMAT_NODE_MAP || !node.u.list) return {};
        std::string path;
        bool on = false;
        for (int i = 0; i < node.u.list->num; ++i)
        {
            const std::string_view key = node.u.list->keys[i];
            const auto& value = node.u.list->values[i];
            if (key == "path" && value.format == MPV_FORMAT_STRING) path = value.u.string;
            if (key == "on") on = value.format == MPV_FORMAT_FLAG && value.u.flag != 0;
        }
        return on ? path : std::string{};
    }

    bool private_elsewhere(const rich_presence_state& state)
    {
        return !state.private_path.empty() && state.private_path == state.current_file_path;
    }

    bool local_permission(const rich_presence_state& state)
    {
        return state.config_received && !state.store_failed && !state.private_session && !private_elsewhere(state) && !state.profiles_unread
            && !state.hard_block && !state.privacy.value("block_lookup", false)
            && (state.media_has_audio || state.media_has_video)
            && (folder_exception_active(state) || passes_configured_folders(state));
    }

    void read_profiles(rich_presence_state& state)
    {
        if (state.store)
        {
            // Read everything before changing anything. A busy database can fail any read; the state
            // then keeps all of its previous rules, so the next pass still sees what changed.
            auto& store = *state.store;
            const auto path = state.scope_path;
            std::string privacy_scope, appearance_scope, match_scope, provider_scope, source_scope;
            nlohmann::json privacy, appearance, correction, provider, recognition_options, prompt_options, personal_options, sources, tracking,
                scrobbling, folder_filter;
            bool hard_block = false, yield_idle_pin = false;
            int version = -1, revision = -1;
            try
            {
                version = store.version();
                revision = store.settings_revision();
                privacy = store.effective("privacy", path, &privacy_scope);
                hard_block = store.blocked(path);
                appearance = store.effective("appearance", path, &appearance_scope);
                correction = store.effective("match", path, &match_scope);
                provider = store.effective("provider", path, &provider_scope);
                if (provider_scope != "file override" && provider.value("kind", std::string{}) == "tv")
                    provider = store.get("provider", "file:" + path);
                recognition_options = store.get("recognition-options", "global");
                prompt_options = store.get("recognition-prompt", "global");
                personal_options = store.get("personal-videos", "global");
                sources = store.effective("sources", path, &source_scope);
                tracking = store.effective("tracking", path);
                scrobbling = store.effective("scrobbling", path);
                folder_filter = store.get("folder-filter", "global");
                yield_idle_pin = store.get("panel", "global").value("yield_idle_pin", false);
            }
            catch (...)
            {
                // Share nothing: the rules for this file are unknown, and the ones held may belong to the last file.
                state.profiles_unread = true;
                state.store_version = state.settings_revision = -1;
                throw;
            }
            state.privacy = std::move(privacy);
            state.privacy_scope = std::move(privacy_scope);
            state.hard_block = hard_block;
            state.appearance = std::move(appearance);
            state.appearance_scope = std::move(appearance_scope);
            state.correction = std::move(correction);
            state.match_scope = std::move(match_scope);
            state.provider = std::move(provider);
            state.provider_scope = std::move(provider_scope);
            state.recognition_options = std::move(recognition_options);
            state.prompt_options = std::move(prompt_options);
            state.personal_options = std::move(personal_options);
            state.pick.judged = false;
            state.pick.check_saved = true;
            state.sources = std::move(sources);
            state.source_scope = std::move(source_scope);
            state.tracking = std::move(tracking);
            state.scrobbling = std::move(scrobbling);
            state.folder_filter = std::move(folder_filter);
            state.yield_idle_pin = yield_idle_pin;
            state.panel_folders = state.folder_filter.value("folders", std::vector<std::string>{});
            state.store_version = version;
            state.settings_revision = revision;
            // Sharing was held back. Publish now instead of at the next periodic update.
            if (state.profiles_unread) state.force_update = true;
            state.profiles_unread = false;
        }
        if (!state.appearance.contains("preset")) state.appearance["preset"] = state.config_preset;
        const auto templates = state.appearance.dump();
        state.lastfm_fields = templates.find("{plays}") != std::string::npos || templates.find("{loved}") != std::string::npos;
        if (!state.sources.contains("source")) state.sources["source"] = state.config_source;
    }
}
