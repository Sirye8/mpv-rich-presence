// SPDX-License-Identifier: AGPL-3.0-or-later
#include "mpv_rich_presence/recognition/music_match.hpp"
#include "mpv_rich_presence/recognition/film_match.hpp"
#include "mpv_rich_presence/recognition/name.hpp"
#include "mpv_rich_presence/recognition/pattern.hpp"

#include <algorithm>
#include <array>
#include <cmath>
#include <map>
#include <set>
#include <unordered_map>

namespace mpvrp::recognition
{
    namespace
    {
        using texts = std::vector<std::string>;
        const nlohmann::json nothing = nlohmann::json::array();

        const nlohmann::json& list_in(const nlohmann::json&&, const char*) = delete;      // the list lives inside the object
        const nlohmann::json& list_in(const nlohmann::json& object, const char* name)
        {
            const auto at = object.is_object() ? object.find(name) : object.end();
            return at != object.end() && at->is_array() ? *at : nothing;
        }
        std::string text_in(const nlohmann::json& object, const char* name)
        {
            const auto at = object.is_object() ? object.find(name) : object.end();
            return at != object.end() && at->is_string() ? at->get<std::string>() : std::string{};
        }
        std::optional<double> seconds_of(const nlohmann::json& recording)
        {
            const auto at = recording.find("length");
            return at != recording.end() && at->is_number() && at->get<double>() ? std::optional(at->get<double>() / 1000) : std::nullopt;
        }

        const regex& dash() { return RX(R"(\s+[-–—]\s+)"); }
        texts letters(const std::string& text) { texts out; for (const auto& m : RX(R"([^\W_]+)").all(text)) out.push_back(m[0]); return out; }
        std::string first_artist(const std::string& text) { return trim(RX(R"([;,\x00]| & | x | feat\.? | ft\.? )").split(text)[0]); }

        // Artist and title from "Artist - Title".
        std::pair<std::string, std::string> split_name(const std::string& file)
        {
            const auto s = RX(R"(^(?:\d-\d{2}\s*[-.)]?\s+|\(?\d{1,3}\)?\s*[-.)]\s+|0\d\s+)(?=\S))").replace(tidy_song(file), "");      // a track number; "50 Cent" keeps its number
            const auto p = dash().split(s);
            return p.size() > 1 ? std::pair{p[0], join({p.begin() + 1, p.end()}, " - ")} : std::pair{std::string{}, s};
        }

        std::string lucene(const char* field, const std::string& text, bool fuzzy, std::string_view with = " ")
        {
            auto w = letters(text);
            if (w.empty()) return {};
            for (auto& x : w) if (fuzzy && x.size() > 3 && is_ascii(x)) x += "~";
            return std::string(field) + ":(" + join(w, with) + ")";
        }

