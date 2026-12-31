// SPDX-License-Identifier: AGPL-3.0-or-later
#include "mpv_rich_presence/recognition/score.hpp"
#include "mpv_rich_presence/recognition/name.hpp"
#include "mpv_rich_presence/recognition/pattern.hpp"

#include <algorithm>
#include <array>
#include <cmath>
#include <unordered_set>

namespace mpvrp::recognition
{
    namespace
    {
        bool small_word(std::string_view word)
        {
            constexpr std::array words{"the", "a", "an", "of", "no", "to", "ni", "wa", "wo", "o", "ga", "de", "and", "in", "e", "mo", "na", "or"};
            return std::find(words.begin(), words.end(), word) != words.end();
        }

        size_t edits(std::u32string_view a, std::u32string_view b)
        {
            if (a == b) return 0;
            if (a.empty() || b.empty()) return a.size() + b.size();
            thread_local std::vector<size_t> rows;
            const auto width = b.size() + 1;
            rows.assign(width * 3, 0);
            auto* older = rows.data();
            auto* previous = older + width;
            auto* current = previous + width;
            for (size_t j = 0; j < width; ++j) previous[j] = j;
            for (size_t i = 1; i <= a.size(); ++i)
            {
                current[0] = i;
                for (size_t j = 1; j < width; ++j)
                {
                    current[j] = std::min({previous[j] + 1, current[j - 1] + 1, previous[j - 1] + (a[i - 1] != b[j - 1])});
                    if (i > 1 && j > 1 && a[i - 1] == b[j - 2] && a[i - 2] == b[j - 1]) current[j] = std::min(current[j], older[j - 2] + 1);
                }
                std::swap(older, previous);
                std::swap(previous, current);
            }
            return previous[width - 1];
        }

        double alikeness(std::u32string_view a, std::u32string_view b)
        {
            return 1 - static_cast<double>(edits(a, b)) / static_cast<double>(std::max({a.size(), b.size(), size_t{1}}));
        }

        // The same, but only worth working out when it can beat what is known already.
        double nearer(std::u32string_view a, std::u32string_view b, double best)
        {
            const auto longest = std::max({a.size(), b.size(), size_t{1}});
            size_t missing = 0;      // letters of one that the other cannot have
            std::array<uint64_t, 2> in{};
            const auto bit = [](char32_t c) { return uint64_t{1} << (c & 63); };
            for (const auto c : a) in[0] |= bit(c);
            for (const auto c : b) { in[1] |= bit(c); missing += !(in[0] & bit(c)); }
            size_t other = 0;
            for (const auto c : a) other += !(in[1] & bit(c));
            const auto least = std::max({missing, other, longest - std::min(a.size(), b.size())});
            if (1 - static_cast<double>(least) / static_cast<double>(longest) <= best) return best;
            return std::max(best, alikeness(a, b));
        }

        // How much of these words, by letters, can be found in the other title, whatever its spacing.
        double covered(const std::vector<std::u32string>& words, const std::vector<std::u32string>& other)
        {
            std::u32string joined;
            for (const auto& word : other) joined += word;
            double total = 0, got = 0;
            for (const auto& w : words)
            {
                const auto size = w.size();
                const double weight = static_cast<double>(size) * (small_word(narrow(w)) ? .45 : 1);
                double best = 0;
                for (const auto& o : other)
                    if (std::max(size, o.size()) - std::min(size, o.size()) <= std::max<size_t>(1, size / 3)) best = nearer(w, o, best);
                if (size >= 4 && joined.find(w) != std::u32string::npos) best = 1;
                else if (size >= 5 && best < .75)       // a word glued to its neighbours and misspelled
                {
                    double glued = 0;
                    const auto places = joined.size() >= size ? joined.size() - size + 1 : 1;
                    for (size_t i = 0; i < places; ++i) glued = nearer(w, std::u32string_view(joined).substr(i, size), glued);
                    best = std::max(best, glued * .95);
                }
                total += weight;
                got += weight * (best >= .6 ? best : 0);
            }
            return total ? got / total : 0;
        }

        double order(const std::vector<std::u32string>& a, const std::vector<std::u32string>& b)
        {
            std::vector<size_t> places;
            for (const auto& w : a)
            {
                if (w.size() <= 2) continue;
                size_t at = 0;
                double best = -1;
                for (size_t j = 0; j < b.size(); ++j) if (const auto n = alikeness(w, b[j]); n > best) { best = n; at = j; }
                if (best >= .7) places.push_back(at);
            }
            if (places.size() < 2) return 1;
            double right = 0;
            for (size_t i = 1; i < places.size(); ++i) right += places[i - 1] <= places[i];
            return right / static_cast<double>(places.size() - 1);
        }

