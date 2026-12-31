// SPDX-License-Identifier: AGPL-3.0-or-later
#include "mpv_rich_presence/recognition/anime_match.hpp"
#include "mpv_rich_presence/recognition/pattern.hpp"

#include <algorithm>
#include <array>
#include <cmath>
#include <numeric>
#include <set>

namespace mpvrp::recognition
{
    double popularity(const anime& entry) { return std::log10(entry.popularity + 10); }
    bool is_series(const std::string& format) { return format == "TV" || format == "ONA" || format == "TV_SHORT"; }
    std::optional<int> year_of(const anime& entry) { return entry.year.value_or(0) ? entry.year : entry.season_year; }

    namespace
    {
        using entries = std::vector<anime_ref>;
        using ids = std::vector<int>;

        bool is_extra(const std::string& format) { return format == "OVA" || format == "SPECIAL"; }
        int released(const anime& m) { return m.episodes.value_or(0) ? *m.episodes : 9999; }      // not announced or still airing: no known end
        std::string plain(const std::string& s) { return trim(RX(R"(\s+)").replace(RX(R"([^\w\s:;/!?.'&-])").replace(s, " "), " ")); }
        std::string camel(const std::string& s) { return RX(R"((?<=[a-z])(?=[A-Z]\w))").replace(s, " "); }      // "NieR" stays whole
        template <typename T, typename V> bool has(const T& list, const V& value) { return std::find(list.begin(), list.end(), value) != list.end(); }
        void add(ids& list, int id) { if (!has(list, id)) list.push_back(id); }

        std::vector<relation> edges(const anime& m, std::initializer_list<std::string_view> types)
        {
            std::vector<relation> out;
            for (const auto& edge : m.relations) if (edge.anime && has(types, edge.type)) out.push_back(edge);
            return out;
        }

        bool linked(const anime& a, const anime& b)
        {
            const auto to = [](const anime& x, const anime& y) { return std::any_of(x.relations.begin(), x.relations.end(), [&](const auto& e) { return e.id == y.id; }); };
            return a.id == b.id || to(a, b) || to(b, a);
        }

        // Two seasons with only an OVA between them: "NEW GAME!" and "NEW GAME!!".
        bool neighbours(const anime& a, const anime& b)
        {
            const auto near_a = edges(a, {"SEQUEL", "PREQUEL", "PARENT", "SIDE_STORY"}), near_b = edges(b, {"SEQUEL", "PREQUEL", "PARENT", "SIDE_STORY"});
            return std::any_of(near_a.begin(), near_a.end(), [&](const auto& x) { return std::any_of(near_b.begin(), near_b.end(), [&](const auto& y) { return x.id == y.id; }); });
        }

        // The file's own name is one of the entry's names once spaces are ignored.
        bool glued(const std::string& title, const anime& m)
        {
            const auto a = without_spaces(norm(title));
            const auto& all = m.titles();
            return std::any_of(all.begin(), all.end(), [&](const auto& t) { return alikeness(a, without_spaces(t.text)) >= .95; });
        }

        bool same_family(const anime& a, const anime& b)
        {
            const auto names = [](const anime& m)
            {
                std::vector<std::vector<std::string>> out;
                for (const auto* t : {&m.romaji, &m.english}) if (!t->empty()) out.push_back(words(norm(take_season(*t).title)));
                return out;
            };
            const auto x = names(a), y = names(b);
            for (const auto& p : x)
                for (const auto& q : y)
                    if (const auto k = std::min({size_t{2}, p.size(), q.size()}); k && std::equal(p.begin(), p.begin() + static_cast<ptrdiff_t>(k), q.begin())) return true;
            return false;
        }

        struct link { anime_ref entry; int season = 1, part = 1; };
        using chain = std::vector<link>;

        std::optional<size_t> place_in(const chain& line, int id)
        {
            const auto at = std::find_if(line.begin(), line.end(), [&](const auto& c) { return c.entry->id == id; });
            return at == line.end() ? std::nullopt : std::optional(static_cast<size_t>(at - line.begin()));
        }

        // Entries that continue the same named arc, as in "Thousand-Year Blood War" and its later parts.
        chain arc_of(const chain& line, size_t i)
        {
            chain out{line[i]};
            for (size_t j = i + 1; j < line.size(); ++j)
            {
                bool same = false;
                for (const auto& v : line[j].entry->titles())
                    for (const auto& b : line[i].entry->titles()) same |= b.source < 2 && length(b.text) > 5 && v.text.starts_with(b.text);
                if (!same) break;
                out.push_back(line[j]);
            }
            return out;
        }

        using hit = std::optional<std::pair<anime_ref, int>>;
        // Spends the number entry by entry.
        hit walk(const chain& line, int episode, const std::function<int(const anime&)>& count)
        {
            for (const auto& c : line)
            {
                const auto size = count(*c.entry);
                if (episode <= size) return std::pair{c.entry, episode};
                episode -= size;
            }
            return {};
        }

        chain tail(const chain& line, size_t from) { return from < line.size() ? chain(line.begin() + static_cast<ptrdiff_t>(from), line.end()) : chain{}; }

        // The answers so far, and how many requests they took.
        class source
        {
        public:
            source(web& net, title_list& list) : net(net), list(list) {}

            entries find(const std::vector<std::string>& queries)
            {
                requests += static_cast<int>(queries.size());      // AniList counts each search, even when several share one request
                entries out;
                for (const auto& found : net.search_anime(queries))
                    for (const auto& m : found)
                    {
                        remember(m);
                        if (std::none_of(out.begin(), out.end(), [&](const auto& x) { return x->id == m->id; })) out.push_back(m);
                    }
                return out;
            }

            void expect_help(const std::string& query) { net.expect_suggestions(query); }
            entries help(const std::string& query)
            {
                ids got;
                for (const auto id : net.suggest_anime(query)) if (!known(id)) got.push_back(id);
                if (got.empty()) return {};
                ++requests;
                auto out = net.anime_by_id(got);
                for (const auto& m : out) { all.erase(std::remove_if(all.begin(), all.end(), [&](const auto& x) { return x->id == m->id; }), all.end()); all.push_back(m); }
                return out;
            }

            // Entries this computer's own list has under the name.
            entries local(const std::string& query)
            {
                ids got;
                for (const auto id : list.anime(query)) if (!known(id)) got.push_back(id);
                return got.empty() ? entries{} : by_id(got);
            }

            entries by_id(const ids& want)
            {
                ids miss;
                for (const auto id : want) if (!known(id)) add(miss, id);
                if (!miss.empty())
                {
                    ++requests;
                    batch = true;
                    // one request brings the neighbours as well, so a long franchise needs few round trips
                    const auto take = [&](const anime& m, bool shows) { for (const auto& e : edges(m, {"SEQUEL", "PREQUEL"})) if (!known(e.id) && (!shows || e.format == "TV" || e.format == "ONA")) add(miss, e.id); };
                    for (const auto id : want)
                        for (const auto& m : all)
                            if (m->id == id || std::any_of(m->relations.begin(), m->relations.end(), [&](const auto& x) { return x.id == id; })) take(*m, false);
                    for (size_t i = 0; i < std::min<size_t>(12, all.size()); ++i) take(*all[i], true);
                    if (miss.size() > 50) miss.resize(50);
                    for (const auto& m : net.anime_by_id(miss)) remember(m);
                }
                entries out;
                for (const auto id : want) if (const auto m = known(id)) out.push_back(m);
                return out;
            }

