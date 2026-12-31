// SPDX-License-Identifier: AGPL-3.0-or-later
// Reading fields of answers from the internet, where any of them can be missing or of another type.
#pragma once

#include <nlohmann/json.hpp>

#include <string>

namespace mpvrp
{
    inline const nlohmann::json& child(const nlohmann::json& object, const char* name)
    {
        static const nlohmann::json none;
        const auto at = object.is_object() ? object.find(name) : object.end();
        return at == object.end() ? none : *at;
    }
    inline std::string text(const nlohmann::json& object, const char* name)
    {
        const auto& value = child(object, name);
        return value.is_string() ? value.get<std::string>() : std::string{};
    }
    inline double number(const nlohmann::json& object, const char* name)
    {
        const auto& value = child(object, name);
        return value.is_number() ? value.get<double>() : 0;
    }
    inline bool flag(const nlohmann::json& object, const char* name, bool otherwise = false)
    {
        const auto& value = child(object, name);
        return value.is_boolean() ? value.get<bool>() : otherwise;
    }
}