        std::vector<std::u32string> sounds(const std::vector<std::string>& words)
        {
            std::vector<std::u32string> out;
            for (const auto& word : words) out.push_back(wide(sound(word)));
            return out;
        }

        double hundredths(double value) { return std::round(value * 100) / 100; }

        std::string only_signs(std::string_view text)
        {
            std::string out;
            for (const auto& m : RX(R"([!?'°☆★♥♡~;:.*#+%♪†])").all(text)) out += m[0];
            return out;
        }

        // The signs written inside and right after a name, in order. Nothing when the name is not in the text letter for letter.
        std::optional<std::string> signs(const std::string& text, const std::string& name)
        {
            const auto fold = [](const std::string& x)
            {
                auto out = RX("〜").replace(nfkc(x), "~");
                out = RX("꞉").replace(out, ":");
                return casefold(RX("[’‘`´]").replace(out, "'"));
            };
            std::string pattern;
            size_t count = 0;
            for (const auto& letter : RX(R"(\w)").all(fold(name))) pattern += (count++ ? R"([\W_]*)" : "") + letter[0];
            if (count < 2) return {};
            const regex rx(R"((?<!\w))" + pattern + R"((?!\w)((?:[!?'°☆★♥♡~;:.*#+%♪†]| (?=[☆★♥♡♪†]))*))");
            const auto m = rx.search(fold(text));
            return m ? std::optional(only_signs(m[0])) : std::nullopt;
        }
    }

    double evidence::get(std::string_view name, double otherwise) const
    {
        for (const auto& [key, points] : parts) if (key == name) return points;
        return otherwise;
    }

    bool evidence::has(std::string_view name) const
    {
        return std::any_of(parts.begin(), parts.end(), [&](const auto& part) { return part.first == name; });
    }

    void evidence::set(std::string_view name, double points)
    {
        for (auto& [key, value] : parts) if (key == name) { value = points; return; }
        parts.emplace_back(name, points);
    }

    double evidence::sum() const
    {
        double total = 0, lost = 0;      // keeps what rounding drops, so equal evidence gives equal totals
        for (const auto& [key, x] : parts)
        {
            const double t = total + x;
            lost += std::abs(total) >= std::abs(x) ? (total - t) + x : (x - t) + total;
            total = t;
        }
        return total + lost;
    }

    size_t distance(std::string_view a, std::string_view b) { return edits(std::u32string_view(wide(a)), std::u32string_view(wide(b))); }
    double alikeness(std::string_view a, std::string_view b) { return alikeness(std::u32string_view(wide(a)), std::u32string_view(wide(b))); }

    // Different ways to write the same Japanese sounds become one.
    std::string sound(std::string w)
    {
        constexpr std::array<std::pair<std::string_view, std::string_view>, 13> same{{{"ou", "o"}, {"oo", "o"}, {"uu", "u"}, {"aa", "a"}, {"ii", "i"}, {"ee", "e"},
            {"wo", "o"}, {"dzu", "zu"}, {"du", "zu"}, {"tch", "cch"}, {"mb", "nb"}, {"mp", "np"}, {"l", "r"}}};
        for (const auto& [from, to] : same)
            for (size_t at = w.find(from); at != std::string::npos; at = w.find(from, at + to.size())) w.replace(at, from.size(), to);
        return w;
    }

    double covered(const std::vector<std::string>& words, const std::vector<std::string>& other)
    {
        std::vector<std::u32string> a, b;
        for (const auto& word : words) a.push_back(wide(word));
        for (const auto& word : other) b.push_back(wide(word));
        return covered(a, b);
    }

    std::set<std::string> numbers(const std::vector<std::string>& words)
    {
        std::set<std::string> out;
        for (const auto& word : words)
        {
            if (all_digits(word)) out.insert(word);
            else if (const auto value = roman(word); value && word != "v") out.insert(std::to_string(value));
        }
        return out;
    }