            // Does this season start at episode 0? AniList can show one season's streaming list on every season, so its length must fit.
            bool zero(const chain& whole, const anime_ref& m)
            {
                const auto found = place_in(whole, m->id);
                const chain line = found ? whole : chain{{m, 1, 1}};
                const auto i = found.value_or(0);
                if (i && line[i - 1].season == line[i].season) return false;      // only the first part can hold it
                ids want;
                for (const auto& c : line) if (!episodes.contains(c.entry->id)) want.push_back(c.entry->id);
                if (!want.empty())
                {
                    if (!batch) ++requests;      // otherwise asked together with the entries themselves
                    batch = true;
                    for (auto& [id, names] : net.anime_episodes(want)) episodes[id] = std::move(names);
                }
                const auto& t = episodes[m->id];
                std::optional<std::string> name;
                for (const auto& x : t)
                    if (RX(R"((?i)episode 0\b)").prefix(x)) { name = norm(RX(R"((?i)^episode 0\b\W*)").replace(x, "")); break; }
                if (!name) return false;
                if (length(*name) > 5)
                    for (const auto& k : all)      // that episode 0 has its own entry
                        if (k->id != m->id && (is_extra(k->format) || k->format == "MOVIE"))
                            for (const auto& v : k->titles()) if (v.text.find(*name) != std::string::npos) return false;
                const auto size = static_cast<int>(t.size());
                int group = 0, arc = 0;
                for (const auto& c : line) if (c.season == line[i].season) group += c.entry->episodes.value_or(0);
                for (const auto& c : arc_of(line, i)) arc += c.entry->episodes.value_or(0);
                return m->episodes == size || size == group || size == arc;
            }

            int requests = 0;
        private:
            anime_ref known(int id) const
            {
                const auto at = std::find_if(all.begin(), all.end(), [&](const auto& m) { return m->id == id; });
                return at == all.end() ? nullptr : *at;
            }
            void remember(const anime_ref& m) { if (!known(m->id)) all.push_back(m); }

            web& net;
            title_list& list;
            entries all;
            std::map<int, std::vector<std::string>> episodes;
            bool batch = false;
        };

        // Up to six lenient searches: whole name, name without its tail, run-together words split, halves, folder name.
        std::vector<std::string> searches(const file_name& n, const std::vector<file_name>& folders)
        {
            const auto t = plain(n.title);
            std::vector<std::string> out;
            const auto put = [&](const std::string& text)
            {
                const auto q = strip(RX(R"(\s+)").replace(text, " "), " -:;.,");
                const auto fold = casefold(q);
                if (length(q) >= 2 && std::none_of(out.begin(), out.end(), [&](const auto& o) { return casefold(o) == fold; })) out.push_back(q);
            };
            if (n.soft && *n.soft < 1900) put(RX(R"(\s*\d+$)").replace(t, ""));      // finds "Mob Psycho 100" as well as "Show 32"
            if (RX(R"((?:gekijou ?-?ban|eiga)\s)", true).prefix(t)) put(RX(R"(^(?:gekijou ?-?ban|eiga)\s+)", true).replace(t, ""));
            if (!t.empty() && (!generic_name(t) || (all_digits(t) && length(t) > 2))) put(t);
            if (!folders.empty() && (t.empty() || length(norm(t)) < 9)) put(plain(folders[0].title));
            const auto base = RX(R"(\b(?:the movie|movie|ova|oad|specials?)\b.*)", true).replace(t, "");
            put(base);
            put(camel(t));
            if (!n.alts.empty()) put(plain(n.alts[0]));
            std::vector<std::string> w;
            const auto whole = camel(base);
            for (auto& x : words(whole.empty() ? camel(t) : whole)) if (RX(R"(\w)").test(x)) w.push_back(std::move(x));
            const auto half = static_cast<ptrdiff_t>(w.size() / 2);
            if (w.size() >= 4) { put(join({w.begin(), w.begin() + half})); put(join({w.begin() + half, w.end()})); }
            else if (w.size() >= 2) put(*std::max_element(w.begin(), w.end(), [](const auto& a, const auto& b) { return length(a) < length(b); }));
            if (w.size() >= 4 && length(w[0]) > 5) put(w[0]);
            if (!folders.empty()) put(plain(folders[0].title));
            for (size_t i = 1; i < std::min<size_t>(3, folders.size()); ++i) put(plain(folders[i].title));
            std::vector<std::string> longer;
            for (const auto& x : w) if (length(x) > 4) longer.push_back(x);
            std::stable_sort(longer.begin(), longer.end(), [](const auto& a, const auto& b) { return length(a) > length(b); });
            for (size_t i = 0; i < std::min<size_t>(2, longer.size()); ++i) put(longer[i]);
            if (out.size() > 6) out.resize(6);
            return out;
        }

        // Everything except the title, in points.
        evidence weigh(const file_name& n, const anime& m, double t)
        {
            evidence e;
            const auto& format = m.format;
            const auto count = m.episodes.value_or(0), duration = m.duration.value_or(0);
            const bool single = count == 1, film = format == "MOVIE";
            const std::optional<double> wanted = duration ? std::optional<double>(duration) : std::nullopt;
            double d = length_fit(n.minutes * std::max(1, n.split.value_or(1)), wanted, n.episode == 1 || n.episode == m.episodes || n.last.value_or(0));
            if (n.split.value_or(0)) d = std::max(d, length_fit(n.minutes, wanted));
            if (d < 0 && n.episode && is_series(format) && duration >= 15 && n.minutes > duration)      // first and last episodes are often longer
            {
                if (n.usual) d = std::max(d, .8 * length_fit(n.usual, wanted));
                else if (n.minutes <= 4 * duration) d = std::max(d, -.35);
            }
            double size = d > 0 ? 9 * d : 13 * d;
            if (d < 0 && n.fansub && n.episode) size *= .6;
            if (d < 0 && !n.episode && count > 1 && duration && n.minutes && std::abs(std::log(n.minutes / (count * duration))) < .12) size = 2;      // the whole thing in one file
            if ((n.episode == 0 || n.half) && is_series(format) && size < -8) size = -8;      // an extra episode need not be as long as the show's own
            e.set("length", size);
            if (n.year.value_or(0))
            {
                const auto y = year_of(m);
                const auto gap = y ? std::optional(std::abs(*n.year - *y)) : std::nullopt;
                const double g = gap ? year_fit(*gap) : 0;
                e.set("year", g > 0 ? 7 * g : g * (n.episode && gap && *gap <= 12 && n.fansub ? 8 : !n.episode ? 38 : 24));
            }
            double kind = 0;
            if (n.episode && n.kind != "ova" && n.kind != "special")
                kind = film && count <= 1 ? -14 : is_extra(format) ? (count > 1 && *n.episode <= count ? 3 : -5) : 3;
            else if (n.kind == "movie") kind = film ? 8 : -8;
            else if (n.kind == "ova" || n.kind == "special") kind = is_extra(format) ? 6 : format == "ONA" ? 2 : -6;
            else kind = single ? 4 : !count || count > 3 ? -9 : -2;
            if (format == "MUSIC") kind -= 25;
            e.set("kind", kind);
            e.set("popularity", std::min(9., 1.7 * std::max(0., popularity(m) - 1)));
            if (!n.raw.empty() && t >= .9) e.set("signs", std::array{0., 1., 4.}[static_cast<size_t>(sign_match(n.raw, m, n.title))]);
            if (!n.format.empty()) e.set("format", format == n.format || (n.format == "TV" && format == "TV_SHORT") ? 7 : is_series(format) && is_extra(n.format) ? 0 : -3);
            if (m.status == "NOT_YET_RELEASED") e.set("unreleased", -14);      // nobody has a file of it yet
            const auto season = m.marks().season.value_or(0);
            if (n.season.value_or(0) && season && n.season != season) e.set("season", *n.season == 1 && !n.guessed ? -8 : -3);
            if (!n.season.value_or(0) && season > 1)      // nothing in the file says a later season
            {
                const auto mine = words(norm(n.title));
                const auto theirs = numbers(m.all_words());
                if (std::none_of(theirs.begin(), theirs.end(), [&](const auto& k) { return has(mine, k); })) e.set("season", -3);
            }
            if (!n.title.empty()) e.set("words", t >= .97 && glued(n.title, m) ? 0 : -14 * (1 - found(norm(n.title), m)));      // a word of the file that none of the entry's names has
            e.set("style", n.fansub ? 5 : n.scene ? -4 : 0);
            return e;
        }

        double total(double t, const evidence& e) { return 78 * t + e.sum(); }

        // Good enough to stop searching: the title fits, nothing speaks against it, and nothing unrelated is close.
        bool convincing(const std::vector<anime_candidate>& rows)
        {
            const auto& top = rows[0];
            if (top.title < .93 || top.score < 80 || top.points.get("length") < -9 || top.points.get("year") < 0) return false;
            return std::all_of(rows.begin() + 1, rows.end(), [&](const auto& r) { return top.score - r.score >= 4 || related(*top.entry, *r.entry); });
        }

