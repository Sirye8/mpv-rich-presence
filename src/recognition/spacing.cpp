// SPDX-License-Identifier: AGPL-3.0-or-later
#include "mpv_rich_presence/recognition/spacing.hpp"
#include "mpv_rich_presence/recognition/pattern.hpp"

#include <algorithm>
#include <array>
#include <cmath>
#include <optional>

namespace mpvrp::recognition
{
    namespace
    {
        template <size_t N> bool one_of(const std::array<std::string_view, N>& words, std::string_view word) { return std::find(words.begin(), words.end(), word) != words.end(); }

        bool small(std::string_view word)
        {
            constexpr std::array<std::string_view, 41> words{"a", "i", "no", "to", "wa", "ga", "ni", "wo", "o", "de", "na", "mo", "e", "of", "in", "on", "my", "is", "it", "we", "me", "be", "go",
                "up", "so", "an", "at", "by", "or", "us", "he", "vs", "ka", "ya", "yo", "ne", "la", "le", "el", "un", "x"};
            return one_of(words, word);
        }
        bool number_end(std::string_view word)
        {
            constexpr std::array<std::string_view, 6> words{"ii", "iii", "iv", "vi", "vii", "viii"};
            return one_of(words, word);
        }
        bool latin(const std::string& text) { return is_ascii(text) && all_alpha(text); }
    }

    bool spacing::known(const std::string& word) { return list.word(lower(word)) > 0; }
    bool spacing::is_word(const std::string& word) { return small(word) || list.word(word) > 0; }

    // The best way to cut one run of letters into words: long known words first, as few leftovers as possible.
    std::pair<double, std::vector<std::string>> spacing::pieces(const std::string& w)
    {
        struct step { double value; size_t from; };
        std::vector<std::optional<step>> best(w.size() + 1);
        best[0] = step{0, 0};
        for (size_t i = 1; i <= w.size(); ++i)
            for (size_t j = i > 16 ? i - 16 : 0; j < i; ++j)
            {
                if (!best[j]) continue;
                const auto x = w.substr(j, i - j);
                const auto k = static_cast<double>(x.size());
                double v = 0;
                if (i == w.size() && j && number_end(x)) v = 4;
                else if (small(x)) v = x.size() == 2 ? .6 : .1;
                else if (const auto weight = x.size() >= 2 ? list.word(x) : 0; weight > 0) v = std::pow(k, 1.6) * weight;
                else if (x.size() >= 3) v = -3 - .4 * k;
                else continue;
                v = best[j]->value + v - 1.2;
                if (!best[i] || v > best[i]->value) best[i] = step{v, j};
            }
        if (!best[w.size()]) return {0, {w}};
        std::vector<std::string> parts;
        for (auto at = w.size(); at; at = best[at]->from) parts.push_back(w.substr(best[at]->from, at - best[at]->from));
        std::reverse(parts.begin(), parts.end());
        return {best[w.size()]->value, parts};
    }

    // Only real words, and particles only between them: "kimetsu no yaiba", not "dora emon" or "ki mura".
    bool spacing::clean(std::vector<std::string> p)
    {
        std::vector<std::string> longer;
        for (const auto& x : p) if (x.size() >= 3) longer.push_back(x);
        if (!p.empty() && number_end(p.back())) p.pop_back();
        if (p.size() == 1 && p[0].size() >= 4 && list.word(p[0]) > 0) return true;
        if (p.size() < 2) return false;
        constexpr std::array<std::string_view, 8> never{"e", "o", "ne", "de", "la", "le", "el", "un"};
        constexpr std::array<std::string_view, 3> ends{"up", "go", "me"};
        constexpr std::array<std::string_view, 5> starts{"a", "my", "i", "no", "we"};
        if (std::any_of(p.begin(), p.end(), [&](const auto& x) { return one_of(never, x); })) return false;
        if (small(p.back()) && !one_of(ends, p.back())) return false;
        if (small(p[0]) && !one_of(starts, p[0])) return false;
        size_t letters = 0, longest = 0, three = 0;
        for (const auto& x : longer)
        {
            if (list.word(x) <= 0) return false;
            letters += x.size();
            longest = std::max(longest, x.size());
            three += x.size() == 3;
        }
        for (size_t i = 1; i < p.size(); ++i) if (small(p[i - 1]) && small(p[i]) && p[i - 1].size() + p[i].size() < 4) return false;
        return !longer.empty() && letters >= 5 && longest >= 4 && static_cast<double>(three) <= static_cast<double>(longer.size() * 2) / 3;
    }