    aspects compare(const std::string& q, const std::string& t)
    {
        const auto qw = words(q), tw = words(t);
        const auto a8 = join(qw, ""), b8 = join(tw, "");
        if (a8.empty() || b8.empty()) return {};
        if (a8 == b8) return {1, 1, 0, 0};
        const auto a = wide(a8), b = wide(b8), sa = wide(sound(a8)), sb = wide(sound(b8));
        const double letters = std::max(alikeness(a, b), sa.size() > 4 ? alikeness(sa, sb) * .995 : 0);
        const auto qs = sounds(qw), ts = sounds(tw);
        const double mine = covered(qs, ts), theirs = covered(ts, qs), o = order(qs, ts);
        double s = .5 * letters + .25 * mine + .25 * theirs;
        if (letters >= .88) s = std::max(s, letters);
        s *= .85 + .15 * o;
        const auto shorter = std::min(a.size(), b.size());
        if (std::min(mine, theirs) >= .97 && std::min(qw.size(), tw.size()) >= 3 && shorter >= 10) s = std::max(s, .91);      // the same words in another order
        else if (theirs >= .97 && o == 1 && tw.size() >= 3 && b.size() >= 10 && qw.size() == tw.size() + 1 && mine >= .55) s = std::max(s, .8);      // one word too many in the middle
        const auto dq = numbers(qw), dt = numbers(tw);
        if (dq != dt && letters < .999) s -= !dq.empty() && !dt.empty() ? .12 : .07;
        if (shorter <= 4) s -= .25;
        else if (shorter <= 6) s -= .08;
        if (a.size() == b.size() && b.size() >= 5 && a[0] == b[0] && std::is_permutation(a.begin(), a.end(), b.begin()) && edits(a, b) == 1) s = std::max(s, .88);      // two letters swapped: "gvien"
        return {std::max(0., s), hundredths(letters), hundredths(mine), hundredths(theirs)};
    }

    const std::vector<entry_title>& anime::titles() const
    {
        if (titles_) return *titles_;
        std::vector<entry_title> out;
        std::unordered_set<std::string> seen;
        std::vector<std::string> names{romaji, english, native};
        names.insert(names.end(), synonyms.begin(), synonyms.end());
        for (size_t n = 0; n < names.size(); ++n)
        {
            const auto& t = names[n];
            if (t.empty()) continue;
            size_t letters = 0, plain = 0;
            for (const auto c : wide(t)) if (is_alpha(c)) { ++letters; plain += c < 0x80; }
            const bool latin = static_cast<double>(plain) >= .6 * static_cast<double>(std::max<size_t>(1, letters));
            season_words parts;
            if (latin) parts = take_season(t);
            else parts.title = t;
            auto base = norm(parts.title);
            const auto full = norm(t);
            if (latin && !parts.season)
                if (const auto m = RX(R"( (ii|iii|iv|vi|[2-9])$)").search(base); m && !RX(R"(\bpart$)").test(base.substr(0, m.start())))
                {
                    parts.season = roman(m[1]) ? roman(m[1]) : number(m[1]);
                    base = base.substr(0, m.start());
                }
            const auto put = [&](const std::string& text, double weight)
            {
                seen.insert(text);
                out.push_back({text, weight, parts.season, parts.part, parts.final, n});
            };
            if (!full.empty()) put(full, 1);
            if (!base.empty()) put(base, base == full ? 1 : .985);
            // "Hunter x Hunter (2011)", "Nekomonogatari (Kuro)"
            for (const auto& [cut, weight] : {std::pair{RX(R"(\s*\((?:19|20)\d\d\)\s*$)").replace(t, ""), 1.}, std::pair{RX(R"(\s*\([^)]*\)\s*$)").replace(t, ""), .95}})
                if (latin && cut != t)
                    if (const auto c = norm(cut); !c.empty() && !seen.contains(c)) put(c, weight);
            const auto head = RX(R"(\s*[:：]\s+|\s+[-–—~]\s+)").split(t)[0];      // the main name in front of a subtitle
            if (const auto h = norm(take_season(head).title); !h.empty() && !seen.contains(h) && length(h) > 3 && n < 2) put(h, .93);
        }
        // the same words can be a full title in one language and a short form in another
        titles_.emplace();
        for (auto& title : out)
        {
            const auto same = std::find_if(titles_->begin(), titles_->end(), [&](const auto& x) { return x.text == title.text; });
            if (same == titles_->end()) titles_->push_back(std::move(title));
            else if (title.weight > same->weight) *same = std::move(title);
        }
        return *titles_;
    }

    const anime::mark& anime::marks() const
    {
        if (marks_) return *marks_;
        mark out;
        const auto named = RX(R"(\b(?:no|n)\W*(\d+|[ivx]+)$)").search(trim(lower(english)));      // "Kaiju No. 8" is a name, not season 8
        for (const auto& title : titles())
        {
            if (title.source > 2 && out.season) break;
            auto season = title.season;
            if (season.value_or(0) && named && (!all_digits(named[1]) || number(named[1]) == *season)) season.reset();
            if (!out.season) out.season = season;
            if (!out.part) out.part = title.part;
            out.final |= title.final;
        }
        marks_ = out;
        return *marks_;
    }