        // A song has dozens of recordings with the same names on them, so each pair is compared once.
        class comparer
        {
        public:
            double same(const std::string& a, const std::string& b)
            {
                return known(titles, a, b, [&] { return compare(plain(a), plain(b)).score; });
            }
            // "Sawano Hiroyuki" is also "Hiroyuki Sawano".
            double same_person(const std::string& a, const std::string& b)
            {
                const auto sorted = [this](const std::string& text) { auto w = words(plain(text)); std::sort(w.begin(), w.end()); return join(w); };
                return known(people, a, b, [&] { return std::max(same(a, b), compare(sorted(a), sorted(b)).score); });
            }
        private:
            using memory = std::unordered_map<std::string, double>;
            template <typename F> static double known(memory& in, const std::string& a, const std::string& b, const F& work)
            {
                auto key = a + '\n' + b;
                if (const auto at = in.find(key); at != in.end()) return at->second;
                const auto value = work();
                in.emplace(std::move(key), value);
                return value;
            }
            const std::string& plain(const std::string& text)
            {
                auto [at, added] = plains.try_emplace(text);
                if (added) at->second = norm(text);
                return at->second;
            }
            memory titles, people;
            std::unordered_map<std::string, std::string> plains;
        };
        class finder
        {
        public:
            finder(web& net, comparer& names, const std::string& file, song_tags tags, double seconds) : net(net), names(names), file(file), tags(std::move(tags)), seconds(seconds) {}
            song_result run();
        private:
            // The artist under any of its names: "Kenshi Yonezu" is listed as 米津玄師.
            texts artist_ids(const std::string& name)
            {
                const auto w = letters(name);
                if (w.empty()) return {};
                for (const auto& [tail, least] : {std::pair{"", .93}, std::pair{"~1", .86}})
                {
                    texts terms;
                    for (const auto& x : w) terms.push_back(x + (length(x) > 4 && is_ascii(x) ? tail : ""));
                    const auto t = join(terms, " AND ");
                    texts got;
                    const auto answer = net.music("artist", "artist:(" + t + ") OR alias:(" + t + ")", w.size() > 1 ? 8 : 25);
                    for (const auto& a : list_in(answer, "artists"))
                    {
                        double best = same_person(name, text_in(a, "name"));
                        for (const auto& z : list_in(a, "aliases")) best = std::max(best, same_person(name, text_in(z, "name")));
                        if (best >= least) got.push_back(text_in(a, "id"));
                    }
                    if (const size_t most = w.size() > 1 ? 5 : 15; got.size() > most) got.resize(most);
                    if (!got.empty()) return got;
                }
                return {};
            }

            // One way to read the file: which part is the title and which the artist.
            struct reading { std::string title, artist, first; texts names; double less; };
            song_candidate weigh(const nlohmann::json& recording, const reading& as, bool by_alias);
            song_result& refuse(const char* why) { result.why = why; result.matched = false; return result; }

            double same(const std::string& a, const std::string& b) { return names.same(a, b); }
            double same_person(const std::string& a, const std::string& b) { return names.same_person(a, b); }

            web& net;
            comparer& names;
            const std::string& file;
            song_tags tags;
            double seconds;
            song_result result;
        };

        // "よふかしのうた - Yofukashino Uta": one name in two scripts. The one to search for, then all of them.
        std::pair<std::string, texts> named(const std::string& t)
        {
            const auto half = RX(R"(\s+[-–—/~]\s+)").split(t);
            texts n{t};
            if (half.size() == 2 && is_ascii(half[0]) != is_ascii(half[1])) n.insert(n.end(), half.begin(), half.end());
            const bool scripts = n.size() > 1;
            if (half.size() == 2 && RX(R"((?i)\b(?:ver(?:sion)?|edit|mix)\b)").test(half[1])) n.push_back(half[0]);
            if (n.size() == 2) return {n[1], n};
            if (scripts) return {is_ascii(half[0]) ? half[1] : half[0], n};
            return {t, n};
        }

