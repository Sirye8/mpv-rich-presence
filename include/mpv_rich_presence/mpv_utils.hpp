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
#include <nlohmann/json_fwd.hpp>
#include <string>
#include <vector>

namespace mpvrp
{
    auto mpv_print(mpv_handle* ctx, std::string_view str) -> int;

    auto mpv_show(mpv_handle* ctx, const std::string& str) -> int;

    std::string get_mpv_string(mpv_handle* ctx, const char* name);

    std::string get_mpv_osd_string(mpv_handle* ctx, const char* name);

    int get_mpv_int(mpv_handle* ctx, const char* name);

    double get_mpv_double(mpv_handle* ctx, const char* name);

    // Sets a property to a value with its own types. mpv gets to it when it can.
    void set_mpv_native(mpv_handle* ctx, const char* name, const nlohmann::json& value);

    // Runs a program until it ends or playback stops, and returns what it wrote. Not for the main loop.
    std::string run_program(mpv_handle* ctx, std::vector<std::string> arguments);
}