    const std::vector<std::string>& anime::all_words() const
    {
        if (words_) return *words_;
        words_.emplace();
        for (const auto& title : titles())
            for (const auto& word : words(title.text))
                if (auto w = sound(word); std::find(words_->begin(), words_->end(), w) == words_->end()) words_->push_back(std::move(w));
        return *words_;
    }

    const std::set<double>& anime::numbered() const
    {
        if (numbered_) return *numbered_;
        numbered_.emplace();
        std::vector<std::string> names{romaji, english, native};
        names.insert(names.end(), synonyms.begin(), synonyms.end());
        const auto value = [](const std::string& text)
        {
            const auto dot = text.find('.');
            return number(text.substr(0, dot)) + (dot == std::string::npos ? 0 : .5);
        };
        for (const auto& name : names)
        {
            for (const auto* rx : {&RX(R"((?i)\b(?:episodes?|ep\.?|ova|special)\s*#?(\d+\.5|0)\b(?!\.))"), &RX(R"(#(\d+\.5|0)(?![\d.]))"), &RX(R"((?i)\bepisode\s*(\d+)\b(?!\.\d))"), &RX(R"(第(\d+\.5|0)話)")})
                for (const auto& m : rx->all(name)) numbered_->insert(value(m[1]));
            if (RX(R"((?i)\bprologue\b|\b0-wa\b)").test(name)) numbered_->insert(0);
        }
        return *numbered_;
    }

    title_match title_score(const queries& wanted, const anime& entry)
    {
        title_match best;
        for (const auto& [query, query_weight] : wanted)
            for (const auto& title : entry.titles())
            {
                const auto parts = compare(query, title.text);
                if (const auto score = parts.score * title.weight * query_weight; score > best.score) best = {score, parts, title.text};
            }
        return best;
    }

    double found(const std::string& query, const anime& entry)
    {
        auto q = words(query);
        for (auto& word : q) word = sound(word);
        return covered(q, entry.all_words());
    }

    // A slope: 1 within the margin, down to 0, then below 0 to -3 for lengths that cannot be the same thing. 0 when unknown.
    // Both margins grow with the runtime. 24 min: 1.9 and 4.3 minutes off, 120 min: 3.3 and 15.3.
    double length_fit(double file, std::optional<double> wanted, bool several)
    {
        const double entry = wanted.value_or(0);
        if (!file || !entry) return 0;
        const double full = std::min(1.6 + .014 * entry, .15 * entry), zero = full + .1 * entry;
        const auto one = [&](double minutes)
        {
            const double off = std::abs(minutes - entry);
            if (off <= full) return 1.;
            if (off <= zero) return (zero - off) / (zero - full);
            const double start = std::abs(std::log(1 + (minutes > entry ? zero : -zero) / entry));
            return std::max(-3., -3 * (std::abs(std::log(minutes / entry)) - start) / (.75 - start));
        };
        double x = one(file);
        if (x < 0 && several)      // two or three episodes in one file
            for (const auto& [parts, weight] : {std::pair{2, .3}, std::pair{3, .1}})
                if (const auto part = one(file / parts); part > 0) x = std::max(x, weight * part);
        return x;
    }

    // 1 for the same year, still some for the next one (release dates differ by country), then steadily down to -1 from six years on.
    double year_fit(int gap)
    {
        constexpr std::array steps{1., .5, -.15, -.4, -.65, -.85};
        return gap < 6 ? steps[static_cast<size_t>(gap)] : -1;
    }

    // 2: the file carries the entry's own signs. 1: neither has any. 0: they differ, are missing or were replaced, which says nothing.
    int sign_match(const std::string& raw, const anime& entry, const std::string& title)
    {
        int best = 0;
        const auto mine = title.empty() ? std::nullopt : signs(raw, title);
        std::vector<std::string> names{entry.romaji, entry.english};
        names.insert(names.end(), entry.synonyms.begin(), entry.synonyms.begin() + static_cast<ptrdiff_t>(std::min<size_t>(12, entry.synonyms.size())));
        for (const auto& t : names)
        {
            if (t.empty()) continue;
            const auto main = RX(R"([:：]\s+)").split(t)[0];
            for (size_t i = 0; i < (main == t ? 1u : 2u); ++i)      // "Kaguya-sama wa Kokurasetai?: ..." also by its main name
            {
                const auto& name = i ? main : t;
                const auto own = only_signs(RX("’").replace(nfkc(name), "'"));
                auto got = signs(raw, name);
                if (!got && mine && !own.empty() && *mine == own && compare(norm(title), norm(name)).score >= .85) got = mine;      // misspelled name, right signs
                if (got && *got == own) best = std::max(best, own.empty() ? 1 : 2);
            }
        }
        return best;
    }
}