        song_candidate finder::weigh(const nlohmann::json& recording, const reading& as, bool by_alias)
        {
            const auto title = text_in(recording, "title"), artist = credited(recording);
            texts people{artist};
            for (const auto& z : RX(R"(\s*[×✕&,、]\s*|\s+\(prod[^)]*\))").split(artist)) if (!z.empty()) people.push_back(z);
            const auto& credit = list_in(recording, "artist-credit");
            for (const auto& c : credit) people.push_back(text_in(c, "name"));
            for (const auto& c : credit) if (c.contains("artist")) for (const auto& x : list_in(c["artist"], "aliases")) people.push_back(text_in(x, "name"));

            const auto t = norm(tidy_song(title));
            std::vector<std::pair<std::string, double>> titles{{t, 1.}, {norm(title), 1.}};
            for (const auto& z : RX(R"([(\[]([^)\]]{4,})[)\]])").all(title)) titles.emplace_back(norm(z[1]), .95);
            double st = 0;
            for (const auto& x : as.names) for (const auto& [y, weight] : titles) st = std::max(st, same(x, y) * weight);
            if (by_alias) st = std::max(st, .95);      // all the words are in its title or in another name of it, and the artist is certain
            std::optional<double> sa;
            if (!as.artist.empty())
            {
                sa = 0;
                for (const auto& z : {as.artist, as.first, RX(R"(^\d{2} )").replace(as.artist, "")}) for (const auto& name : people) sa = std::max(*sa, same_person(z, name));
            }
            if (by_alias) sa = 1;
            const auto size = seconds_of(recording);
            if (.4 < st && st < .8 && sa && *sa >= .95 && seconds && size && std::abs(*size - seconds) <= 3 && alikeness(without_spaces(norm(as.title)), without_spaces(t)) >= .75) st = .8;      // "agan" by YUI, to the second as long as "again"

            song_candidate out;
            auto& e = out.points;
            e.set("title", 50 * st);
            e.set("artist", sa ? 25 * *sa : 6);
            if (seconds && size)
            {
                const double d = std::abs(*size - seconds), full = std::min(3 + .004 * seconds, 6.), zero = full + 6 + .04 * seconds;
                e.set("length", d <= full ? 16 : d <= zero ? 16 * (zero - d) / (zero - full) : std::max(-14., -14 * (d - zero) / (zero * 1.5)));
            }
            const auto& releases = list_in(recording, "releases");
            if (!tags.album.empty() && !releases.empty())
            {
                double best = 0;
                for (const auto& x : releases) best = std::max(best, same(tidy_song(tags.album), tidy_song(text_in(x, "title"))));
                e.set("album", 9 * best);
            }
            const auto mine = file + as.title;
            if (RX(R"((?i)\b(?:live|karaoke|instrumental|cover|remix|rehearsals?|outtakes?|rough mix)\b)").test(title + " " + text_in(recording, "disambiguation")) && !RX(R"((?i)\b(?:live|karaoke|instrumental|cover|remix)\b)").test(mine)) e.set("version", -10);
            const auto& version = RX(R"((?i)\b(?:ver(?:sion)?|demo|acoustic|tv size|edit|mix)\b)");
            if (version.test(title) && !version.test(mine)) e.add("version", -5);
            if (!as.artist.empty() && sa.value_or(0) && same(as.first, artist) < .6 && same(as.artist, artist) < .6) e.set("others", -4);      // only one of several names
            e.set("known", std::min(5., static_cast<double>(releases.size()) * .5));
            out.score = e.sum() - as.less;
            out.title_score = st;
            out.artist_score = sa;
            out.id = text_in(recording, "id");
            out.title = title;
            out.artist = artist;
            out.releases = releases.size();
            out.details = recording;
            return out;
        }

