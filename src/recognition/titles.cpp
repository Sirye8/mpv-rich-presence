// SPDX-License-Identifier: AGPL-3.0-or-later
#include "mpv_rich_presence/recognition/titles.hpp"
#include "mpv_rich_presence/recognition/pattern.hpp"
#include "mpv_rich_presence/recognition/score.hpp"

#include <sqlite3.h>

#include <algorithm>
#include <climits>

namespace mpvrp::recognition
{
    namespace
    {
        std::string digits(const std::string& text)
        {
            std::string out;
            for (const auto c : text) if (c >= '0' && c <= '9') out += c;
            return out;
        }

        std::string reversed(const std::string& text)
        {
            auto letters = wide(text);
            std::reverse(letters.begin(), letters.end());
            return narrow(letters);
        }

        void bind(sqlite3_stmt* statement, int place, const std::string& text)
        {
            sqlite3_bind_text(statement, place, text.data(), static_cast<int>(text.size()), SQLITE_TRANSIENT);
        }

        std::string column(sqlite3_stmt* statement, int place)
        {
            const auto* text = reinterpret_cast<const char*>(sqlite3_column_text(statement, place));
            return text ? std::string(text, static_cast<size_t>(sqlite3_column_bytes(statement, place))) : std::string{};
        }
    }

    void title_list::close()
    {
        for (auto*& statement : statements) { sqlite3_finalize(statement); statement = nullptr; }
        sqlite3_close(database);
        database = nullptr;
        missing = false;
    }

    sqlite3_stmt* title_list::prepare(size_t slot, const char* sql)
    {
        if (missing) return nullptr;
        if (!database)
        {
            if (sqlite3_open_v2(path.c_str(), &database, SQLITE_OPEN_READONLY | SQLITE_OPEN_NOMUTEX, nullptr) != SQLITE_OK)
            {
                close();
                missing = true;
                return nullptr;
            }
            sqlite3_exec(database, "PRAGMA cache_size=-512; PRAGMA mmap_size=0;", nullptr, nullptr, nullptr);
        }
        auto*& statement = statements[slot];
        if (!statement && sqlite3_prepare_v2(database, sql, -1, &statement, nullptr) != SQLITE_OK)
        {
            close();
            missing = true;     // not our file, or a damaged one: recognition goes on without it
            return nullptr;
        }
        sqlite3_reset(statement);
        return statement;
    }

    std::vector<std::pair<int, int>> title_list::exact(kind list, const std::string& key)
    {
        std::vector<std::pair<int, int>> out;
        auto* statement = prepare(0, "SELECT place,id FROM names WHERE list=?1 AND size=?2 AND name=?3 ORDER BY place");
        if (!statement) return out;
        sqlite3_bind_int(statement, 1, list);
        sqlite3_bind_int(statement, 2, static_cast<int>(length(key)));
        bind(statement, 3, key);
        while (sqlite3_step(statement) == SQLITE_ROW) out.emplace_back(sqlite3_column_int(statement, 0), sqlite3_column_int(statement, 1));
        return out;
    }

    // The closest names at most this many letters away that share their first or their last letters.
    std::vector<std::string> title_list::similar(kind list, const std::string& key, size_t most, size_t start, size_t end, size_t shortest)
    {
        std::vector<std::string> best;
        const auto wanted = digits(key);
        const auto size = length(key);
        for (const bool backwards : {false, true})
        {
            auto* statement = backwards
                ? prepare(1, "SELECT name FROM ends WHERE list=?1 AND size=?2 AND name>=?3 AND name<?4")
                : prepare(2, "SELECT DISTINCT name FROM names WHERE list=?1 AND size=?2 AND name>=?3 AND name<?4");
            if (!statement) return {};
            const auto from = first(backwards ? reversed(key) : key, backwards ? end : start);
            const auto to = from + "\xF4\x8F\xBF\xBF";
            for (auto n = std::max(shortest, size - most); n <= size + most; ++n)
            {
                sqlite3_reset(statement);
                sqlite3_bind_int(statement, 1, list);
                sqlite3_bind_int(statement, 2, static_cast<int>(n));
                bind(statement, 3, from);
                bind(statement, 4, to);
                while (sqlite3_step(statement) == SQLITE_ROW)
                {
                    auto name = column(statement, 0);
                    if (backwards) name = reversed(name);
                    if (digits(name) != wanted) continue;
                    const auto off = recognition::distance(key, name);
                    if (off > most) continue;
                    if (off < most) { best.clear(); most = off; }
                    if (std::find(best.begin(), best.end(), name) == best.end()) best.push_back(std::move(name));
                }
            }
        }
        std::sort(best.begin(), best.end());
        return best;
    }

