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

#include "mpv_rich_presence/mpv_utils.hpp"

#include <array>
#include <format>
#include <string>

using namespace mpvrp;

auto mpvrp::mpv_print(mpv_handle* ctx, std::string_view str) -> int
{
    auto full_str = std::format("[{}] {}", mpv_client_name(ctx), str);
    auto args = std::array<const char*, 3> { "print-text", full_str.c_str(), nullptr };
    return mpv_command(ctx, args.data());
}

auto mpvrp::mpv_show(mpv_handle* ctx, const std::string& str) -> int
{
    auto args = std::array<const char*, 3> { "show-text", str.c_str(), nullptr };
    return mpv_command(ctx, args.data());
}

std::string mpvrp::get_mpv_string(mpv_handle* ctx, const char* name)
{
    char* val = nullptr;
    if (mpv_get_property(ctx, name, MPV_FORMAT_STRING, &val) >= 0 && val)
    {
        std::string res(val);
        mpv_free(val);
        return res;
    }
    return {};
}

std::string mpvrp::get_mpv_osd_string(mpv_handle* ctx, const char* name)
{
    char* val = nullptr;
    if (mpv_get_property(ctx, name, MPV_FORMAT_OSD_STRING, &val) >= 0 && val)
    {
        std::string res(val);
        mpv_free(val);
        return res;
    }
    return {};
}

int mpvrp::get_mpv_int(mpv_handle* ctx, const char* name)
{
    int64_t value = 0;
    mpv_get_property(ctx, name, MPV_FORMAT_INT64, &value);
    return static_cast<int>(value);
}

double mpvrp::get_mpv_double(mpv_handle* ctx, const char* name)
{
    double value = 0;
    mpv_get_property(ctx, name, MPV_FORMAT_DOUBLE, &value);
    return value;
}

std::string mpvrp::run_program(mpv_handle* ctx, std::vector<std::string> arguments)
{
    const auto text = [](std::string& value) { mpv_node node{}; node.format = MPV_FORMAT_STRING; node.u.string = value.data(); return node; };
    const auto yes = [] { mpv_node node{}; node.format = MPV_FORMAT_FLAG; node.u.flag = 1; return node; };
    std::vector<mpv_node> items;
    for (auto& argument : arguments) items.push_back(text(argument));
    mpv_node_list list{static_cast<int>(items.size()), items.data(), nullptr};
    mpv_node all{};
    all.format = MPV_FORMAT_NODE_ARRAY;
    all.u.list = &list;

    std::string name = "subprocess", keys[] = {"name", "args", "playback_only", "capture_stdout", "capture_stderr"};
    char* key_list[] = {keys[0].data(), keys[1].data(), keys[2].data(), keys[3].data(), keys[4].data()};
    mpv_node values[] = {text(name), all, yes(), yes(), yes()};
    mpv_node_list map{5, values, key_list};
    mpv_node command{}, result{};
    command.format = MPV_FORMAT_NODE_MAP;
    command.u.list = &map;
    if (mpv_command_node(ctx, &command, &result) < 0) return {};

    std::string out;
    if (result.format == MPV_FORMAT_NODE_MAP)
        for (int i = 0; i < result.u.list->num; ++i)
        {
            const auto& value = result.u.list->values[i];
            if (std::string_view(result.u.list->keys[i]) != "stdout") continue;
            if (value.format == MPV_FORMAT_BYTE_ARRAY) out.assign(static_cast<const char*>(value.u.ba->data), value.u.ba->size);
            else if (value.format == MPV_FORMAT_STRING) out = value.u.string;
        }
    mpv_free_node_contents(&result);
    return out;
}
