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

#include "mpv_rich_presence/rich_presence_state.hpp"

namespace mpvrp
{
    // Saved rules for the current file, and whether they allow this window to share or look anything up.
    bool passes_configured_folders(const rich_presence_state& state);
    bool folder_exception_active(const rich_presence_state& state);
    // The path in what mpv-aura-osd says about a private file, or nothing while it is not private.
    std::string private_path(const mpv_node& node);
    // Whether the open file was made private in mpv-aura-osd.
    bool private_elsewhere(const rich_presence_state& state);
    bool local_permission(const rich_presence_state& state);
    // Reads every saved rule for state.scope_path. Throws when the database cannot be read; the state
    // then keeps its previous rules, and profiles_unread stops sharing until a later read succeeds.
    void read_profiles(rich_presence_state& state);
}
