// SPDX-License-Identifier: AGPL-3.0-or-later
#include "mpv_rich_presence/recognition/film_match.hpp"
#include "mpv_rich_presence/recognition/pattern.hpp"

#include <algorithm>
#include <cmath>

namespace mpvrp::recognition
{
    namespace
    {
        using texts = std::vector<std::string>;

        void add(texts& list, const std::string& text) { if (std::find(list.begin(), list.end(), text) == list.end()) list.push_back(text); }
        bool has(const texts& list, const std::string& text) { return std::find(list.begin(), list.end(), text) != list.end(); }

        std::string field(const nlohmann::json& object, const char* name)
        {
            const auto at = object.is_object() ? object.find(name) : object.end();
            return at != object.end() && at->is_string() ? at->get<std::string>() : std::string{};
        }
        double amount(const nlohmann::json& object, const char* name)
        {
            const auto at = object.is_object() ? object.find(name) : object.end();
            return at != object.end() && at->is_number() ? at->get<double>() : 0;
        }

        // As in Python's urllib.parse.quote, so saved answers keep their address.
        std::string quoted(const std::string& text)
        {
            constexpr char hex[] = "0123456789ABCDEF";
            std::string out;
            for (const char c : text)
            {
                const auto byte = static_cast<unsigned char>(c);
                if (byte < 0x80 && (std::isalnum(byte) || std::string_view("_.-~/").find(c) != std::string_view::npos)) out += c;
                else { out += '%'; out += hex[byte >> 4]; out += hex[byte & 15]; }
            }
            return out;
        }

        // The whole name, then its parts.
        texts forms(const std::string& q)
        {
            texts out{q};
            const auto w = words(q);
            if (w.size() == 1 && RX(R"([a-z][A-Z])").test(q)) out.push_back(split_capitals(q));
            const auto half = static_cast<ptrdiff_t>(w.size() / 2);
            if (w.size() >= 4) { out.push_back(join({w.begin(), w.begin() + half + 1})); out.push_back(join({w.begin() + half, w.end()})); }
            else if (w.size() > 1) out.push_back(*std::max_element(w.begin(), w.end(), [](const auto& a, const auto& b) { return length(a) < length(b); }));
            return out;
        }

        // The database forgives no typo, but it finds words by their beginning: "Step Brotters" as "Step Brot".
        // One word at a time is shortened, the longest first.
        texts beginnings(const std::string& q)
        {
            texts w, out;
            for (auto& x : words(q.find(' ') == std::string::npos ? split_capitals(q) : q)) if (RX(R"(\w)").test(x)) w.push_back(std::move(x));
            std::vector<size_t> order(w.size());
            for (size_t i = 0; i < order.size(); ++i) order[i] = i;
            std::stable_sort(order.begin(), order.end(), [&](auto a, auto b) { return length(w[a]) > length(w[b]); });
            for (const auto i : order)
            {
                const auto size = length(w[i]);
                if (size < 4) continue;
                auto rest = w;
                rest.erase(rest.begin() + static_cast<ptrdiff_t>(i));
                auto shorter = rest;
                shorter.push_back(first(w[i], std::max<size_t>(3, (size * 11 + 19) / 20)));
                add(out, join(shorter));
                if (rest.size() > 1 || (rest.size() == 1 && length(rest[0]) > 2)) add(out, join(rest));
                else if (rest.empty() && size < 8) add(out, first(w[i], 3));
            }
            if (out.size() > 4) out.resize(4);
            return out;
        }

        // One word with two letters swapped or one doubled near its start, where the shortened search cannot help: "Pormetheus", "Alladdin".
        std::pair<texts, texts> repaired(const std::string& text)
        {
            const auto q = wide(text);
            if (!all_alpha(text) || q.size() < 5) return {};
            const auto fold = [](char32_t c) { return lower(narrow(std::u32string(1, c))); };
            texts one, two;
            for (size_t i = 1; i < q.size() && one.size() < 2; ++i) if (fold(q[i]) == fold(q[i - 1])) one.push_back(narrow(q.substr(0, i) + q.substr(i + 1)));
            for (size_t i = 1; i < std::min<size_t>(q.size() - 1, 6); ++i)
                if (q[i] != q[i + 1])
                {
                    auto swapped = q;
                    std::swap(swapped[i], swapped[i + 1]);
                    two.push_back(narrow(swapped));
                }
            const auto clumsy = [](const std::string& word)      // two vowels or two consonants side by side
            {
                const auto w = wide(word);
                int count = 0;
                const auto vowel = [](char32_t c) { const auto n = norm(narrow(std::u32string(1, c))); return n.size() == 1 && std::string_view("aeiouy").find(n) != std::string_view::npos; };
                for (size_t i = 0; i < 6 && i + 1 < w.size(); ++i) count += vowel(w[i]) == vowel(w[i + 1]);
                return count;
            };
            std::stable_sort(two.begin(), two.end(), [&](const auto& a, const auto& b) { return clumsy(a) < clumsy(b); });      // the easiest to pronounce first
            if (two.size() > 4) two.resize(4);
            return {one, two};
        }

