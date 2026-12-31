// SPDX-License-Identifier: AGPL-3.0-or-later
// Builds the read-only name file the plugin looks titles up in: make-titles <data folder> <output>.
// It uses the plugin's own norm(), so a name is stored exactly the way it is asked for.
#include "mpv_rich_presence/recognition/pattern.hpp"

#include <nlohmann/json.hpp>
#include <sqlite3.h>

#include <algorithm>
#include <cstdio>
#include <filesystem>
#include <fstream>
#include <map>
#include <set>
#include <stdexcept>

using namespace mpvrp::recognition;

namespace
{
    struct output
    {
        sqlite3* database = nullptr;
        explicit output(const std::filesystem::path& path)
        {
            std::filesystem::remove(path);
            if (sqlite3_open(path.u8string().empty() ? "" : reinterpret_cast<const char*>(path.u8string().c_str()), &database) != SQLITE_OK) throw std::runtime_error("Cannot create the name file");
            run("PRAGMA page_size=4096; PRAGMA journal_mode=OFF; PRAGMA synchronous=OFF;"
                "CREATE TABLE names(list INT,size INT,name TEXT,place INT,id INT,PRIMARY KEY(list,size,name,place)) WITHOUT ROWID;"
                "CREATE TABLE ends(list INT,size INT,name TEXT,PRIMARY KEY(list,size,name)) WITHOUT ROWID;"
                "CREATE TABLE main_names(list INT,place INT,name TEXT,PRIMARY KEY(list,place)) WITHOUT ROWID;"
                "CREATE TABLE words(word TEXT PRIMARY KEY,weight REAL) WITHOUT ROWID; BEGIN;");
        }
        ~output() { sqlite3_close(database); }
        void run(const char* sql) { if (sqlite3_exec(database, sql, nullptr, nullptr, nullptr) != SQLITE_OK) throw std::runtime_error(sqlite3_errmsg(database)); }
        template <typename... Values> void put(const char* sql, const Values&... values)
        {
            sqlite3_stmt* statement = nullptr;
            if (sqlite3_prepare_v2(database, sql, -1, &statement, nullptr) != SQLITE_OK) throw std::runtime_error(sqlite3_errmsg(database));
            int place = 0;
            (bind(statement, ++place, values), ...);
            const auto result = sqlite3_step(statement);
            sqlite3_finalize(statement);
            if (result != SQLITE_DONE) throw std::runtime_error(sqlite3_errmsg(database));
        }
        static void bind(sqlite3_stmt* s, int place, int value) { sqlite3_bind_int(s, place, value); }
        static void bind(sqlite3_stmt* s, int place, double value) { sqlite3_bind_double(s, place, value); }
        static void bind(sqlite3_stmt* s, int place, const std::string& value) { sqlite3_bind_text(s, place, value.data(), static_cast<int>(value.size()), SQLITE_TRANSIENT); }

        void name(int list, const std::string& key, int place, int id)
        {
            auto letters = wide(key);
            const auto size = static_cast<int>(letters.size());
            put("INSERT OR IGNORE INTO names VALUES(?1,?2,?3,?4,?5)", list, size, key, place, id);
            std::reverse(letters.begin(), letters.end());
            put("INSERT OR IGNORE INTO ends VALUES(?1,?2,?3)", list, size, narrow(letters));
        }
    };

    nlohmann::json read(const std::filesystem::path& path)
    {
        std::ifstream file(path, std::ios::binary);
        if (!file) throw std::runtime_error("Missing " + path.string());
        return nlohmann::json::parse(file);
    }
}

int main(int count, char** arguments)
{
    try
    {
        if (count != 3) throw std::runtime_error("Usage: make-titles <data folder> <output>");
        const std::filesystem::path data(arguments[1]);
        output out(arguments[2]);

        const regex season(R"((?i)[,:]?\s*(?:season|saison|staffel|part|temporada)\s*\d+(?: (?:de|of) )?|^(?:primera|segunda|tercera) temporada de |^stagione di |\s*\((?:film|anime|tv series|\d{4})[^)]*\))");
        int place = 0;
        for (const auto& row : read(data / "anime.json"))
        {
            for (size_t i = 1; i < row.size(); ++i)
            {
                const auto name = row[i].get<std::string>();
                for (const auto& text : {name, season.replace(name, "")})
                    if (const auto key = without_spaces(norm(text)); length(key) >= 3) out.name(0, key, place, row[0].get<int>());
            }
            ++place;
        }

        std::map<std::string, double> words_;
        std::vector<std::string> own;
        std::ifstream list(data / "words.txt");
        for (std::string word; list >> word;) { words_[word] = 1; own.push_back(word); }
        for (const auto& [file, kind, known] : {std::tuple{"films.json", 1, 4000}, std::tuple{"shows.json", 2, 2000}})
        {
            place = 0;
            for (const auto& row : read(data / file))
            {
                const auto main = row[0].get<std::string>();
                out.put("INSERT INTO main_names VALUES(?1,?2,?3)", kind, place, main);
                for (const auto& name : row)
                    if (const auto key = without_spaces(norm(name.get<std::string>())); length(key) >= 2) out.name(kind, key, place, 0);
                if (place < known)      // the words of well-known titles; a name of one word may itself be two words glued
                {
                    const auto all = words(norm(main));
                    for (const auto& word : all)
                        if (word.size() > 3 && is_ascii(word) && all_alpha(word)) words_[word] = std::max(words_[word], all.size() > 1 ? .8 : .5);
                }
                ++place;
            }
        }
        for (const auto& word : own)      // "begins", "shining", "stories"
        {
            if (word.size() < 4 || !is_ascii(word)) continue;
            const auto stem = word.substr(0, word.size() - 1);
            for (const auto& other : {word + "s", word + "ed", word + "ing", word + "er", word.back() == 'y' ? stem + "ies" : word + "es", word.back() == 'e' ? stem + "ing" : word + "ly"}) words_.emplace(other, .85);
        }
        for (const auto& [word, weight] : words_) out.put("INSERT INTO words VALUES(?1,?2)", word, weight);
        out.run("COMMIT; VACUUM;");
        return 0;
    }
    catch (const std::exception& error)
    {
        std::fprintf(stderr, "%s\n", error.what());
        return 1;
    }
}