        std::string first_words(const std::string& title)
        {
            auto w = words(camel(tidy(title)));
            if (w.size() > 2) w.resize(2);
            else if (w.size() == 2) w.resize(1);
            else w.clear();
            const auto out = join(w);
            return length(out) >= (w.size() == 2 ? 8 : 5) ? out : "";
        }

        class matcher
        {
        public:
            matcher(web& net, title_list& list, const anime_options& options) : src(net, list), list(list), cut(list), options(options) {}
            anime_result run(std::string file, const std::vector<std::string>& folders, double minutes);
            anime_result place(const anime_ref& entry, std::string file, const std::vector<std::string>& folders, double minutes, int offset);
            int requests() const { return src.requests; }

        private:
            using rows_t = std::vector<anime_candidate>;

            anime_result& done(const std::string& why, double score = 0, std::optional<int> guess = {})
            {
                result.why = why;
                if (score) result.score = score;
                result.guess = guess;
                return result;
            }

            anime_result& ok(const anime_ref& x, std::optional<int> episode = {}, std::string why = "matched", bool watch = true)
            {
                if (!x) return done("best guess too weak", rows()[0].score, rows()[0].entry->id);
                if (other && watch) { why = "named only by its folder, shown but not counted"; watch = false; episode.reset(); }
                done(why, top.score);
                result.entry = x;
                result.episode = episode;
                result.watch = watch && episode && *episode > 0 && *episode <= released(*x) && x->status != "NOT_YET_RELEASED";
                return result;
            }
            anime_result& finish(const anime_ref& x, std::optional<int> episode, const std::string& why = "matched", bool watch = true)
            {
                if (n.last.value_or(0)) return ok(x, episode, "several episodes in one file, shown but not counted", false);
                return ok(x, episode, why, watch);
            }

            rows_t& rows() { return result.rows; }
            void consider(const queries& wanted, const anime_ref& m)
            {
                auto fit = title_score(wanted, *m);
                auto points = weigh(n, *m, fit.score);
                rows().push_back({total(fit.score, points), fit.score, m, fit.parts, std::move(points), std::move(fit.text)});
                seen.insert(m->id);
            }
            void sort() { std::stable_sort(rows().begin(), rows().end(), [](const auto& a, const auto& b) { return a.score > b.score; }); }

            void search(const std::vector<std::string>& ask, const queries& wanted, const std::string& file);
            void look_around(const queries& wanted, const std::string& file);
            void read(std::string& file, const std::vector<std::string>& folders, double minutes);
            anime_result& settle();
            anime_result& seasons(const anime_ref& start);
            anime_result& special();
            std::pair<chain, std::set<int>> chain_of(const anime_ref& m);

            source src;
            title_list& list;
            spacing cut;
            const anime_options& options;
            anime_result result;
            file_name& n = result.name;
            std::vector<file_name> fs;
            queries own;
            anime_candidate top;
            std::set<int> seen;
            bool other = false;         // only a folder named the show, the file is called something else
            bool stopped = false;
        };

        void matcher::read(std::string& file, const std::vector<std::string>& folders, double minutes)
        {
            std::tie(n, fs) = read_names(file, folders, minutes);
            if (!n.title.empty() && file.find(n.title) != std::string::npos)
                if (const auto t = list.apart(n.title); !t.empty())
                {
                    file.replace(file.find(n.title), n.title.size(), t);
                    std::tie(n, fs) = read_names(file, folders, minutes);
                }
            n.usual = options.usual;
            const auto& number_end = RX(R"(\s*\d+$)");
            if (!options.siblings.empty() && (n.episode || (n.soft && options.siblings.size() > 1)))
            {
                std::vector<file_name> others;
                for (const auto& sibling : options.siblings) others.push_back(read_name(sibling));
                if (!n.episode)      // "Name 32" beside "Name 33": the number counts episodes
                {
                    const auto base = [&](const file_name& x) { return norm(number_end.replace(x.title, "")); };
                    std::set<int> alike;
                    for (const auto& x : others) if (x.soft && base(x) == base(n)) alike.insert(*x.soft);
                    if (alike.size() > 1)
                    {
                        n.episode = n.soft;
                        n.title = tidy(number_end.replace(n.title, ""));
                        n.soft.reset();
                        n.marked = true;
                    }
                }
                if (n.episode)      // the other files in the folder show where its numbering starts
                {
                    const auto season = read_name(file).season;
                    std::set<int> numbers;
                    for (const auto& x : others)
                        if (x.episode.value_or(0) && !x.half && x.kind.empty() && !x.extra && x.season == season && norm(x.title) == norm(n.title)) numbers.insert(*x.episode);
                    if (numbers.size() > 1) n.low = *numbers.begin();
                }
            }
        }

        anime_result matcher::place(const anime_ref& m, std::string file, const std::vector<std::string>& folders, double minutes, int offset)
        {
            read(file, folders, minutes);
            if (!n.episode && n.soft && m->episodes != 1) n.episode = n.soft;
            result.rows.push_back({100, 1, m, {1, 1, 1, 1}, {}, m->romaji});
            top = rows()[0];
            if (m->format == "MOVIE" && m->episodes.value_or(1) == 1) return ok(m, 1);
            if (n.extra) return ok(m, {}, "extra, not an episode, shown but not counted", false);
            const bool odd = n.half || n.episode == 0 || n.kind == "ova" || n.kind == "special";
            if (odd && !offset && is_series(m->format))
            {
                auto& found = special();
                if (!found.entry) ok(m, {}, found.why + ", shown but not counted", false);
                return found;
            }
            if (!n.episode) return m->episodes == 1 ? ok(m, 1) : ok(m, {}, "the file has no episode number, shown but not counted", false);
            const auto ep = *n.episode + offset;
            const auto plain_count = [](const anime& x) { return released(x); };
            if (ep <= released(*m)) return ep < 0 ? ok(m, {}, "number is before the first episode, shown but not counted", false) : finish(m, ep);
            const auto line = chain_of(m).first;
            const auto here = place_in(line, m->id).value_or(0);
            // A number counted through every season can point inside the picked entry. Otherwise the file goes on after its end.
            if (!offset) if (const auto found = walk(line, ep, plain_count); found && found->first->id == m->id) return finish(m, found->second);
            if (const auto found = walk(tail(line, here), ep, plain_count)) return finish(found->first, found->second);
            return ok(m, ep, "number is past the end, shown but not counted", false);
        }