        song_result finder::run()
        {
            auto title = tags.title, artist = tags.artist;
            bool swapped = false;      // "Again - YUI": a file name can give the title first
            if (title.empty())
            {
                const auto [by, name] = split_name(file);
                title = name;
                swapped = !by.empty() && artist.empty() && dash().split(tidy_song(file)).size() <= 3;
                if (artist.empty()) artist = by;
            }
            else title = tidy_song(title);
            if (RX(R"([A-Za-z]{2}[A-Za-z0-9]{3}\d{7})").full(tags.isrc))
            {
                const auto answer = net.music("recording", "isrc:" + tags.isrc, 20);
                ++result.requests;
                const nlohmann::json* best = nullptr;
                const auto off = [&](const nlohmann::json& r) { return std::abs(seconds_of(r).value_or(0) - seconds); };
                for (const auto& r : list_in(answer, "recordings"))
                    if (same(title, text_in(r, "title")) > .5 || !seconds || (seconds_of(r) && off(r) < 4))
                        if (!best || off(r) < off(*best)) best = &r;
                if (best)
                {
                    result.hit = {100, 1, 1., text_in(*best, "id"), text_in(*best, "title"), credited(*best), {}, 0, *best};
                    result.matched = true;
                    result.why = "isrc";
                    return result;
                }
            }
            if (length(norm(title)) < (artist.empty() ? 2u : 1u)) return refuse("no name");
            std::vector<reading> orders;
            texts parts;
            if (swapped) parts = dash().split(artist + " - " + title);
            const auto mine = named(title);
            title = mine.first;
            const auto first = first_artist(artist);
            orders.push_back({title, artist, first, mine.second, 0});
            if (swapped)      // the artist is the last part
            {
                const auto other = named(join({parts.begin(), parts.end() - 1}, " - "));
                orders.push_back({other.first, parts.back(), first_artist(parts.back()), other.second, 2});
            }
            const auto low = static_cast<long long>(std::max(0., seconds - 6) * 1000), high = static_cast<long long>((seconds + 6) * 1000);
            const auto span = seconds ? "dur:[" + std::to_string(low) + " TO " + std::to_string(high) + "]" : "";      // a song can have hundreds of recordings: those of this length first
            auto& rows = result.rows;
            enum step { written, alias, misspelled, other_alias };      // as written, then as another name of the song by the same artist, then with misspellings
            for (const auto how : {written, alias, misspelled, other_alias})
            {
                if (how == other_alias)
                {
                    if (!swapped) break;
                    if (!rows.empty() && rows[0].score >= (rows[0].title_score >= .95 && rows[0].artist_score.value_or(0) >= .95 ? 56 : 72) && rows[0].title_score >= .75 && rows[0].artist_score.value_or(0) >= .6) break;
                }
                const bool by_alias = how == alias || how == other_alias;
                const auto& as = orders[how == other_alias ? 1 : 0];
                std::string q;
                if (by_alias)
                {
                    if (first.empty()) continue;
                    const auto who = artist_ids(as.first);
                    ++result.requests;
                    const auto all = letters(as.title);
                    texts w;
                    for (const auto& x : all) if (length(x) > 2 || !is_ascii(x)) w.push_back(x);
                    if (w.empty()) w = all;
                    if (who.empty() || w.empty()) continue;
                    for (auto& x : w) if (length(x) > 4 && is_ascii(x)) x += "~1";
                    const auto terms = join(w, " AND ");
                    q = "arid:(" + join(who, " OR ") + ") AND (recording:(" + terms + ") OR alias:(" + terms + "))";
                }
                else
                {
                    const bool fuzzy = how == misspelled;
                    texts terms;
                    for (const auto& x : {lucene("recording", title, fuzzy), lucene("artist", first, fuzzy)}) if (!x.empty()) terms.push_back(x);
                    q = join(terms, " AND ");
                    if (swapped && !letters(orders[1].first).empty() && !letters(orders[1].title).empty())
                        q = "(" + q + ") OR (" + lucene("recording", orders[1].title, fuzzy) + " AND " + lucene("artist", orders[1].first, fuzzy, " AND ") + ")";
                }
                if (!span.empty()) q = "(" + q + ") OR ((" + q + ") AND " + span + ")^4";
                const auto answer = net.music("recording", q, 50);
                ++result.requests;
                for (const auto& r : list_in(answer, "recordings")) for (const auto& o : orders) rows.push_back(weigh(r, o, by_alias));
                std::stable_sort(rows.begin(), rows.end(), [](const auto& a, const auto& b) { return a.score > b.score; });
                if (!rows.empty())
                    if (const auto& b = rows[0]; b.title_score > .9 && b.artist_score.value_or(0) > .8 && b.score >= 72 && b.points.get("length") >= 0 && !b.points.get("version") && !b.points.get("others")) break;
            }
            if (rows.empty()) return refuse("nothing found");
            result.hit = rows[0];
            const auto& b = rows[0];
            const double by = b.artist_score.value_or(0);
            if (b.title_score < .75 || (!artist.empty() && by < (b.title_score >= .95 && b.points.get("length") >= 12 ? .5 : .6))
                || b.score < (!artist.empty() && b.title_score >= .95 && by >= .95 ? 56 : !artist.empty() ? 72 : 66)) return refuse("best guess too weak");
            if (artist.empty())      // no artist given: the one whose recording of this length is on by far the most releases
            {
                std::set<std::string> close;
                for (const auto& x : rows) if (x.score > b.score - 4) close.insert(norm(x.artist));
                if (close.size() > 1)
                {
                    std::map<std::string, const song_candidate*> each;
                    for (const auto& x : rows) each[x.id] = &x;
                    std::map<std::string, size_t> shares;
                    for (const auto& [id, x] : each) if (x->title_score >= .95 && x->points.get("length") > 8) shares[norm(x->artist)] += x->releases;
                    std::vector<std::pair<size_t, std::string>> order;
                    for (const auto& [name, count] : shares) order.emplace_back(count, name);
                    std::sort(order.rbegin(), order.rend());
                    if (order.size() < 2 || order[0].first < std::max<size_t>(6, 3 * order[1].first)) return refuse("several artists have this song");
                    result.hit = *std::find_if(rows.begin(), rows.end(), [&](const auto& x) { return norm(x.artist) == order[0].second && x.points.get("length") > 8; });
                }
            }
            result.matched = true;
            result.why = "matched";
            return result;
        }
    }