        int year_in(const nlohmann::json& hit)
        {
            auto date = field(hit, "release_date");
            if (date.empty()) date = field(hit, "first_air_date");
            return number(date.substr(0, 4));
        }

        void sort(std::vector<film_candidate>& rows) { std::stable_sort(rows.begin(), rows.end(), [](const auto& a, const auto& b) { return a.score > b.score; }); }
    }

    std::string split_capitals(const std::string& text) { return RX(R"((?<=[a-z])(?=[A-Z])|(?<=[A-Z])(?=[A-Z][a-z]))").replace(text, " "); }

    std::optional<double> film_length(const nlohmann::json& details)
    {
        const auto value = amount(details, "runtime");
        return value ? std::optional(value) : std::nullopt;
    }

    film_result match_film(const std::string& file, double minutes, web& net, title_list& list, film_kind chosen)
    {
        film_result r;
        auto& n = r.name;
        n = read_names(file, {}, minutes).first;
        auto stem = without_extension(file);
        std::replace(stem.begin(), stem.end(), '_', ' ');
        r.show = chosen == film_kind::by_name ? n.season && n.episode : chosen == film_kind::show;
        const auto refuse = [&](const char* why) { r.why = why; return r; };
        const auto& junk = RX(R"(^(?:img|vid|dsc|dji|pxl|mov|mvi|gopr?|g[hxp]\d{2})[ _.-]*\d|screen (?:recording|capture)|^(?:new project|output|untitled|test|sample|trailer|meeting|lecture|clip)\b|^\d{4}-\d\d-\d\d)", true);
        if (n.extra || junk.test(stem) || private_name(file, n) || n.title.empty() || (generic_name(n.title) && !(all_digits(n.title) && (minutes > 60 || (r.show && length(n.title) > 1))))) return refuse("not a title");
        if (!r.show && !n.year.value_or(0) && !n.scene && minutes && minutes < 40) return refuse("too short for a film");
        if (chosen == film_kind::by_name && !r.show && n.episode) return refuse("numbered, but no season");
        auto name = !r.show && (n.part.value_or(0) || n.season.value_or(0)) && !n.whole.empty() ? n.whole : n.title;      // "Part II" belongs to a film's name
        if (n.episode && n.last.value_or(0) > *n.episode) minutes /= *n.last - *n.episode + 1;      // two episodes in one file
        auto q0 = norm(name);
        name = tidy(RX(R"([^\w\s:'&!.-])").replace(name, " "));
        const auto name_norm = norm(name);

        // What to search for, in order. A year of 0 means: without the year, and compared by the searched name itself.
        struct search { std::string text; int year; };
        const auto year = n.year.value_or(0);
        spacing cut(list);
        const auto [one, two] = repaired(name);
        texts same, meant, pieces, one_word;
        for (const auto& known : list.western(name, r.show))
        {
            if (!known.letters_off) add(same, known.name);
            if (norm(known.name) != name_norm) meant.push_back(known.name);
        }
        const auto open = split_capitals(name);
        for (const auto& x : {cut.spaced(open), cut.part(open), cut.regrouped(open), cut.mended(name)}) if (!x.empty()) add(pieces, x);
        if (const auto x = cut.joined(name); !x.empty()) one_word.push_back(x);
        const auto name_words = words(name);
        if (name_words.size() < 4 && std::any_of(name_words.begin(), name_words.end(), [&](const auto& w) { return length(w) < 9 && all_alpha(w) && !cut.known(w); }))
        {
            pieces.insert(pieces.end(), one_word.begin(), one_word.end());
            one_word.clear();
        }
        const auto stems = beginnings(name);
        const bool with_year = r.show && year && file.find('(') == std::string::npos;      // "Reply 1988"
        texts late;
        for (const texts* part : std::initializer_list<const texts*>{&stems, &one, &two, &meant, &pieces, &one_word}) late.insert(late.end(), part->begin(), part->end());
        std::vector<search> plan;
        const auto put = [&](const texts& queries) { for (const auto& q : queries) plan.push_back({q, year}); };
        const auto parts = forms(name);
        put({parts[0]});
        put(meant);
        put(pieces);
        put({parts.begin() + 1, parts.end()});
        if (with_year) plan.push_back({name + " " + std::to_string(year), 0});
        for (const texts* part : std::initializer_list<const texts*>{&one, &stems, &one_word, &two}) put(*part);

        const std::string kind = r.show ? "tv" : "movie";
        const auto find = [&](const std::string& q, int in_year)
        {
            ++r.requests;
            const auto answer = net.film("/search/" + kind + "?query=" + quoted(q) + (in_year ? std::string(r.show ? "&first_air_date_year=" : "&year=") + std::to_string(in_year) : ""));
            const auto at = answer.is_object() ? answer.find("results") : answer.end();
            std::vector<nlohmann::json> out;
            if (at != answer.end() && at->is_array()) for (const auto& hit : *at) if (hit.is_object() && amount(hit, "id")) out.push_back(hit);
            return out;
        };
        const auto title_of = [](const nlohmann::json& hit) { const auto title = field(hit, "title"); return title.empty() ? field(hit, "name") : title; };
        const auto details = [&](int id) { ++r.requests; return net.film("/" + kind + "/" + std::to_string(id)); };
        const auto& subtitle = RX(R"(\s*[:：]\s+|\s+[-–—]\s+)");

        std::vector<film_candidate> rows, top;
        texts asked;
        for (const auto& [q, in_year] : plan)
        {
            asked.push_back(q);
            if (with_year) q0 = in_year ? name_norm : norm(q);
            const auto q_norm = norm(q);
            auto got = find(q, in_year && (rows.empty() || has(late, q)) ? in_year : 0);
            if (in_year && rows.empty() && std::none_of(got.begin(), got.end(), [&](const auto& hit) { return compare(q0, norm(title_of(hit))).score >= .9; }))      // the year can be off, and the search hides other spellings behind it
            {
                const auto before = got;
                for (auto& hit : find(q, 0)) if (std::none_of(before.begin(), before.end(), [&](const auto& g) { return amount(g, "id") == amount(hit, "id"); })) got.push_back(std::move(hit));
            }
            for (size_t i = 0; i < got.size(); ++i)
            {
                auto& hit = got[i];
                film_candidate z;
                z.id = static_cast<int>(amount(hit, "id"));
                z.title = title_of(hit);
                if (const auto y = year_in(hit)) z.year = y;
                texts names{norm(z.title)};
                if (const auto original = field(hit, "original_title"); !original.empty()) names.push_back(norm(original));
                double s = 0;
                for (const auto& x : names) s = std::max(s, compare(q0, x).score);
                if (const auto head = subtitle.split(z.title)[0]; head != z.title) s = std::max(s, .93 * compare(q0, norm(head)).score);
                if (has(names, q_norm))
                {
                    if (has(same, q)) s = std::max(s, .97);      // the list has exactly this name for it, spaces aside
                    if (has(meant, q))      // the well-known title this name is a letter away from
                    {
                        bool fits = r.show || (year && z.year && std::abs(year - *z.year) <= 1);
                        if (!fits && !year && minutes && i < 4) fits = length_fit(minutes, film_length(details(z.id))) > .3;
                        if (fits) s = std::max(s, .9);
                    }
                }
                z.title_score = s;
                z.points.set("title", 78 * s);
                z.points.set("rank", std::max(0., 3 - .6 * static_cast<double>(i)));
                z.points.set("known", std::min(8., 1.8 * std::log10(1 + amount(hit, "vote_count"))));
                if (year && in_year)
                {
                    const double g = z.year ? year_fit(std::abs(year - *z.year)) : 0;
                    z.points.set("year", (g > 0 ? 9 : 32) * g);
                }
                if (const auto runtime = film_length(hit)) { const auto fit = length_fit(minutes, runtime); z.points.set("length", (fit > 0 ? 9 : 13) * fit); }
                z.score = z.points.sum();
                z.details = std::move(hit);
                const auto old = std::find_if(rows.begin(), rows.end(), [&](const auto& x) { return x.id == z.id; });
                if (old == rows.end()) rows.push_back(std::move(z));
                else if (old->score < z.score) *old = std::move(z);
            }
            top = rows;
            sort(top);
            if (top.empty()) continue;
            const auto& first = top[0];
            const auto known = first.points.get("known");
            if (first.title_score >= .9 && (!year || !in_year || first.points.get("year") >= 0)
                && !(!r.show && known < 1.8 && std::any_of(pieces.begin(), pieces.end(), [&](const auto& c) { return !has(asked, c); }))) break;      // "insideout" is also a film hardly anyone knows
            if (first.title_score >= .85 && r.requests >= 4 && known >= 3.6) break;
        }
        if (top.empty()) return refuse("nothing found");
        // The search also knows names it does not show ("Gisaengchung" finds Parasite). Ask the first answers for their other names.
        if (top[0].title_score < .9 || (top[0].title_score < .97 && !year && top.size() > 1 && top[0].score - top[1].score < 6))      // weak, or a series of films with the same first words
        {
            auto best_known = top;
            std::stable_sort(best_known.begin(), best_known.end(), [](const auto& a, const auto& b) { return amount(a.details, "vote_count") > amount(b.details, "vote_count"); });
            for (size_t i = 0; i < std::min<size_t>(3, best_known.size()); ++i)
            {
                const auto id = best_known[i].id;
                const auto more = details(id);
                double other = 0;
                if (more.is_object() && more.contains("alternative_titles") && more["alternative_titles"].is_array())
                    for (const auto& x : more["alternative_titles"])
                        if (x.is_string())
                        {
                            const auto text = x.get<std::string>();
                            other = std::max({other, compare(q0, norm(text)).score, .93 * compare(q0, norm(RX(R"(\s*[:：]\s+|\s+[-–—]\s+)").split(text)[0])).score});
                        }
                auto& z = *std::find_if(rows.begin(), rows.end(), [&](const auto& x) { return x.id == id; });
                if (other > z.title_score)
                {
                    z.points.set("title", 78 * other);
                    z.title_score = other;
                    z.score = z.points.sum();
                }
                if (other >= .97) break;
            }
            top = rows;
            sort(top);
        }
        size_t near = 0;
        std::vector<size_t> close;
        for (size_t i = 0; i < std::min<size_t>(3, top.size()); ++i) if (top[i].score > top[0].score - 9 && top[i].title_score >= .8) { close.push_back(i); ++near; }
        // two close films: their running times decide, one small request each
        if (!r.show && minutes && near > 1 && !year)
        {
            for (const auto i : close)
            {
                const auto fit = length_fit(minutes, film_length(details(top[i].id)));
                top[i].points.set("length", (fit > 0 ? 9 : 13) * fit);
                top[i].score = top[i].points.sum();
            }
            sort(top);
        }
        // two close shows: ask each for this very episode. Its title and length are in the file too.
        if (r.show && near > 1 && n.season && n.episode)
        {
            const auto said = words(norm(stem));
            const auto all = " " + join(said) + " ";
            for (const auto i : close)
            {
                ++r.requests;
                const auto episode = net.film("/tv/" + std::to_string(top[i].id) + "/season/" + std::to_string(*n.season) + "/episode/" + std::to_string(*n.episode));
                auto& e = top[i].points;
                if (!episode.is_object() || episode.empty()) e.set("episode", -20);      // this show has no such episode
                else
                {
                    const auto t = norm(field(episode, "name"));
                    if (!t.empty() && !RX(R"((?:episode|chapter|folge) ?\d+)").full(t))
                    {
                        double like = all.find(" " + t + " ") != std::string::npos ? 1 : 0;
                        const auto size = words(t).size();
                        if (!like)
                            for (size_t k = 0; k < (said.size() >= size ? said.size() - size + 1 : 1); ++k)
                                like = std::max(like, compare(t, join({said.begin() + static_cast<ptrdiff_t>(std::min(k, said.size())), said.begin() + static_cast<ptrdiff_t>(std::min(k + size, said.size()))})).score);
                        e.set("episode", 14 * std::max(0., (like - .6) / .4));
                    }
                    if (const auto runtime = film_length(episode); runtime && minutes) { const auto fit = length_fit(minutes, runtime); e.set("length", (fit > 0 ? 6 : 10) * fit); }
                }
                top[i].score = e.sum();
            }
            sort(top);
        }
        const auto keep = [&]
        {
            const auto third = top.begin() + static_cast<ptrdiff_t>(std::min<size_t>(3, top.size()));
            r.top.assign(top.begin(), third);
            r.others.assign(third, top.begin() + static_cast<ptrdiff_t>(std::min<size_t>(8, top.size())));
        };
        keep();
        if (top[0].title_score < .8 || top[0].score < 70) return refuse("best guess too weak");
        if (top.size() > 1 && top[0].score - top[1].score < 1.5)      // nothing sets them apart: the better known one is the likelier
        {
            size_t best = 0;
            for (size_t i = 1; i < top.size(); ++i)
                if (top[0].score - top[i].score < 1.5 && top[i].title_score >= top[0].title_score - .02 && top[i].points.get("known") > top[best].points.get("known")) best = i;
            r.tie = true;
            std::rotate(top.begin(), top.begin() + static_cast<ptrdiff_t>(best), top.begin() + static_cast<ptrdiff_t>(best) + 1);
            keep();
        }
        const auto& a = top[0];
        if (!r.show && minutes && minutes < 40 && !a.points.has("length"))      // a few minutes long and named like a film: a short film, or a home video
        {
            const auto runtime = film_length(details(a.id));
            if (!runtime && a.points.get("known") < 1.8 && a.title_score < .97) return refuse("too short, and hardly anyone knows that film");
            if (runtime && length_fit(minutes, runtime) < -1.2) return refuse("far shorter than the film");
        }
        r.matched = true;
        r.hit = a;
        r.why = "matched";
        return r;
    }
}