        anime_result matcher::run(std::string file, const std::vector<std::string>& folders, double minutes)
        {
            read(file, folders, minutes);
            const auto& number_end = RX(R"(\s*\d+$)");
            if (n.extra) return done("extra, not an episode");
            if (private_name(file, n, !fs.empty())) return done("a recording or download, not a title");

            queries wanted;
            if (!n.title.empty() && !(generic_name(n.title) && !(all_digits(n.title) && minutes > 60))) wanted.emplace_back(norm(n.title), 1);
            if (n.soft) wanted.emplace_back(norm(number_end.replace(n.title, "")), .98);
            if (!n.subtitle.empty() && !n.episode) wanted.emplace_back(norm(n.title + " " + n.subtitle), 1);
            for (const auto& a : n.alts) wanted.emplace_back(norm(a), .97);
            if (n.kind == "special" && !n.title.empty() && !RX(R"((?i)\bspecials?\b)").test(n.title) && RX(R"((?i)\bspecials\b)").test(file)) wanted.emplace_back(norm(n.title + " specials"), .99);      // "Show Specials - 01": the word is part of the entry's name
            if (const auto b = RX(R"(\b(?:the movie|movie|ova|oad|specials?)\b)", true).replace(n.title, ""); !n.kind.empty() && !tidy(b).empty() && norm(b) != norm(n.title)) wanted.emplace_back(norm(b), .99);
            own = wanted;
            std::optional<std::string> arc;      // "Bleach S17E02" inside "BLEACH Sennen Kessen-hen Part 2"
            if (!fs.empty() && !n.title.empty() && n.episode && n.kind.empty() && fs[0].kind.empty())
            {
                const auto a = norm(n.title), b = norm(fs[0].title);
                if (length(b) > length(a) + 3 && b.starts_with(a + " ")) arc = b;
            }
            const bool weak = wanted.empty() || length(wanted[0].first) < 8;
            for (size_t i = 0; i < std::min<size_t>(2, fs.size()); ++i) if (const auto text = norm(fs[i].title); length(text) > 3) wanted.emplace_back(text, weak ? .97 : .90);
            for (const auto* f : {fs.empty() ? nullptr : &fs[0], &n})
                if (f && !f->title.empty())
                    for (size_t i = 0; i < std::min<size_t>(2, f->alts.size()); ++i) wanted.emplace_back(norm(f->title + " " + f->alts[i]), .95);
            if (wanted.empty() || (own.empty() && !(n.episode || !n.kind.empty() || (!fs.empty() && minutes > 35)))) return done("no usable name");
            const auto ask = searches(n, fs);
            if (ask.empty()) return done("no usable name");
            if (!fs.empty())
            {
                const auto& f = fs[0];
                if (!n.season && f.season && (n.title.empty() || compare(norm(n.title), norm(f.title)).score >= .8 || covered(words(norm(n.title)), words(norm(f.title))) > .9))
                {
                    n.season = f.season;
                    n.guessed = true;
                }
                if (!n.part && f.part && f.season && n.season == f.season) n.part = f.part;
                n.final |= f.final;
            }
            n.guessed |= n.season && !read_names(file).first.season;

            search(ask, wanted, file);
            if (stopped) return done("a film or show, not an anime");
            look_around(wanted, file);
            if (rows().empty()) return done("nothing found");
            if (arc)
            {
                const queries whole{{*arc, 1}};
                size_t at = 0;
                std::pair best{-1., -1.};
                for (size_t i = 0; i < rows().size(); ++i)
                    if (const std::pair value{title_score(whole, *rows()[i].entry).score, popularity(*rows()[i].entry)}; value > best) { best = value; at = i; }
                auto named = rows()[at];
                const auto t = best.first, alone = own.empty() ? 0 : title_score({own[0]}, *named.entry).score;
                if (t >= .95 && t > alone + .05 && is_series(named.entry->format))      // the folder names an entry of its own
                {
                    own = whole;
                    n.season = fs[0].season;
                    if (!n.part.value_or(0)) n.part = fs[0].part;
                    n.sure = true;
                    rows().erase(rows().begin() + static_cast<ptrdiff_t>(at));
                    named.score = std::max(named.score, 90.);
                    named.title = t;
                    rows().insert(rows().begin(), std::move(named));
                }
            }
            return settle();
        }

        // AniList counts every search, so ask one, and ask more only while the answer is not convincing.
        void matcher::search(const std::vector<std::string>& ask, const queries& wanted, const std::string& file)
        {
            const auto some = [&](size_t from, size_t to) { return std::vector<std::string>(ask.begin() + static_cast<ptrdiff_t>(std::min(from, ask.size())), ask.begin() + static_cast<ptrdiff_t>(std::min(to, ask.size()))); };
            const auto one = [](const std::string& text) { return text.empty() ? std::vector<std::string>{} : std::vector{text}; };
            struct step { std::string how; std::vector<std::string> what; };
            // The forgiving helper names entries to look at, whatever the spelling. Then more searches of AniList's own.
            std::vector<step> steps{{"find", some(0, 1)}};
            if (!n.title.empty()) steps.push_back({"local", {n.title}});
            steps.push_back({"help", one(RX(R"((?<=\w{5}) (?:II+|[2-9])$)").replace(camel(ask[0]), ""))});
            const auto helper = steps.size() - 1;
            for (auto& s : std::vector<step>{{"find", some(1, 2)}, {"find", some(2, 4)}, {"half", one(first_words(n.title))}, {"last", some(4, 5)}}) steps.push_back(std::move(s));

            const auto whole = RX(R"(^(\S{7,}) \d{1,2}$)").replace(RX(R"((?i)\s*season ?\d+$)").replace(ask[0], ""), R"(\1)");
            const bool alone = words(camel(whole)).size() == 1;
            const auto apart = cut.spaced(camel(whole));
            const bool certain = cut.sure(apart);
            const auto known_part = alone ? cut.part(whole) : cut.mended(whole);
            const auto rough = alone && !certain ? cut.regrouped(whole) : "";
            auto at = static_cast<ptrdiff_t>(helper) + 1;
            if (!apart.empty())      // "LOOKBACK": the searches only know "look back"
            {
                if (alone && certain) steps[helper] = {"help", {apart}};
                steps.insert(steps.begin() + at++, {"apart", {apart}});
            }
            if (!rough.empty() && rough != apart && rough != known_part) steps.insert(steps.begin() + at, {"apart", {rough}});      // "scissorseven"
            if (!known_part.empty() && known_part != apart) steps.insert(steps.begin() + at, {"apart", {known_part}});      // "stray dogs" of "BUNGOSTRAYDOGS"
            if (const auto together = cut.joined(whole); !together.empty()) steps.push_back({"joined", {together}});      // "Nise monogatari", "Cho bits": last resort

            const auto title = [&] { return rows().empty() ? 0. : rows()[0].title; };
            if (!steps[helper].what.empty() && !(options.known && n.year.value_or(0)) && list.anime(n.title).empty()) src.expect_help(steps[helper].what[0]);
            for (size_t i = 0; i < steps.size(); ++i)
            {
                auto [how, what] = steps[i];
                if (how == "local" && title() >= .93) continue;
                if (i < 2 && options.known && !n.fansub && n.kind != "ova" && n.kind != "special" && (i ? title() < .85 : n.year.value_or(0) != 0) && options.known(i == 0)) { stopped = true; return; }
                if (how == "joined")
                {
                    if (title() >= .85 || (!options.last_try && !n.fansub && (!n.episode || n.season) && title() < .55)) break;
                    how = "find";
                }
                if (how == "apart")
                {
                    if (title() >= .85) continue;
                    how = "find";
                }
                if (how == "half")      // the helper gave nothing for the whole name: ask with its first words
                {
                    if (title() >= .6 || what.empty() || length(what[0]) < 5 || !(n.fansub || !n.kind.empty() || n.episode)) continue;
                    how = "help";
                }
                if (how == "last")      // only for a file that is surely anime and still unknown
                {
                    if (title() >= .7 || !(n.fansub || n.kind == "ova")) continue;
                    how = "find";
                }
                if (what.empty()) continue;
                if (how == "find" && !rows().empty() && what == some(2, 4) && title() < .45 && !n.fansub && n.kind != "ova")      // nothing even resembles the name: it is not an anime
                {
                    if (!n.kind.empty()) continue;      // "Bleach New Movie 2": the helper gets one more try with the first words
                    break;
                }
                if (how == "find" && i == 1 && title() >= .93) continue;
                for (const auto& m : how == "find" ? src.find(what) : how == "local" ? src.local(what[0]) : src.help(what[0]))
                    if (!m->format.empty() && !seen.contains(m->id)) consider(wanted, m);
                sort();
                if (!rows().empty() && convincing(rows())) break;
            }
        }

