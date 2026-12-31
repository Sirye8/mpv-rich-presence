// SPDX-License-Identifier: AGPL-3.0-or-later
#include "mpv_rich_presence/sidecars.hpp"
#include "mpv_rich_presence/json_fields.hpp"
#include "mpv_rich_presence/string_utils.hpp"

#include <algorithm>
#include <cctype>
#include <fstream>
#include <map>
#include <regex>
#include <vector>

namespace fs = std::filesystem;

namespace mpvrp
{
    namespace
    {
        std::string trimmed(std::string_view text)
        {
            const auto space = [](char c) { return std::isspace(static_cast<unsigned char>(c)) != 0; };
            while (!text.empty() && space(text.front())) text.remove_prefix(1);
            while (!text.empty() && space(text.back())) text.remove_suffix(1);
            return std::string(text);
        }

        std::optional<int> whole(const std::string& raw, int low, int high)
        {
            const auto text = trimmed(raw);
            if (text.empty() || text.size() > 10 || !std::all_of(text.begin(), text.end(), [](unsigned char c) { return std::isdigit(c); })) return {};
            const auto value = std::stoll(text);
            return value >= low && value <= high ? std::optional(static_cast<int>(value)) : std::nullopt;
        }

        void put_character(std::string& out, unsigned long code)
        {
            if (!code || code > 0x10FFFF || (code >= 0xD800 && code < 0xE000)) return;
            if (code < 0x80) out += static_cast<char>(code);
            else if (code < 0x800) { out += static_cast<char>(0xC0 | code >> 6); out += static_cast<char>(0x80 | (code & 63)); }
            else if (code < 0x10000) { out += static_cast<char>(0xE0 | code >> 12); out += static_cast<char>(0x80 | (code >> 6 & 63)); out += static_cast<char>(0x80 | (code & 63)); }
            else { out += static_cast<char>(0xF0 | code >> 18); out += static_cast<char>(0x80 | (code >> 12 & 63)); out += static_cast<char>(0x80 | (code >> 6 & 63)); out += static_cast<char>(0x80 | (code & 63)); }
        }

        std::string plain(std::string_view text)
        {
            static const std::map<std::string_view, char> named{{"amp", '&'}, {"lt", '<'}, {"gt", '>'}, {"quot", '"'}, {"apos", '\''}};
            std::string out;
            for (size_t i = 0; i < text.size(); ++i)
            {
                const auto end = text[i] == '&' ? text.find(';', i) : std::string_view::npos;
                if (end == std::string_view::npos || end - i > 10) { out += text[i]; continue; }
                const auto name = text.substr(i + 1, end - i - 1);
                if (const auto at = named.find(name); at != named.end()) out += at->second;
                else if (name.size() > 1 && name[0] == '#')
                    put_character(out, name[1] == 'x' ? std::strtoul(std::string(name.substr(2)).c_str(), nullptr, 16) : std::strtoul(std::string(name.substr(1)).c_str(), nullptr, 10));
                i = end;
            }
            return out;
        }

        // The root element's name and the text of its direct children. Nothing deeper is needed.
        struct element { std::string name, attributes, text; };
        struct document { std::string root; std::vector<element> children; };
        std::optional<document> read_xml(std::string_view text)
        {
            document out;
            std::vector<std::string> open;
            for (size_t i = 0; i < text.size();)
            {
                if (text[i] != '<')
                {
                    const auto end = std::min(text.find('<', i), text.size());
                    if (open.size() == 2) out.children.back().text += plain(text.substr(i, end - i));
                    i = end;
                    continue;
                }
                const auto skip = [&](std::string_view begin, std::string_view finish)
                {
                    if (!text.substr(i).starts_with(begin)) return false;
                    const auto end = text.find(finish, i + begin.size());
                    if (begin == "<![CDATA[" && open.size() == 2) out.children.back().text += text.substr(i + begin.size(), end == std::string_view::npos ? end : end - i - begin.size());
                    i = end == std::string_view::npos ? text.size() : end + finish.size();
                    return true;
                };
                if (skip("<?", "?>") || skip("<!--", "-->") || skip("<![CDATA[", "]]>")) continue;
                const auto end = text.find('>', i);
                if (end == std::string_view::npos) return {};
                auto tag = text.substr(i + 1, end - i - 1);
                i = end + 1;
                if (tag.starts_with('/'))
                {
                    if (open.empty() || trimmed(tag.substr(1)) != open.back()) return {};
                    open.pop_back();
                    if (open.empty()) return out;       // a page link may follow
                    continue;
                }
                const bool closed = tag.ends_with('/');
                if (closed) tag.remove_suffix(1);
                const auto space = std::min(tag.find_first_of(" \t\r\n"), tag.size());
                const std::string name(tag.substr(0, space));
                if (name.empty() || open.size() > 64) return {};
                if (open.empty()) out.root = name;
                else if (open.size() == 1) out.children.push_back({name, std::string(tag.substr(space)), ""});
                if (!closed) open.push_back(name);
                else if (open.empty()) return out;
            }
            return {};      // never closed
        }