    std::string credited(const nlohmann::json& recording)
    {
        std::string out;
        for (const auto& a : list_in(recording, "artist-credit")) out += text_in(a, "name") + text_in(a, "joinphrase");
        return out;
    }

    std::string tidy_song(const std::string& text)
    {
        auto s = RX(R"(\.(?:flac|mp3|m4a|m4b|opus|ogg|oga|wav|aac|wma|alac|ape|wv|aiff?|mka|mpc|tta|dsf|dff|ac3|dts|webm|mp4|mkv|m4v|mov|avi)$)", true).replace(text, "");
        std::replace(s.begin(), s.end(), '_', ' ');
        const auto& noise = RX(R"~((?i)\s*[\[(](?:(?:official|music|lyrics?|audio|video|visuali[sz]er|hd|hq|4k|mv|m/v|full|explicit|clean|high quality|\s|-)+|(?:\d{4} )?remaster(?:ed)?(?: \d{4})?|bonus track|(?:feat|ft|with)\.? [^)\]]*|from [^)\]]*|prod(?:uced)?\.? by [^)\]]*)[\])]|\s+-\s+(?:\d{4}\s+)?remaster(?:ed)?(?:\s+\d{4})?(?=\s*$|\s+-\s)|\s+-\s+(?:19|20)\d\d\s+(?!live|remix)\w{4,}\s*$|\s+(?:feat|ft)\.? .*$|\s+(?:prod(?:uced)?\.? by|from the (?:original )?(?:series|film|movie|motion picture|soundtrack|anime)) .*$|\s*[\[(]\w{11}[\])]$)~");
        s = noise.replace(noise.replace(s, ""), "");
        return strip(RX(R"(\s+)").replace(s, " "), " -");
    }

    // As written first. Only when that finds nothing: glued words apart, then split words joined.
    song_result match_song(const std::string& file, const song_tags& tags, double seconds, web& net, title_list& list)
    {
        comparer names;
        auto r = finder(net, names, file, tags, seconds).run();
        if (r.matched || (r.why != "nothing found" && r.why != "best guess too weak")) return r;
        auto title = tags.title, artist = tags.artist;
        if (title.empty())
        {
            const auto [by, name] = split_name(file);
            title = name;
            if (artist.empty()) artist = by;
        }
        spacing cut(list);
        const auto apart = [&](const std::string& s) { const auto open = split_capitals(s), out = cut.spaced(open); return out.empty() ? open : out; };
        std::vector<std::pair<std::string, std::string>> tries{{apart(title), apart(artist)}};
        const auto whole = cut.joined(title), by = cut.joined(artist);
        if (!whole.empty()) tries.emplace_back(whole, artist);
        if (!by.empty())
        {
            const auto w = words(artist);
            if (!whole.empty() || std::any_of(w.begin(), w.end(), [](const auto& x) { return length(x) < 4; })) tries.emplace_back(whole.empty() ? title : whole, by);
        }
        for (const auto& [t, a] : tries)
        {
            if (t == title && a == artist) continue;
            auto changed = tags;
            changed.title = t;
            changed.artist = a;
            auto g = finder(net, names, file, changed, seconds).run();
            r.requests += g.requests;
            if (g.matched) { g.requests = r.requests; return g; }
        }
        return r;
    }
}