        // A film or special the search did not bring: look among the relations of the series it did bring.
        void matcher::look_around(const queries& wanted, const std::string& file)
        {
            if (rows().empty() || n.episode) return;
            if (n.minutes)
            {
                const auto& first = rows()[0];
                const auto t = first.title, missing = first.points.get("words"), size = first.points.get("length");
                if ((t >= .7 && is_series(first.entry->format) && size < -8) || (.5 <= t && t < .8 && first.entry->format == "MOVIE" && missing < -3 && n.minutes >= 35)
                    || (.45 <= t && t < .8 && missing < -3 && RX(R"((?i)\b(?:movie|specials?|ova|oad)\b)").test(file)))
                {
                    ids want;
                    for (size_t i = 0; i < std::min<size_t>(4, rows().size()); ++i)      // its series may be among the results already
                        if (!i || (rows()[i].title >= .45 && related(*first.entry, *rows()[i].entry)))
                            for (const auto& x : edges(*rows()[i].entry, {"SIDE_STORY", "SEQUEL", "PREQUEL", "PARENT", "OTHER", "SPIN_OFF", "SUMMARY", "ALTERNATIVE"})) if (!seen.contains(x.id)) add(want, x.id);
                    if (want.size() > 50) want.resize(50);
                    for (int hop = 0; hop < 4; ++hop)
                    {
                        const auto got = want.empty() ? entries{} : src.by_id(want);
                        want.clear();
                        for (const auto& m : got)
                        {
                            if (m->format.empty() || seen.contains(m->id)) continue;
                            consider(wanted, m);
                            if (is_series(m->format)) for (const auto& x : edges(*m, {"SIDE_STORY", "SEQUEL", "PREQUEL", "PARENT", "OTHER", "SUMMARY"})) if (!seen.contains(x.id)) want.push_back(x.id);
                        }
                        sort();
                        if (convincing(rows()) || (rows()[0].score >= 76 && rows()[0].points.get("length") > 0)) break;
                        if (want.size() > 50) want.resize(50);
                    }
                }
            }
            // "... 2" is the best guess, but the file has no number: look at the one before it as well
            if (const auto& first = rows()[0]; first.entry->format == "MOVIE" && first.points.get("season") < 0 && first.points.get("length") < 5)
            {
                ids want;
                for (const auto& x : edges(*first.entry, {"PREQUEL", "PARENT"})) if (x.format == "MOVIE" && !seen.contains(x.id)) want.push_back(x.id);
                for (const auto& m : src.by_id(want)) consider(wanted, m);
                sort();
            }
        }

        // The main line of a franchise, oldest first, and the entries behind a step that had two possible sequels.
        std::pair<chain, std::set<int>> matcher::chain_of(const anime_ref& start)
        {
            entries line{start};
            std::set<int> passed{start->id}, fork;
            for (const std::string_view way : {"PREQUEL", "SEQUEL"})
            {
                auto cur = start;
                bool unsure = false;
                while (line.size() < 24)
                {
                    ids next, hop;
                    for (const auto& x : edges(*cur, {way}))
                    {
                        if (passed.contains(x.id)) continue;
                        if (is_series(x.format)) next.push_back(x.id);
                        else if (x.format == "MOVIE" || is_extra(x.format)) hop.push_back(x.id);
                    }
                    if (next.empty() && !hop.empty())      // a film or OVA can sit between two seasons
                        for (const auto& h : src.by_id(hop)) for (const auto& x : edges(*h, {way})) if (x.format == "TV" && !passed.contains(x.id)) next.push_back(x.id);
                    if (next.empty()) break;
                    entries got;
                    const auto length_of = [](const anime& m) { return m.duration.value_or(0) ? *m.duration : 24; };
                    for (const auto& g : src.by_id(next)) if (length_of(*g) >= .5 * length_of(*cur)) got.push_back(g);      // shorts are not the next season
                    if (got.empty()) break;
                    const auto was = cur;
                    const auto rank = [&](const anime& g) { return std::tuple{!same_family(*was, g), g.format != "TV", -popularity(g)}; };
                    std::stable_sort(got.begin(), got.end(), [&](const auto& a, const auto& b) { return rank(*a) < rank(*b); });
                    if (!same_family(*was, *got[0])) break;      // a different series of the franchise: numbers do not run on into it
                    cur = got[0];
                    passed.insert(cur->id);
                    if (got.size() > 1 && same_family(*was, *got[1]) && got[1]->format == cur->format && popularity(*got[1]) > popularity(*cur) - .7) unsure = true;
                    if (unsure) fork.insert(cur->id);
                    way == "PREQUEL" ? line.insert(line.begin(), cur) : line.insert(line.end(), cur);
                }
            }
            // Season numbers: stated ones win, a "part" keeps the season, anything else counts up.
            chain out;
            int s = 0, p = 1;
            for (const auto& x : line)
            {
                auto [a, b, final] = x->marks();
                const auto* before = out.empty() ? nullptr : out.back().entry.get();
                if (before && !same_family(*before, *x) && !(a.value_or(0) && *a > s)) { s = 0; p = 1; }      // another series of the franchise counts its own seasons
                if (a.value_or(0) > 1 && !before && edges(*x, {"PREQUEL"}).empty()) a.reset();      // nothing comes before it, so the number belongs to the name
                const auto part = b.value_or(0);
                if (a && *a > s) { s = *a; p = part ? part : 1; }
                else if (a && *a == s && before) p = part ? part : p + 1;
                else if (part > 1 && before) p = part;
                else if (before && RX(R"(\bkouhen$)").test(norm(x->romaji)) && RX(R"(\bzenpen$)").test(norm(before->romaji))) ++p;
                else if (final && before && before->marks().final) ++p;
                else { ++s; p = part ? part : 1; }
                out.push_back({x, s, p});
            }
            return {out, fork};
        }

        anime_result& matcher::settle()
        {
            top = rows()[0];
            auto m = top.entry;
            double lead = 99;
            for (size_t i = 1; i < rows().size(); ++i) if (!related(*m, *rows()[i].entry)) { lead = top.score - rows()[i].score; break; }
            const auto title = norm(n.title);
            const bool one_word = words(title).size() == 1;
            if (top.score < 68)      // a fan edit or a file with its own name inside the show's folder
                for (const auto& r : rows())
                    if (r.title >= .9 && r.score >= 60 && is_series(r.entry->format))
                        for (const auto& f : fs)
                            for (const auto& v : r.entry->titles())
                                if (v.weight == 1 && compare(norm(f.title), v.text).score >= .995)
                                {
                                    done("named only by its folder, shown but not counted", r.score);
                                    result.entry = r.entry;
                                    return result;
                                }
            if (top.score < 68 || top.title < .70 || (top.title < .85 && top.score < 75 && one_word)) return done("best guess too weak", top.score, m->id);
            const bool twin = std::any_of(rows().begin() + 1, rows().end(), [&](const auto& r)
            {
                return r.title >= .995 && top.title >= .995 && std::abs(r.score - top.score) < 4 && r.entry->format == m->format && !linked(*m, *r.entry) && !neighbours(*m, *r.entry)
                    && popularity(*m) - popularity(*r.entry) < .3 && !(top.points.get("signs") >= 4 && 4 > r.points.get("signs"));
            });
            if (!n.sure && !(n.half || n.episode == 0) && (twin || (lead < 4 && top.score < 88))) return done("two different titles fit equally well", top.score, m->id);
            other = !title.empty() && !generic_name(n.title) && found(title, *m) < .5 && !glued(n.title, *m);
            if (!n.episode && n.soft && !(m->episodes == 1 && top.title >= .9 && has(words(top.text), std::to_string(*n.soft))) && m->format != "MOVIE" && compare(title, top.text).score < .999) n.episode = n.soft;
            if ((n.kind == "ova" || n.kind == "special") && is_series(m->format) && n.episode.value_or(0) && top.title >= .88 && n.season != 0)
                if (const auto word = RX(R"(\b(?:specials?|sp|extras?|bonus|ova|oad|oav)\b)", true).search(n.title))      // "Super Extra" is this season's own name
                    for (const auto& v : m->titles()) if (v.weight == 1 && has(words(v.text), norm(word[0]))) { n.kind.clear(); break; }
            if (n.half || n.episode == 0 || n.kind == "ova" || n.kind == "special" || n.season == 0) return special();
            const auto count = m->episodes.value_or(0), duration = m->duration.value_or(0);
            if (!n.episode)
            {
                if (count == 1 || m->format == "MOVIE")
                    return top.title >= .88 || (top.parts.theirs >= .93 && top.parts.letters >= .82) ? ok(m, 1) : ok(m, 1, "only part of the film's name, shown but not counted", false);
                if (count && n.minutes && duration && std::abs(std::log(n.minutes / (count * duration))) < .15) return ok(m, count, "whole series in one file");
                return done("a series, but the file has no episode number", top.score, m->id);
            }
            const auto ep = *n.episode;
            if (!n.format.empty() && !n.season && m->format == n.format && count && ep <= count && top.title >= .9) return ok(m, ep);      // the name says which format it is
            if (m->format == "MOVIE" && (!n.season || n.guessed || n.season == 1))      // "Kizumonogatari 02": the second film of a series
            {
                std::vector<anime_ref> films;
                for (const auto& r : rows()) if (r.entry->format == "MOVIE" && r.title >= top.title - .05 && related(*m, *r.entry)) films.push_back(r.entry);
                anime_ref nth;
                for (const auto& f : films) if (!nth && (f->marks().season == ep || f->marks().part == ep)) nth = f;
                if (!nth && films.size() > 1 && ep >= 1 && static_cast<size_t>(ep) <= films.size())
                {
                    const auto key = [](const anime& f) { const auto y = year_of(f).value_or(0); return std::pair{y ? y : 9999, f.id}; };
                    std::stable_sort(films.begin(), films.end(), [&](const auto& a, const auto& b) { return key(*a) < key(*b); });
                    nth = films[static_cast<size_t>(ep) - 1];
                }
                if (nth && length_fit(n.minutes, nth->duration) >= 0) return ok(nth, 1);
            }
            if (m->format == "MOVIE" || m->format == "MUSIC" || is_extra(m->format))
            {
                if ((count > 1 && ep <= count) || (count == 1 && ep == 1 && !n.season.value_or(0)))
                {
                    if (m->format != "MUSIC") return ok(m, ep);
                }
                else
                {
                    const auto alt = std::find_if(rows().begin(), rows().end(), [&](const auto& r) { return is_series(r.entry->format) && related(*m, *r.entry) && r.title >= .7; });
                    if (alt == rows().end()) return done("a film, but the file has an episode number", top.score, m->id);
                    m = alt->entry;
                }
            }
            return seasons(m);
        }

