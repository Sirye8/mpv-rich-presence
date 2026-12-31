// SPDX-License-Identifier: AGPL-3.0-or-later
// Title comparison split into separate aspects, and the other evidence: length, year, signs.
#pragma once

#include <memory>
#include <optional>
#include <set>
#include <string>
#include <string_view>
#include <utility>
#include <vector>

namespace mpvrp::recognition
{
    struct relation { std::string type; int id = 0; std::string format; bool anime = true; };

    // One name an entry can be compared by.
    struct entry_title
    {
        std::string text;                       // in the form norm() gives
        double weight = 1;
        std::optional<int> season, part;
        bool final = false;
        size_t source = 0;                      // 0 romaji, 1 english, 2 native, then synonyms
    };

    struct anime
    {
        int id = 0;
        std::string format, status, romaji, english, native;
        std::optional<int> episodes, duration, year, season_year;
        int popularity = 0, mal = 0, rating = 0;        // MyAnimeList id and average score out of 100, 0 when unknown
        std::string cover;
        std::vector<std::string> synonyms;
        std::vector<relation> relations;

        const std::vector<entry_title>& titles() const;
        const std::vector<std::string>& all_words() const;
        const std::set<double>& numbered() const;       // numbers an extra is known by: "Episode 5.5", "#0"
        struct mark { std::optional<int> season, part; bool final = false; };
        const mark& marks() const;                      // season, part and "final" as its own names state them
    private:
        mutable std::optional<std::vector<entry_title>> titles_;
        mutable std::optional<std::vector<std::string>> words_;
        mutable std::optional<std::set<double>> numbered_;
        mutable std::optional<mark> marks_;
    };
    using anime_ref = std::shared_ptr<const anime>;

    struct aspects { double score = 0, letters = 0, mine = 0, theirs = 0; };

    // What speaks for or against a candidate, in points and in the order it was added.
    class evidence
    {
    public:
        double get(std::string_view name, double otherwise = 0) const;
        bool has(std::string_view name) const;
        void set(std::string_view name, double points);
        void add(std::string_view name, double points) { set(name, get(name) + points); }
        double sum() const;
        std::vector<std::pair<std::string, double>> parts;
    };

    size_t distance(std::string_view a, std::string_view b);        // letters wrong, two swapped ones count once
    double alikeness(std::string_view a, std::string_view b);
    std::string sound(std::string word);
    double covered(const std::vector<std::string>& words, const std::vector<std::string>& other);
    aspects compare(const std::string& query, const std::string& title);
    std::set<std::string> numbers(const std::vector<std::string>& words);

    struct title_match { double score = 0; aspects parts; std::string text; };
    using queries = std::vector<std::pair<std::string, double>>;
    title_match title_score(const queries& wanted, const anime& entry);
    double found(const std::string& query, const anime& entry);
    double length_fit(double file, std::optional<double> entry, bool several = false);
    double year_fit(int gap);
    int sign_match(const std::string& raw, const anime& entry, const std::string& title);
}