    std::vector<int> title_list::anime(const std::string& title)
    {
        const auto a = without_spaces(norm(title));
        if (length(a) < 4) return {};
        std::vector<int> out;
        const auto put = [&](const std::string& key) { for (const auto& [place, id] : exact(anime_names, key)) if (std::find(out.begin(), out.end(), id) == out.end()) out.push_back(id); };
        std::vector<std::string> tries{a};
        if (const auto base = RX(R"((?:the)?(?:movie|animation|ova|oad|special|specials|tv|season\d+|part\d+|s\d+|\d{1,4}|ii|iii|iv)+$)").replace(a, ""); base != a && length(base) >= 4) tries.push_back(base);
        for (const auto& x : tries) put(x);
        if (out.empty())      // a letter or two wrong
            for (const auto& x : tries)
            {
                const auto close = similar(anime_names, x, length(x) < 9 ? 1 : 2, 2, 3, 3);
                for (const auto& key : close) put(key);
                if (!close.empty()) break;
            }
        if (out.empty() && length(a) >= 12)      // a name with something behind it: "narutotheroadtoninja"
            for (auto n = length(a) - 1; n > 8 && out.empty(); --n) put(first(a, n));
        if (out.size() > 10) out.resize(10);
        return out;
    }

    std::string title_list::apart(const std::string& title)
    {
        if (!all_alnum(title)) return {};
        const auto a = norm(title);
        const auto m = RX(R"((ova|oad|specials?|tv|the ?movie|movie|season ?\d+|\d(?:st|nd|rd|th) ?season)$)", true).search(a);
        if (!m || length(a) != length(title) || exact(anime_names, a).size()) return {};
        const auto head = a.substr(0, m.start());
        if (length(head) < 4 || exact(anime_names, head).empty()) return {};
        const auto whole = first(title, length(head));
        const auto rest = title.substr(whole.size());
        return whole + " " + RX(R"((?i)season(?=\d)|(?<=\d..)season)").replace(rest, [&](const match& z) { return z.end() < rest.size() ? z[0] + " " : " " + z[0]; });
    }

    std::vector<title_list::known> title_list::western(const std::string& title, bool show)
    {
        const auto list = show ? show_names : film_names;
        const auto a = without_spaces(norm(title));
        std::vector<std::pair<size_t, int>> places;
        for (const auto& [place, id] : exact(list, a)) places.emplace_back(0, place);
        if (places.empty() && length(a) >= 4)
            for (const auto& key : similar(list, a, length(a) < 9 ? 1 : 2, 1, 2, 4))
                if (const auto rows = exact(list, key); !rows.empty()) places.emplace_back(recognition::distance(a, key), rows.front().first);
        std::sort(places.begin(), places.end());
        std::vector<known> out;
        for (const auto& [off, place] : places)
        {
            auto* statement = prepare(3, "SELECT name FROM main_names WHERE list=?1 AND place=?2");
            if (!statement) break;
            sqlite3_bind_int(statement, 1, list);
            sqlite3_bind_int(statement, 2, place);
            if (sqlite3_step(statement) != SQLITE_ROW) continue;
            const auto name = column(statement, 0);
            if (std::none_of(out.begin(), out.end(), [&](const auto& x) { return x.letters_off == off && x.name == name; })) out.push_back({off, name});
            if (out.size() == 2) break;
        }
        return out;
    }

    double title_list::word(const std::string& text)
    {
        auto* statement = prepare(4, "SELECT weight FROM words WHERE word=?1");
        if (!statement) return 0;
        bind(statement, 1, text);
        return sqlite3_step(statement) == SQLITE_ROW ? sqlite3_column_double(statement, 0) : 0;
    }
}