        // Which entry of the franchise, and which number inside it.
        anime_result& matcher::seasons(const anime_ref& start)
        {
            auto m = start;
            const auto ep = *n.episode;
            const auto late = [&](const anime_ref& x) { return ep == released(*x) && (!n.season || n.guessed) && src.zero(chain_of(x).first, x); };      // a season that starts at episode 0 ends one number earlier
            const bool better = std::any_of(rows().begin(), rows().end(), [&](const auto& r) { return is_series(r.entry->format) && r.title > top.title + .03 && related(*m, *r.entry); });      // a later entry carries the name better
            const bool inside_it = 0 < ep && ep <= released(*m) && !n.part.value_or(0) && !n.final;
            if (!better && edges(*m, {"PREQUEL"}).empty() && (!n.season || n.season == 1) && inside_it && !late(m)) return finish(m, ep);      // first season, nothing to work out
            queries mine = own;
            if (mine.empty() && !fs.empty()) mine.emplace_back(norm(fs[0].title), 1);
            double exact = 0;
            for (const auto& q : mine) for (const auto& v : m->titles()) if (v.weight == 1) exact = std::max(exact, compare(q.first, v.text).score);
            if (!n.season && inside_it && exact >= .995 && !m->marks().season && !late(m)) return finish(m, ep);      // named exactly
            auto [line, fork] = chain_of(m);
            auto here = *place_in(line, m->id);
            // A title with its season word taken off is only the name of the whole series, so it points at no entry in particular.
            std::vector<double> fit;
            for (const auto& c : line)
            {
                double best = 0;
                for (size_t i = 0; i < std::min<size_t>(2, mine.size()); ++i)
                    for (const auto& v : c.entry->titles())
                    {
                        const bool numbered = v.season.value_or(0) || v.part.value_or(0) || v.final;
                        best = std::max(best, compare(mine[i].first, v.text).score * mine[i].second * (v.weight < 1 && numbered ? .93 : v.weight));
                    }
                if (!n.raw.empty() && (!n.season || *n.season > 1 || n.guessed) && sign_match(n.raw, *c.entry, n.title) == 2) best += .04;
                fit.push_back(best);
            }
            const auto best_fit = *std::max_element(fit.begin(), fit.end()) - .03;
            const auto first_close = static_cast<size_t>(std::find_if(fit.begin(), fit.end(), [&](double v) { return v >= best_fit; }) - fit.begin());
            const auto close = std::count_if(fit.begin(), fit.end(), [&](double v) { return v >= best_fit; });
            if (!mine.empty() && static_cast<size_t>(close) < line.size()) here = first_close;
            const bool named = here > 0 && !mine.empty() && first_close > 0;
            if (named) m = line[here].entry;
            const auto last_season = [&] { int s = 0; for (const auto& c : line) s = std::max(s, c.season); return s; };
            const auto plain_count = [](const anime& x) { return released(x); };
            const auto counted_differently = [](int season) { return "season " + std::to_string(season) + " is counted differently on AniList, shown but not counted"; };
            if (named && !m->marks().season && !n.final)
            {
                const auto whole = line[here].season, want = n.season.value_or(0);
                if (n.absolute.value_or(0) > ep)
                    if (const auto found = walk(line, *n.absolute, plain_count); found && *place_in(line, found->first->id) >= here) return finish(found->first, found->second);
                line = tail(line, here);
                for (auto& c : line) c.season -= whole - 1;
                here = 0;
                if (want && want != 1)
                {
                    if (released(*m) >= 50 && !n.guessed) return ok(m, {}, counted_differently(want), false);
                    const auto arc = arc_of(line, 0);
                    const auto parts = static_cast<int>(arc.size());
                    if (n.guessed || want > last_season() + (parts > 1 ? parts : 0)) n.season.reset();
                    else if (want == whole && parts < 2) n.season = 1;
                    else if (parts > 1 && want <= parts)
                    {
                        line = tail(line, static_cast<size_t>(want) - 1);
                        const auto first = line[0];
                        for (auto& c : line) { if (c.season == first.season) c.part -= first.part - 1; c.season -= first.season - 1; }
                        n.season = 1;
                        n.part.reset();
                    }
                    else if (want > last_season()) n.season.reset();
                }
            }
            // Numbers used up by an entry. One that starts at episode 0 uses one number less.
            const std::function<int(const anime&)> count = [&](const anime& x)
            {
                const auto c = released(x);
                const auto at = place_in(line, x.id).value_or(0);
                if (ep == c && at + 1 < line.size() && line[at + 1].entry->status == "NOT_YET_RELEASED") return c;      // the next season cannot be on disk yet
                if (c >= 9999 || ep < c) return c;
                const auto entry = place_in(line, x.id) ? line[at].entry : std::make_shared<const anime>(x);
                return src.zero(line, entry) ? c - 1 : c;
            };
            const auto total_before = [&](const link& c) { int sum = 0; for (const auto& x : line) { if (x.entry->id == c.entry->id) break; sum += count(*x.entry); } return sum; };
            const auto want = n.season.value_or(0);
            auto part = n.part.value_or(0);
            const auto inside = [&](const chain& group) -> hit
            {
                if (group.empty()) return {};
                if (const auto found = walk(group, ep, count)) return found;
                const auto left = ep - total_before(group[0]);      // numbering that runs through the whole show
                return left > 0 ? walk(tail(line, *place_in(line, group[0].entry->id)), left, count) : hit{};
            };
            const auto of_season = [&](int season) { chain out; for (const auto& c : line) if (c.season == season) out.push_back(c); return out; };
            std::optional<chain> group;
            const auto arc = named ? arc_of(line, here) : chain{};
            const auto arc_size = static_cast<int>(arc.size());
            const auto in_arc = [&](const link& c) { return place_in(arc, c.entry->id).has_value(); };
            if (n.final)
            {
                for (const auto& c : line) if (c.entry->marks().final) { group = of_season(c.season); break; }
            }
            else if (named && want && !m->marks().season && arc_size > 1 && want <= arc_size && (want == 1 || std::none_of(line.begin(), line.end(), [&](const auto& c) { return c.season == want && !in_arc(c); })))
                group = tail(arc, static_cast<size_t>(want) - 1);
            else if (named && (!want || want == 1 || (want > last_season() && arc_size > 1)))
            {
                group = arc;
                if (arc_size < 2)
                {
                    group = chain{};
                    for (size_t i = here; i < line.size(); ++i) if (line[i].season == line[here].season) group->push_back(line[i]);
                }
            }
            else if (want)
            {
                group = of_season(want);
                const auto run = walk(line, ep, count);
                const auto longest = released(*line[0].entry);
                if (n.guessed)      // only a folder gave the season
                {
                    if (n.low == 1 && want > 1 && !group->empty())      // the folder starts at 1, so it counts its own season
                        if (const auto found = walk(*group, ep, count)) return finish(found->first, found->second);
                    if (run && (line[*place_in(line, run->first->id)].season == want || (longest >= 50 && run->first->id == line[0].entry->id))) return finish(run->first, run->second);
                    if (group->empty() || !inside(*group)) group.reset();
                }
                else if (n.absolute.value_or(0) > ep)
                {
                    const auto found = walk(line, *n.absolute, count);
                    if (found && (group->empty() || longest >= 50 || place_in(*group, found->first->id))) return finish(found->first, found->second);
                }
                if (group && group->empty())
                {
                    for (const auto& r : rows())      // AniList has the season but no link to it
                        if (r.title >= .9 && r.entry->marks().season == want && is_series(r.entry->format) && related(*m, *r.entry))
                        {
                            if (0 < ep && ep <= released(*r.entry)) return finish(r.entry, ep);
                            break;
                        }
                    if (want > 1 && longest >= 50) return ok(line[0].entry, {}, counted_differently(want), false);
                    if (top.title < .85 && words(norm(n.title)).size() == 1) return ok(nullptr);
                    return ok(line.back().entry, {}, "season " + std::to_string(want) + " is not on AniList yet, shown but not counted", false);
                }
            }
            if (!group && part)      // "Part 2" without a season: the season that has such a part
            {
                std::optional<int> having;
                for (size_t i = here; i < line.size() && !having; ++i) if (line[i].part == part) having = line[i].season;
                for (const auto& c : line) if (!having && c.part == part) having = c.season;
                if (having.value_or(0)) group = of_season(*having);
                else if (static_cast<size_t>(part) <= line.size()) { group = chain{line[static_cast<size_t>(part) - 1]}; part = 0; }      // "Part 2" used for the second season
            }
            if (group && !group->empty() && part)
            {
                std::optional<link> chosen;
                for (const auto& c : *group) if (!chosen && c.part == part) chosen = c;
                const auto first = *place_in(line, group->front().entry->id);
                const auto offset = static_cast<size_t>(part) - 1;
                if (!chosen && offset < group->size()) chosen = (*group)[offset];
                if (!chosen && first + offset < line.size()) chosen = line[first + offset];
                if (chosen)
                {
                    const auto before = total_before(*chosen), within = before - total_before(group->front());
                    const bool runs_on = n.low.value_or(0) > 1 && (n.low == within + 1 || n.low == before + 1);
                    for (const auto off : runs_on ? std::array{within, before, 0} : std::array{0, within, before})
                        if (0 < ep - off && ep - off <= released(*chosen->entry)) return finish(chosen->entry, ep - off);
                    return ok(chosen->entry, {}, "number is past the end, shown but not counted", false);
                }
            }
            const bool grouped = group && !group->empty();
            auto found = grouped ? inside(*group) : walk(line, ep, count);
            if (!found && part && !grouped) found = walk(tail(line, static_cast<size_t>(part) - 1), ep, count);
            if (found)
            {
                const bool clear = !fork.contains(found->first->id);
                return finish(found->first, found->second, clear ? "matched" : "two possible sequels, shown but not counted", clear);
            }
            if (ep == released(*m) && (!n.season || n.season == 1)) return finish(m, ep);
            // discs often keep counting into the extra episodes
            const auto& used = grouped ? *group : line;
            const auto last = used.back().entry;
            const auto left = ep - std::accumulate(used.begin(), used.end(), 0, [&](int sum, const auto& c) { return sum + count(*c.entry); });
            ids extras;
            for (const auto& e : edges(*last, {"SEQUEL", "SIDE_STORY", "OTHER", "SPIN_OFF"})) if (is_extra(e.format)) extras.push_back(e.id);
            entries more;
            for (const auto& x : src.by_id(extras))
                if ((released(*x) >= left && length_fit(n.minutes, x->duration) >= (n.minutes ? 0 : -1) && popularity(*x) > 2) || x->numbered().contains(ep)) more.push_back(x);
            for (const auto& x : more)
                if (const auto& known = x->numbered(); known.contains(ep))
                    return finish(x, x->episodes == static_cast<int>(known.size()) ? static_cast<int>(std::distance(known.begin(), known.find(ep))) + 1 : left <= released(*x) ? left : 1, "continues into the extras");
            if (!more.empty() && left <= 3)
            {
                std::stable_sort(more.begin(), more.end(), [&](const auto& a, const auto& b)
                {
                    const auto key = [&](const anime& x) { return std::pair{-length_fit(n.minutes, x.duration), -popularity(x)}; };
                    return key(*a) < key(*b);
                });
                return finish(more[0], left, "continues into the extras");
            }
            return ok(last, {}, "number is past the end, shown but not counted", false);
        }