    std::string spacing::part(const std::string& t)
    {
        if (t.size() < 7 || !is_ascii(t) || !all_alnum(t) || known(t)) return {};
        // A run of known words; "open" marks one that begins or ends beside unknown letters.
        std::vector<std::vector<std::string>> runs(1);
        std::vector<bool> open{false};
        for (const auto& found : RX(R"([a-z]+|\d+)").all(lower(t)))
        {
            const auto w = found[0];
            for (const auto& x : all_alpha(w) ? pieces(w).second : std::vector<std::string>{""})
            {
                if (is_word(x)) { runs.back().push_back(x); continue; }
                while (!runs.back().empty() && runs.back().back().size() <= 3) runs.back().pop_back();      // beside unknown letters a short word is a guess
                runs.emplace_back();
                open.push_back(true);
            }
        }
        std::string best;
        for (size_t i = 0; i < runs.size(); ++i)
        {
            auto r = runs[i];
            if (open[i]) while (!r.empty() && r[0].size() <= 3) r.erase(r.begin());
            while (!r.empty() && small(r[0])) r.erase(r.begin());
            while (!r.empty() && small(r.back())) r.pop_back();
            if (auto s = join(r); s.size() > best.size()) best = std::move(s);
        }
        return best.size() >= 6 ? best : "";
    }

    std::string spacing::regrouped(const std::string& t)
    {
        if (t.size() < 7 || !latin(t) || known(t)) return {};
        const auto p = pieces(lower(t)).second;
        std::vector<std::string> out;
        if (p[0] == "the" && p.size() <= 3 && !std::all_of(p.begin(), p.end(), [&](const auto& x) { return is_word(x); }))
            return "the " + join({p.begin() + 1, p.end()}, "");
        for (size_t i = 0; i < p.size(); ++i)
        {
            auto x = p[i];
            if (!is_word(x) && i + 1 < p.size() && p[i + 1].size() <= 4) x += p[++i];
            out.push_back(std::move(x));
        }
        size_t letters = 0;
        for (const auto& x : out) if (is_word(x)) letters += x.size();
        return out.size() >= 2 && out != p && letters >= 5 ? join(out) : "";
    }

    std::string spacing::mended(const std::string& t)
    {
        const auto w = words(t);
        if (w.size() < 3 || w.size() > 12) return {};
        std::vector<size_t> pairs;
        for (size_t i = 0; i + 1 < w.size(); ++i)
            if (all_alpha(w[i]) && all_alpha(w[i + 1]) && length(w[i] + w[i + 1]) >= 4 && !(known(w[i]) && known(w[i + 1]))) pairs.push_back(i);
        const auto together = [&](size_t i)
        {
            auto out = w;
            out[i] += out[i + 1];
            out.erase(out.begin() + static_cast<ptrdiff_t>(i) + 1);
            return join(out);
        };
        for (const auto i : pairs) if (known(w[i] + w[i + 1])) return together(i);
        for (const auto i : pairs) if (!is_word(lower(w[i])) && !is_word(lower(w[i + 1]))) return together(i);
        return {};
    }

    std::string spacing::spaced(const std::string& t)
    {
        const auto all = words(t);
        const bool alone = all.size() == 1;
        if (alone)
            if (const auto m = RX(R"((\d{1,3})([^\W\d]{5,}))").full(t))      // "12angrymen"
            {
                const auto x = spaced(m[2]);
                return m[1] + " " + (x.empty() ? m[2] : x);
            }
        std::vector<std::string> out;
        bool cut = false;
        for (auto w : all)
        {
            std::string number;
            if (const auto m = RX(R"((?<=[^\W\d]{5})\d{1,3}$)").search(w)) { number = m[0]; w = w.substr(0, m.start()); }      // "insideout2"
            if (w.size() >= 6 && latin(w) && !known(w))
            {
                const auto low = lower(w);
                const auto [value, p] = pieces(low);
                std::vector<std::string> rest;
                for (const auto& x : p) if (x.size() > 2 && list.word(x) <= 0 && !number_end(x)) rest.push_back(x);
                const bool one_unknown = alone && p.size() > 1 && rest.size() == 1 && rest[0].size() >= 4
                    && ((value > 0 && std::any_of(p.begin(), p.end(), [&](const auto& x) { return x.size() >= 4 && x != rest[0]; })) || p[0] == "the");
                if ((p.size() > 1 && clean(p)) || one_unknown)
                {
                    out.insert(out.end(), p.begin(), p.end());
                    if (!number.empty()) out.push_back(number);
                    cut = true;
                    continue;
                }
                if (alone && w.size() >= 8 && low.starts_with("the") && std::string_view("aeiour").find(low[3]) == std::string_view::npos)
                {
                    out.push_back("the");
                    out.push_back(low.substr(3));
                    if (!number.empty()) out.push_back(number);
                    cut = true;
                    continue;
                }
            }
            out.push_back(w + number);
        }
        return cut ? join(out) : "";
    }

    bool spacing::sure(const std::string& t)
    {
        std::vector<std::string> p;
        for (auto& x : words(t)) if (!all_digits(x)) p.push_back(std::move(x));
        return clean(std::move(p));
    }

    std::string spacing::joined(const std::string& t)
    {
        const auto count = words(t).size();
        const auto a = RX(R"([^\w])").replace(t, "");
        const auto size = length(a);
        return count >= 2 && count <= 4 && size >= 4 && size <= 26 ? a : "";
    }
}