        std::string read_file(const fs::path& path, size_t most)
        {
            std::error_code error;
            if (!fs::is_regular_file(path, error)) return {};
            std::ifstream file(path, std::ios::binary);
            std::string out(most + 1, '\0');
            file.read(out.data(), static_cast<std::streamsize>(out.size()));
            out.resize(static_cast<size_t>(std::max<std::streamsize>(0, file.gcount())));
            if (out.size() > most) out.clear();
            return out;
        }
    }

    sidecar read_nfo(std::string_view text, bool* episode_file)
    {
        sidecar out;
        if (episode_file) *episode_file = false;
        const auto links = [&]
        {
            const std::string all(text);
            static const std::regex tmdb(R"(themoviedb\.org/(movie|tv)/(\d{1,9}))"), imdb(R"(imdb\.com/title/(tt\d{5,10}))");
            std::smatch m;
            if (std::regex_search(all, m, tmdb)) { out.kind = m[1]; out.tmdb = std::stoi(m[2]); }
            if (std::regex_search(all, m, imdb)) out.imdb = m[1];
            return out;
        };
        const auto start = text.find('<');
        if (start == std::string_view::npos) return links();
        // Declarations can expand entities. Real library files never need them.
        auto upper = std::string(text);
        std::transform(upper.begin(), upper.end(), upper.begin(), [](unsigned char c) { return static_cast<char>(std::toupper(c)); });
        if (upper.find("<!DOCTYPE") != std::string::npos || upper.find("<!ENTITY") != std::string::npos) return out;
        const auto xml = read_xml(text.substr(start));
        if (!xml) return links();
        const bool episode = xml->root == "episodedetails";
        if (xml->root != "movie" && xml->root != "tvshow" && !episode) return out;
        if (episode_file) *episode_file = episode;
        out.kind = xml->root == "movie" ? "movie" : "tv";
        const auto find = [&](const char* name)
        {
            const auto at = std::find_if(xml->children.begin(), xml->children.end(), [&](const auto& e) { return e.name == name; });
            return at == xml->children.end() ? std::string{} : trimmed(at->text);
        };
        out.title = truncate_utf8_bytes(find(episode ? "showtitle" : "title"), 256);        // an episode file's own title names the episode
        auto year = find("year");
        if (year.empty()) year = find("premiered").substr(0, 4);
        out.year = whole(year, 1870, 2200).value_or(0);
        if (episode)
        {
            const auto season = whole(find("season"), 0, 999), number = whole(find("episode"), 1, 9999);
            if (season && number) { out.season = season; out.episode = number; }
        }
        std::map<std::string, std::string> ids;
        for (const auto& e : xml->children)
            if (e.name == "uniqueid")
            {
                static const std::regex type(R"(\btype\s*=\s*["']([^"']*)["'])");
                std::smatch m;
                ids[std::regex_search(e.attributes, m, type) ? to_lower(m[1].str()) : ""] = trimmed(e.text);
            }
        for (const auto* name : {"tmdb", "imdb"}) if (const auto old = find((std::string(name) + "id").c_str()); !old.empty()) ids.try_emplace(name, old);
        out.tmdb = whole(ids["tmdb"], 1, 2147483647).value_or(0);
        static const std::regex imdb(R"(tt\d{5,10})");
        if (std::regex_match(ids["imdb"], imdb)) out.imdb = ids["imdb"];
        return out;
    }

    sidecar find_sidecars(const fs::path& video)
    {
        sidecar out;
        auto own = video;
        if (const auto data = nlohmann::json::parse(read_file(own.replace_extension(".mpv-rp.json"), 4096), nullptr, false); data.is_object())
        {
            const auto whole_number = [&](const char* name, int low, int high)
            {
                const auto& value = child(data, name);
                return value.is_number_integer() && value >= low && value <= high ? std::optional(value.get<int>()) : std::nullopt;
            };
            const auto kind = text(data, "kind");
            if (const auto id = whole_number("tmdb", 1, 2147483647); id && (kind == "movie" || kind == "tv"))
            {
                out.kind = kind;
                out.tmdb = *id;
                if (kind == "tv")
                    if (const auto season = whole_number("season", 0, 999), episode = whole_number("episode", 1, 999); season && episode) { out.season = season; out.episode = episode; }
                return out;
            }
        }
        const auto folder = video.parent_path();
        own = video;
        for (const auto& path : {own.replace_extension(".nfo"), folder / "movie.nfo", folder / "tvshow.nfo", folder.parent_path() / "tvshow.nfo"})
        {
            const auto text = read_file(path, 64 * 1024);
            if (text.empty()) continue;
            bool episode = false;
            auto found = read_nfo(text, &episode);
            const auto name = path_utf8(path.filename());
            const auto take = [&](const char* field, auto& mine, const auto& theirs, bool given) { if (given && !out.origin.contains(field)) { mine = theirs; out.origin[field] = name; } };
            take("kind", out.kind, found.kind, !found.kind.empty());
            take("title", out.title, found.title, !found.title.empty());
            take("season", out.season, found.season, found.season.has_value());
            take("episode", out.episode, found.episode, found.episode.has_value());
            if (episode) continue;      // an episode's ids and year belong to the episode, not the show
            take("year", out.year, found.year, found.year != 0);
            take("tmdb", out.tmdb, found.tmdb, found.tmdb != 0);
            take("imdb", out.imdb, found.imdb, !found.imdb.empty());
        }
        return out;
    }
}