        // OVAs, specials, episode 0 and half episodes: compare with the extras that belong to the right season.
        anime_result& matcher::special()
        {
            const auto& t0 = top;
            const auto folder_season = fs.empty() ? 0 : fs[0].season.value_or(0);
            const auto nonzero = [](std::optional<int> value) { return value.value_or(0) ? *value : 1; };
            const auto& marker = RX(R"(\b(?:ova|oad|oav|specials?|sp|recap)\b)", true);
            const auto base = norm(marker.replace(n.title, ""));
            // "Show OVA 2" without a subtitle means the entry that is called just that, when there is one.
            if (!n.half && n.episode != 0 && n.season.value_or(0) <= 1 && folder_season <= 1 && norm(marker.replace(n.subtitle, "")).empty())
                for (const auto& r : rows())
                {
                    const auto& x = *r.entry;
                    const auto called = [&](const std::string& name) { return marker.test(name) && norm(marker.replace(name, "")) == base; };
                    if (is_extra(x.format) && (called(x.romaji) || called(x.english)) && nonzero(n.episode) <= released(x) && length_fit(n.minutes, x.duration) >= 0)
                        return ok(r.entry, nonzero(n.episode), "extra");
                }
            if (!n.half && n.episode != 0 && n.season.value_or(0) <= 1 && folder_season <= 1 && t0.title >= .93 && (is_extra(t0.entry->format) || !edges(*t0.entry, {"PARENT"}).empty())
                && nonzero(n.episode) <= released(*t0.entry)) return ok(t0.entry, nonzero(n.episode), "extra");      // the file names the extra itself
            anime_ref m;
            for (const auto& r : rows()) if (!m && is_series(r.entry->format) && r.title >= .7 && edges(*r.entry, {"PARENT"}).empty()) m = r.entry;
            if (!m)      // only extras came back: go to the show they belong to
            {
                for (const auto& x : edges(*t0.entry, {"PARENT", "PREQUEL", "SEQUEL"}))
                    if (x.format == "TV")
                    {
                        if (const auto up = src.by_id({x.id}); !up.empty()) m = up[0];
                        break;
                    }
                if (!m) m = t0.entry;
            }
            if (!n.season)      // "Index III Specials"
                if (const auto late = RX(R"( (ii|iii|iv|vi|[2-9])$)").search(norm(RX(R"(\b(?:ova|oad|oav|specials?|sp)\b.*)", true).replace(n.title, ""))))
                {
                    const auto season = roman(late[1]) ? roman(late[1]) : number(late[1]);
                    if (std::any_of(rows().begin(), rows().end(), [&](const auto& r) { return r.entry->marks().season == season; })) n.season = season;
                }
            auto parent = m;
            auto season = n.season.value_or(0) ? *n.season : folder_season;
            const auto ep = n.episode;
            const bool odd = n.half || ep == 0;
            chain line{{m, 1, 1}};
            auto local = ep;
            const auto part = n.part.value_or(0);
            const std::function<int(const anime&)> plain_count = [](const anime& x) { return released(x); };
            if (is_series(m->format) && (season || ep))
            {
                line = chain_of(m).first;
                std::vector<double> fit;
                for (const auto& c : line) fit.push_back(title_score({{norm(n.title), 1}}, *c.entry).score);
                const auto at = *place_in(line, m->id);
                double others = 0;
                for (size_t i = 0; i < fit.size(); ++i) if (i != at) others = std::max(others, fit[i]);
                if (season <= 1 && at && fit[at] >= .9 && fit[at] > others + .03) season = line[at].season;
                chain group;
                for (const auto& c : line) if (!season || (c.season == season && (!part || c.part == part))) group.push_back(c);
                if (group.empty() && part)
                    for (size_t i = 0; i < line.size(); ++i)
                        if (line[i].season == season)
                        {
                            if (const auto place = i + static_cast<size_t>(part) - 1; place < line.size()) group = {line[place]};
                            break;
                        }
                if (!group.empty())
                {
                    parent = group[0].entry;
                    if (n.half)      // the half episode sits inside one cour
                    {
                        auto found = walk(group, ep.value_or(0), plain_count);
                        if (!found) found = walk(line, ep.value_or(0), plain_count);
                        if (found) { parent = found->first; local = found->second; }
                    }
                }
            }
            std::set<double> values;
            if (n.half) values = {ep.value_or(0) + .5, local.value_or(0) + .5};
            else if (ep == 0) values = {0.};
            const auto shared = [&](const std::set<double>& known) -> std::optional<int>      // the place of this number among the entry's own
            {
                int place = 1;
                for (const auto x : known) { if (values.contains(x)) return place; ++place; }
                return {};
            };
            const auto own_number = [&](const anime& x) -> std::optional<int>
            {
                if (x.episodes == 1) return 1;
                const auto place = shared(x.numbered());
                return place && x.episodes == static_cast<int>(x.numbered().size()) ? place : std::nullopt;
            };
            for (const auto& r : rows())      // the search already brought the entry that carries this number
                if (shared(r.entry->numbered()) && r.title >= .85 && length_fit(n.minutes, r.entry->duration) >= 0 && r.entry->format != "TV" && r.entry->format != "MOVIE") return ok(r.entry, own_number(*r.entry), "extra");

            const auto extra_format = [](const std::string& f) { return is_extra(f) || f == "ONA" || f == "TV_SHORT" || f == "MOVIE"; };
            ids near_ids;
            for (const auto& x : edges(*parent, {"SIDE_STORY", "SPIN_OFF", "SEQUEL", "PREQUEL", "OTHER", "SUMMARY", "PARENT", "ALTERNATIVE"})) if (extra_format(x.format)) near_ids.push_back(x.id);
            entries extras;
            const auto put = [&](const anime_ref& x) { if (x->id != parent->id && std::none_of(extras.begin(), extras.end(), [&](const auto& y) { return y->id == x->id; })) extras.push_back(x); };
            if (!near_ids.empty()) for (const auto& x : src.by_id(near_ids)) put(x);
            for (const auto& r : rows()) if (extra_format(r.entry->format) && r.title >= .6) put(r.entry);
            ids recaps;
            for (const auto& x : edges(*parent, {"SUMMARY"})) recaps.push_back(x.id);
            const bool says_recap = RX(R"((?i)recap|summary|compilation|soushuuhen|digest)").test(n.title + " " + n.subtitle);
            const auto sub = marker.replace(n.subtitle, "");
            const auto text = norm(n.title + " " + sub);
            std::vector<std::string> said;
            for (auto& w : words(norm(sub))) if (length(w) > 2) said.push_back(std::move(w));
            struct candidate { double score; int sure; double size; anime_ref entry; };
            std::vector<candidate> out;
            for (const auto& x : extras)
            {
                const auto count = x->episodes.value_or(0);
                const auto d = length_fit(n.minutes, x->duration);
                double s = d >= 0 ? 12 * d : 14 * d;
                int sure = 0;
                s += has(near_ids, x->id) ? 10 : season > 1 ? -10 : 0;
                double ts = 0, tb = 0;
                std::vector<std::string> names;
                for (const auto& v : x->titles())
                {
                    ts = std::max(ts, compare(text, v.text).score);
                    tb = std::max(tb, compare(base, v.text).score);
                    for (auto& w : words(v.text)) names.push_back(std::move(w));
                }
                s += 22 * std::max(ts, .9 * tb);
                const auto shown = std::count_if(said.begin(), said.end(), [&](const auto& w) { return std::any_of(names.begin(), names.end(), [&](const auto& z) { return alikeness(w, z) >= .8; }); });
                const double share = said.empty() ? 0 : static_cast<double>(shown) / static_cast<double>(said.size());
                s += 26 * share;
                sure += share >= .6 || (ts >= .93 && !odd);
                const auto& known = x->numbered();
                if (shared(known)) { s += 30; ++sure; }
                else if (!values.empty() && !known.empty() && count == 1 && n.kind != "ova") s -= 10;      // it is known by another number
                if (n.kind == "ova" && x->format == "OVA") s += 5;
                if (n.kind == "special" && !odd && x->format == "SPECIAL") s += 3;
                if (x->format == "MOVIE") s -= 8;
                if (ep.value_or(0) && !n.half) s += count && *ep <= count ? 4 : count > 1 ? -8 : -2;
                if (const auto a = year_of(*x).value_or(0), b = year_of(*parent).value_or(0); season && a && b) s += a - b == 0 || a - b == 1 ? 4 : a < b ? -3 : -2 * std::min(3, a - b - 1);      // extras come out with or just after their season
                if (has(recaps, x->id)) s += says_recap ? 12 : -6;      // AniList says which extras only retell the season
                s += std::min(4., popularity(*x));
                out.push_back({s, sure, d, x});
            }
            std::stable_sort(out.begin(), out.end(), [](const auto& a, const auto& b) { return a.score > b.score; });
            const bool parent_top = top.title >= .7;
            if (ep == 0 && !(!out.empty() && out[0].sure && out[0].entry->numbered().contains(0) && out[0].size >= 0) && src.zero(line, parent))
            {
                ok(parent, 0, "episode 0 is part of this season");
                result.watch = true;
                result.progress = 1;
                return result;
            }
            const std::string kind = ep == 0 ? "episode 0" : n.half ? "half episode" : "special";
            const auto show = [&](const std::string& why) -> anime_result& { return parent_top ? ok(parent, {}, why + ", shown but not counted", false) : done(why, 0, parent->id); };
            if (out.empty()) return show(kind + " without its own entry");
            const auto& first = out[0];
            const auto lead = first.score - (out.size() > 1 ? out[1].score : 0);
            if (first.score < 34 || (lead < 3 && !first.sure)) return show(kind + ", no clear entry");
            const auto single = std::count_if(out.begin(), out.end(), [](const auto& o) { return o.size > 0 && o.entry->episodes == 1; });
            if (odd && !first.sure && !(n.kind == "ova" && first.size > 0 && single == 1)) return show(kind + " without its own entry");
            const auto count = first.entry->episodes.value_or(0);
            auto e = own_number(*first.entry);
            if (!e && ep.value_or(0) && !n.half && *ep <= count) e = ep;
            return ok(first.entry, e, "extra");
        }
    }

    bool related(const anime& a, const anime& b)
    {
        if (linked(a, b)) return true;
        const auto x = words(norm(a.romaji)), y = words(norm(b.romaji));
        const auto k = std::min({x.size(), y.size(), size_t{3}});
        if (!k || !std::equal(x.begin(), x.begin() + static_cast<ptrdiff_t>(k), y.begin())) return false;
        size_t letters = 0;
        for (size_t i = 0; i < k; ++i) letters += length(x[i]);
        return letters >= 6;
    }

    anime_result match_anime(std::string file, const std::vector<std::string>& folders, double minutes, web& net, title_list& list, const anime_options& options)
    {
        matcher work(net, list, options);
        auto result = work.run(std::move(file), folders, minutes);
        result.requests = work.requests();
        return result;
    }

    anime_result place_anime(const anime_ref& entry, std::string file, const std::vector<std::string>& folders, double minutes, int offset, web& net, title_list& list, const anime_options& options)
    {
        matcher work(net, list, options);
        auto result = work.place(entry, std::move(file), folders, minutes, offset);
        result.requests = work.requests();
        return result;
    }
}
