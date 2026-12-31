// SPDX-License-Identifier: AGPL-3.0-or-later
// The names that ship with the plugin: anime, films, shows and ordinary words, in one read-only SQLite file.
// Nothing is loaded into memory. A name with one or two wrong letters is found by its beginning or its end.
#pragma once

#include <string>
#include <utility>
#include <vector>

struct sqlite3;
struct sqlite3_stmt;

namespace mpvrp::recognition
{
    class title_list
    {
    public:
        explicit title_list(std::string path) : path(std::move(path)) {}
        ~title_list() { close(); }
        title_list(const title_list&) = delete;
        title_list& operator=(const title_list&) = delete;

        // AniList ids under this name.
        std::vector<int> anime(const std::string& title);
        // A known anime name with "OVA" or "3rdSeason" stuck to it, taken apart: "wolfsrainova" is "wolfsrain ova".
        std::string apart(const std::string& title);
        struct known { size_t letters_off; std::string name; };
        // Films or shows under this name, best known first.
        std::vector<known> western(const std::string& title, bool show);
        // How sure it is that these letters are a word. 0 when unknown.
        double word(const std::string& text);
        void close();           // frees everything; the next question opens the file again

    private:
        enum kind { anime_names, film_names, show_names };
        std::vector<std::pair<int, int>> exact(kind list, const std::string& key);       // place in the list, id
        std::vector<std::string> similar(kind list, const std::string& key, size_t most, size_t start, size_t end, size_t shortest);
        sqlite3_stmt* prepare(size_t slot, const char* sql);
        std::string path;
        sqlite3* database = nullptr;
        sqlite3_stmt* statements[5] = {};
        bool missing = false;
    };
}
