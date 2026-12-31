// SPDX-License-Identifier: AGPL-3.0-or-later
#include "mpv_rich_presence/recognition/web.hpp"

namespace mpvrp::recognition
{
    anime_ref read_anime(const nlohmann::json& media)
    {
        const auto text = [](const nlohmann::json& object, const char* name)
        {
            const auto at = object.is_object() ? object.find(name) : object.end();
            return at != object.end() && at->is_string() ? at->get<std::string>() : std::string{};
        };
        const auto number = [](const nlohmann::json& object, const char* name) -> std::optional<int>
        {
            const auto at = object.is_object() ? object.find(name) : object.end();
            return at != object.end() && at->is_number_integer() ? std::optional(at->get<int>()) : std::nullopt;
        };
        const auto child = [](const nlohmann::json& object, const char* name) -> const nlohmann::json&
        {
            static const nlohmann::json none;
            const auto at = object.is_object() ? object.find(name) : object.end();
            return at == object.end() ? none : *at;
        };
        const auto id = number(media, "id");
        if (!id) return {};
        auto m = std::make_shared<anime>();
        m->id = *id;
        m->format = text(media, "format");
        m->status = text(media, "status");
        m->episodes = number(media, "episodes");
        m->duration = number(media, "duration");
        m->popularity = number(media, "popularity").value_or(0);
        m->mal = number(media, "idMal").value_or(0);
        m->rating = number(media, "averageScore").value_or(0);
        m->cover = text(child(media, "coverImage"), "large");
        m->year = number(child(media, "startDate"), "year");
        m->season_year = number(media, "seasonYear");
        const auto& title = child(media, "title");
        m->romaji = text(title, "romaji");
        m->english = text(title, "english");
        m->native = text(title, "native");
        if (const auto& synonyms = child(media, "synonyms"); synonyms.is_array()) for (const auto& s : synonyms) if (s.is_string()) m->synonyms.push_back(s.get<std::string>());
        if (const auto& edges = child(child(media, "relations"), "edges"); edges.is_array())
            for (const auto& edge : edges)
                if (const auto& node = child(edge, "node"); number(node, "id"))
                    m->relations.push_back({text(edge, "relationType"), *number(node, "id"), text(node, "format"), text(node, "type") == "ANIME"});
        return m;
    }
}
