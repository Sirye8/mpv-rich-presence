// SPDX-License-Identifier: AGPL-3.0-or-later
#include "mpv_rich_presence/recognition/name.hpp"
#include "mpv_rich_presence/recognition/text.hpp"
#include "mpv_rich_presence/recognition/pattern.hpp"

#include <algorithm>
#include <array>

namespace mpvrp::recognition
{
    namespace
    {
        const std::string tech = R"~((?:\d{3,4}[pi]|4k|uhd|web(?:-?(?:dl|rip))?|b(?:lu-?ray|d(?:rip|remux|mv)?)|dvd(?:rip)?|hdtv|hdr\d*|remux|x26[45]|h\.? ?26[45]|hevc|avc|av1|10-?bit|8-?bit|hi10p?|aac\S*|flac\S*|e?ac-?3|ddp?\d?|dts\S*|truehd|atmos|opus|dual[ -]?audio|multi[ -]?subs?|uncensored|uncut|amzn|nf|cr|dsnp|repack|proper|complete|batch|xvid|divx|dv|hdrip|vostfr|sub(?:bed)?|dub(?:bed)?|raws?|mp4|mkv))~";
        const std::string ordinal = R"~((?:(\d{1,2})(?:st|nd|rd|th)|(first|second|third|fourth|fifth|sixth)))~";

        const regex& tech_rx() { static const regex r(R"((?<![^\W_]))" + tech + R"((?![^\W_]))", true); return r; }
        const regex& weak() { return RX(R"((?:uncut|complete|proper|raws?|sub|dub|cr|nf|dv|bd|web|batch|hdr|av1|dvd|multi))", true); }
        const regex& extra_rx()
        {
            return RX(R"~((?<![a-z])(?:nc ?(?:op|ed)\d*[a-z]?|creditless|clean (?:op|ed|opening|ending)|(?:op|ed) ?\d+[a-z]?(?=$| *[-(])|(?:opening|ending) ?\d*(?=$| *[-(\d])|preview(?=$|\W*(?:$|\d|[-(\[]| - ))|pv ?\d*(?=$| )|cm ?\d+|menu ?\d*$|(?:sample|trailer|teaser)(?=\W*(?:$|\d|[-(\[]))|commentary(?=\W*(?:$|\d|[-(\[]))(?! - \d)|making of|openings? & endings?)(?![a-z]))~", true);
        }

        std::string before(const std::string& s, const match& m, size_t group = 0) { return s.substr(0, m.start(group)); }
        std::string after(const std::string& s, const match& m, size_t group = 0) { return s.substr(m.end(group)); }
        std::string without(const std::string& s, const match& m) { return before(s, m) + " " + after(s, m); }

        void replace_first(std::string& s, const std::string& what, const std::string& with)
        {
            if (const auto at = s.find(what); at != std::string::npos) s.replace(at, what.size(), with);
        }

        int word_number(const std::string& word)
        {
            constexpr std::array names{"first", "second", "third", "fourth", "fifth", "sixth"};
            return static_cast<int>(std::find(names.begin(), names.end(), lower(word)) - names.begin()) + 1;
        }

        // Only release tags, no ordinary word.
        bool is_tech(const std::string& text)
        {
            if (!tech_rx().test(text)) return false;
            for (const auto& word : RX(R"([\W_]+)").split(tech_rx().replace(text, " ")))
                if (RX(R"([^\W\d_]{2,})").full(word)) return false;
            return true;
        }
    }

    std::string trim(std::string_view text)
    {
        const auto parts = RX(R"(^\s*(.*?)\s*$)").search(text);
        return parts ? parts[1] : std::string(text);
    }

    int number(std::string_view digits)
    {
        long long value = 0;
        for (const auto c : wide(nfkc(digits)))
            if (is_digit(c)) value = std::min(value * 10 + (c < 0x80 ? c - '0' : (c & 0xF) % 10), 99999999LL);
        return static_cast<int>(value);
    }

    int roman(std::string_view text)
    {
        if (text == "ii") return 2;
        if (text == "iii") return 3;
        if (text == "iv") return 4;
        if (text == "v") return 5;
        return text == "vi" ? 6 : 0;
    }

    std::string tidy(std::string_view text) { return strip(RX(R"(\s+)").replace(text, " "), " -–—_.,~+"); }
    std::string without_extension(std::string_view file) { return RX(R"(\.\w{2,4}$)").replace(file, ""); }
    bool technical(std::string_view text) { return tech_rx().test(text); }

    bool generic_name(std::string_view text)
    {
        return RX(R"(^(?:season ?\d*|s\d+|part ?\d*|extras?|bonus|specials?|ovas?|nc|downloads?|videos?|movies?|anime|tv(?: shows?)?|shows|series|samples?|media|films?|episodes?|new folder|untitled|watched|plan(?:ned)? to watch|on hold|completed|torrents?|disc ?\d*|cd ?\d*|vol(?:ume)? ?\d*|subs?|captures?|camera(?: roll)?|dcim|desktop|documents|recordings?|clips|my videos|home videos|obs|bdmv|stream|video_ts|certificate|\d*)$)", true).test(text);
    }

    season_words take_season(std::string s)
    {
        season_words out;
        out.final = RX(R"(\b(?:the )?final (?:season|part|chapters?)\b)", true).test(s);
        static const regex ordinal_part(R"(\b)" + ordinal + R"( (?:cour|part)\b)", true);
        if (const auto m = ordinal_part.search(s))
        {
            out.part = m.has(1) ? number(m[1]) : word_number(m[2]);
            s = without(s, m);
        }
        if (const auto m = RX(R"(\b(II|III|IV|VI|[2-9])(?=\s*[:：]))").search(s); m && length(before(s, m)) > 3)
        {
            const auto value = roman(lower(m[1]));
            out.season = value ? value : number(m[1]);
            s = before(s, m) + after(s, m);
        }
        static const regex ordinal_season(R"(\b)" + ordinal + R"( season\b)", true);
        for (const auto* rx : {&ordinal_season, &RX(R"(\b(?:season|saison|staffel|series) ?0*(\d{1,2})()\b)", true), &RX(R"(\bs0*(\d{1,2})()\b(?!:))", true)})
        {
            if (out.season.value_or(0)) break;
            if (const auto m = rx->search(s))
            {
                out.season = !m[1].empty() ? number(m[1]) : word_number(m[2]);
                s = without(s, m);
                break;
            }
        }
        if (!out.part.value_or(0))
            if (const auto m = RX(R"([(\s,:-]+(?:part|cour|p)\.? ?0*(\d|iii|ii|(?<=[t ])i)\b\)?)", true).search(s))
            {
                out.part = all_digits(m[1]) ? number(m[1]) : std::max(1, roman(lower(m[1])));
                s = without(s, m);
            }
        out.title = tidy(RX(R"(\(\s*\))").replace(s, ""));
        return out;
    }

    file_name read_name(std::string_view stem, bool is_file, bool extras)
    {
        file_name n;
        auto s = RX("【").replace(nfc(safe_text(stem)), "[");
        s = RX("】").replace(s, "]");
        const auto count = [](const std::string& text, char c) { return std::count(text.begin(), text.end(), c); };
        s = RX(R"(^\W*(?:www\.[\w.-]+|[\w-]+\.(?:com|net|org|to|me|tv|io))\W*\s-\s+)", true).replace(s, "");      // "www.site.com - Show"
        s = RX(R"((?<=[^\W\d_]{5})(season)(?=\d{1,2}(?!\w)))", true).replace(s, R"( \1 )");                        // "scissorsevenseason4"
        if (is_file) s = RX(R"(\.(?:mkv|mk3d|mp4|avi|mov|webm|m4v|ts|m2ts|mts|wmv|flv|f4v|mpe?g|ogm|ogv|m2v|rmvb|rm|divx|vob|3gp|3g2|asf)$)", true).replace(s, "");
        n.raw = count(s, ' ') < 2 && count(s, '.') >= 2 ? "" : s;
        if (const auto& crc = RX(R"([\[(][0-9A-F]{8}[\])])"); crc.test(s)) { n.fansub = true; s = crc.replace(s, " "); }
        if (is_file)
        {
            if (const auto m = RX(R"((?<=\d\s)([1-4])[_/](\d)(?=\s|$))").search(s); m && number(m[1]) <= number(m[2]) && number(m[2]) <= 4)      // "Episode 30 1_2": one of two halves
            {
                n.split = number(m[2]);
                s = without(s, m);
            }
            if (!n.split)
                if (const auto m = RX(R"((?i)(?:\bepisode |\bep ?|\bs\d+e|\be|- )\d+\b.*[^\W\d].*\s([12])[_/⁄]2\s*$)").search(s))      // "Episode 13 Re-connection 1_2"
                {
                    n.split = 2;
                    s = before(s, m, 1);
                }
            if (!n.split && RX(R"(\b(?:episode|ep)\b)", true).test(s))
                if (const auto m = RX(R"((?<=\d)\s*\((\d)-(\d)\)|(?<=\d)\s+part\s*([12])\s*$)", true).search(s);
                    m && (m.has(3) || (number(m[1]) <= number(m[2]) && number(m[2]) <= 4 && number(m[2]) > 1)))
                {
                    n.split = m.has(3) ? 2 : number(m[2]);
                    s = without(s, m);
                }
        }
        if (RX(R"(\s*\[([^\]]+)\])").prefix(s)) n.fansub = true;
        std::replace(s.begin(), s.end(), '_', ' ');
        s = RX(R"((?<=[A-Za-z]{4})(?=(?:(?:Final)?Season ?\d*|Part ?(?:\d|I{1,3}))(?:\W|$)))").replace(s, " ");      // "SpyFamilySeason2"
        if (is_file)
        {
            if (const auto m = RX(R"(\s*((?:19[3-9]|20[0-3])\d) - (?=\S))").prefix(s);      // "1972 - The Godfather"
                m && RX(R"([^\W\d]{2})").test(tech_rx().replace(after(s, m), "")) && !RX(R"((?i)\s*(?:s\d+ ?e\d|e(?:p(?:isode)?)? ?\d))").prefix(after(s, m)))
            {
                n.year = number(m[1]);
                s = after(s, m);
            }
            if (const auto m = RX(R"(\(\s*(TV|ONA|OVA|OAD|Movie|Special)\s*\))", true).search(s))
            {
                n.format = upper(m[1]);
                if (n.format == "OAD") n.format = "OVA";
            }
            if (const auto m = RX(R"(\s*(?:\[[^\]]+\]\s*)?\((\d{1,3})\)\s+(?=[^\W\d]))").prefix(s)) s = after(s, m) + " - " + m[1];      // "(05) Show"
        }
        if (!count(s, ' ') && RX(R"([^\W\d]\w*\.(?:19|20)\d\d$)").test(s)) std::replace(s.begin(), s.end(), '.', ' ');
        s = RX(R"((?<=[\])])\s*-[A-Za-z0-9]+\s*$)").replace(s, "");      // "[x265]-GROUP"
        if (count(s, ' ') < 2 && count(s, '.') >= 2) { s = RX(R"(\.(?!\d(?!\d)))").replace(s, " "); n.scene = true; }
        if (n.scene) s = RX(R"(\.(?=[A-Za-z]{4}))").replace(s, " ");

        const auto& bracket = RX(R"(\[([^\]]*)\])");
        const auto& round = RX(R"(\([^)]*\))");
        std::vector<std::string> inner;
        for (const auto& m : bracket.all(s)) inner.push_back(m[1]);
        auto bare = tidy(bracket.replace(s, " "));
        const auto& numbered = RX(R"((?:EP?)?\d{1,3}(?:v\d)?(?: ?END)?)", true);
        const auto digits_of = [](const std::string& text) { return RX(R"(\D*(\d+).*)").replace(text, R"(\1)"); };
        if (is_file && inner.size() >= 2 && length(RX(R"([\W\d_])").replace(tech_rx().replace(round.replace(bare, ""), ""), "")) < 2
            && !RX(R"(\s*[^\W_]+\W?\s*\((?:19|20)\d\d\))").prefix(bracket.replace(s, " ")))      // [Group][Title][01][1080p]
        {
            std::vector<std::string> keep;
            for (size_t i = 1; i < inner.size(); ++i) if (!is_tech(inner[i])) keep.push_back(inner[i]);
            if (!keep.empty())
            {
                std::string title, episode;
                size_t at = keep.size();
                for (size_t i = 0; i < keep.size() && at == keep.size(); ++i) if (numbered.full(keep[i])) at = i;
                if (at < keep.size()) episode = keep[at];
                for (size_t i = 0; i < keep.size() && title.empty(); ++i) if (i != at) { title = keep[i]; break; }
                const auto& plain = RX(R"(\d{1,4}(?:v\d)?)");
                if (keep.size() == 2 && plain.full(keep[0]) && plain.full(keep[1])) { title = keep[0]; episode = keep[1]; }      // [Group][86][05]
                const auto rest = round.replace(bare, "");
                bare = title + (!episode.empty() ? " - " + digits_of(episode) : RX(R"(\d)").test(rest) ? " " + rest : "");
            }
        }
        // a bracket that belongs to the title, as in "[Oshi no Ko] - 01"
        if (tidy(round.replace(bare, "")).empty() || (inner.size() == 1 && RX(R"(\s*\[[^\]]+\]\s*-\s*\d{1,3}(?:v\d)?\s*(?:$|[-\[(]))").prefix(s) && !tech_rx().test(inner[0])))
            bare = tidy((inner.empty() ? "" : inner[0]) + " - " + bare);
        else if (is_file && !RX(R"((?:^|\s)-\s*\d|\bE?\d{1,3}\s*$|S\d+ ?E\d)").test(bare) && RX(R"([^\W\d])").test(bare))      // "[Group] Show [05][1080p]"
        {
            for (const auto& part : inner)
                if (numbered.full(part)) { bare += " - " + digits_of(part); break; }
        }
        if (is_file && !RX(R"(\((?:19|20)\d\d\))").test(bare))
            for (const auto& part : inner)
                if (RX(R"((?:19[3-9]|20[0-3])\d)").full(part)) { n.year = number(part); break; }
        s = bare;

        static const regex free_year(R"((?<=\s)((?:19[3-9]|20[0-3])\d)(?=\s+(?:)" + tech + R"(|S\d{1,2} ?E\d+|extended|theatrical|unrated|remastered|imax|criterion|directors?|director's|final cut|- \d{1,4})\b|\s*$))", true);
        auto y = RX(R"(\(((?:19|20)\d{2})\))").search(s);
        const bool long_enough = length(s) > 5;
        if (!y && long_enough) y = free_year.search(s);
        if (!y && long_enough)      // "Gone Girl 2014 MULTi VFF 1080p"
        {
            for (const auto& m : RX(R"((?<=\s)((?:19[3-9]|20[0-3])\d)(?=\s+[^\W\d]))").all(s))
            {
                const auto tag = tech_rx().search(s, m.end());
                if (!tag) continue;
                const auto between = s.substr(m.end(), tag.start() - m.end());
                if (words(between).size() <= 3 && !RX(R"(\d)").test(between)) y = m;
            }
            if (y) s = s.substr(0, y.end());
        }
        if (y)
        {
            n.year = number(y[1]);
            s = before(s, y) + std::string(" \0 ", 3) + RX(R"(\b(?:(?:extended|theatrical|unrated|remastered|imax|criterion|director['’ ]?s'?|final)(?: (?:cut|edition|version))?|(?:cd|dis[ck]) ?\d)\b)", true).replace(after(s, y), " ");
        }
        if (is_file)
            if (const auto m = RX(R"(\s-\s*0*(\d{1,4})(?:v\d)?\s*\(\s*(S\d{1,2}E\d{1,4})\s*\))", true).search(s))      // "- 13 (S01E13)"
            {
                if (number(m[1]) > number(RX(R"(E(\d+))", true).search(m[2])[1])) n.absolute = number(m[1]);
                s = before(s, m) + " - " + m[2] + " " + after(s, m);
            }
        for (const auto& found : RX(R"(\(([^)]*)\))").all(s))
        {
            const auto q = tidy(found[1]);
            if (RX(R"(\b(?:season|part|cour|movie|ova|special)\b)", true).test(q) && !tech_rx().test(q)) replace_first(s, "(" + found[1] + ")", " " + q + " ");
            else
            {
                if (!tech_rx().test(q) && length(RX(R"([\W\d])").replace(q, "")) > 4) n.alts.push_back(q);
                if (const auto m = RX(R"(0*(\d{2,4}))").full(q); m && is_file) n.absolute = number(q);
                replace_first(s, "(" + found[1] + ")", " ");
            }
        }
        for (const auto& tag : tech_rx().all(s))
        {
            if (!tag.start() || weak().full(tag[0])) continue;
            s = s.substr(0, tag.start());
            while (const auto m = RX(R"((?<=\S)[\s._-]+(\S+)[\s._-]*$)").search(s))      // "Show BD 1080p", but not "Raw 1080p"
            {
                if (!weak().full(m[1]) || tidy(before(s, m)).empty()) break;
                s = before(s, m);
            }
            break;
        }
        const auto ex = extras ? extra_rx().search(s) : match{};
        const auto ex_at = ex ? length(before(s, ex)) : 0;
        if (ex && is_file) n.extra = true;

        auto head = s;
        std::string tail;
        const auto cut = [&](const match& m, const std::string& episode, const std::string& season = {}, const std::string& last = {})
        {
            head = before(s, m);
            tail = after(s, m);
            n.marked = true;
            n.episode = number(episode);
            if (!season.empty()) n.season = number(season);
            if (!last.empty()) n.last = number(last);
        };
        if (is_file)
        {
            match m;
            if ((m = RX(R"(\bS(\d{1,2}) ?[-.]? ?E(\d{1,4})(?:v\d)?(?:(?:-| ?- ?|)E(\d{1,4})|-(\d{2,3})\b)?(?=\W|$))", true).search(s)))
            {
                if (RX(R"(\.5\b)").prefix(after(s, m))) { n.half = true; s = s.substr(0, m.end()) + "  " + s.substr(m.end() + 2); }
                cut(m, m[2], m[1], m.has(3) ? m[3] : m[4]);
            }
            else if ((m = RX(R"(\s*0*(\d{1,3})\s+-\s+(?=[1-9]\d*(?:$|\W))(?!.*\s-\s*\d))").prefix(s)) && (RX(R"(\s*0)").prefix(s) || RX(R"([^\W\d])").test(s))) cut(m, m[1]);      // "05 - 86", "05 - 91 Days"
            else if ((m = RX(R"(\bS(\d{1,2}) ?SP ?(\d{1,3})\b)", true).search(s))) { cut(m, m[2], m[1]); n.kind = "special"; }
            else if ((m = RX(R"(\b(\d{1,2})x(\d{2,3})\b)", true).search(s))) cut(m, m[2], m[1]);
            else
            {
                const std::array rules{
                    &RX(R"(\b(?:OVA|OAD|OAV|SP|Specials?) ?-? ?0*(\d{1,3})(?:v\d)?\b(?!\w))", true),
                    &RX(R"(\b(?:episode|ep|eps|e|folge|capitulo|episodio)\.? ?0*(\d{1,4})(\.5)?(?:v\d)?\b)", true),
                    &RX(R"(第 ?0*(\d{1,4}) ?[話话集])", true),
                    &RX(R"((?:^|\s)-\s*(?:#\s*)?0*(\d{1,4})(\.5)?(?:v\d)?(?:\s*-\s*0*(\d{1,3}))?(?:\s*END)?(?=\s*(?:$|-(?!(?-i:[a-z]{2}))|\[|\(|\x00|[^\W\d])|\s+\S))", true),
                    &RX(R"(#\s*0*(\d{1,4})(\.5)?\b)", true),
                    &RX(R"(^\s*0*(\d{1,3})(?:v\d)?(?=\s*(?:$|-\s|\.\s)))", true),
                    &RX(R"((?<=[^\W\d])[ !?.]+0*(\d{1,3})(?:v\d)?\s*(?=$|-\s))", true),
                    &RX(R"(\s(0\d|\d{2,3})(?:v\d)?(?=\s+[^\W\d]))", true)};
                for (size_t i = 0; i < rules.size(); ++i)
                {
                    m = rules[i]->search(s);
                    if (!m) continue;
                    if (i != 1 && RX(R"(\b(?:part|season|cour|movie|film|vol(?:ume)?)[\s.#]*$)", true).test(before(s, m, 1))) continue;
                    if (i >= 6)      // a bare number at the end can belong to the title: "Mob Psycho 100", "Blade Runner 2049"
                    {
                        n.soft = number(m[1]);
                        const bool zero = trim(m[0]).starts_with("0");
                        if (!zero && !(n.fansub && number(m[1]) < 100)) continue;
                        n.bare = !zero;
                    }
                    cut(m, m[1], {}, m[3]);
                    if (m[2] == ".5") n.half = true;
                    if (RX(R"(\W*(OVA|OAD|OAV))", true).prefix(m[0])) n.kind = "ova";
                    else if (RX(R"(\W*SP)", true).prefix(m[0])) n.kind = "special";
                    break;
                }
            }
            if (head.find('\0') != std::string::npos)
            {
                auto left = head;
                std::erase(left, '\0');
                if (tidy(left).empty()) { head = tail; tail.clear(); }
            }
        }
        std::replace(tail.begin(), tail.end(), '\0', ' ');
        n.subtitle = tidy(tail);
        std::replace(head.begin(), head.end(), '\0', ' ');
        if (n.extra && ex && ex_at < length(head)) head = first(head, ex_at);
        auto parts = take_season(head);
        n.whole = tidy(head);
        if (!n.season) n.season = parts.season;
        n.part = parts.part;
        n.final = parts.final;
        if (n.season == 0 && n.kind.empty()) n.kind = "special";
        const std::array kinds{
            std::pair{"special", &RX(R"(\b(?:sp ?\d+|specials?|sp|bonus|extras?|picture drama)\b(?=\W*\d{0,3}\s*(?:$|[-:(\[])))", true)},
            std::pair{"ova", &RX(R"(\b(?:ova|oad|oav)s?\b)", true)},
            std::pair{"ona", &RX(R"(\bona\b)", true)},
            std::pair{"movie", &RX(R"(\b(?:the )?(?:movie|gekijou ?-?ban|film)\b)", true)}};
        for (const auto& [kind, rx] : kinds)
        {
            if (!n.kind.empty()) break;
            const auto m = rx->search(parts.title);
            if (m && (std::string_view(kind) != "movie" || m.start() > 0)) n.kind = kind;
            else if (std::string_view(kind) == "ova" && rx->test(n.subtitle)) n.kind = kind;
        }
        n.title = RX(R"((?<=[A-Za-z]{4})(?=[2-9]$)|(?<=[A-Z]{6})(?=II+$))").replace(parts.title, " ");      // "Yamishibai3"
        if (is_file && !n.episode && n.season)
            if (const auto m = RX(R"( 0*(\d{1,3})$)").search(n.title))
            {
                n.episode = number(m[1]);
                n.title = tidy(before(n.title, m));
                n.marked = true;
            }
        if (is_file && n.kind == "movie" && n.episode && !n.subtitle.empty() && RX(R"(\bmovie$)", true).test(n.title))      // "Movie 2 - The Last Mission"
        {
            n.title += " " + n.subtitle;
            n.part = n.episode;
            n.episode.reset();
            n.subtitle.clear();
            n.marked = false;
        }
        return n;
    }

    bool private_name(std::string_view file, const file_name& n, bool in_folders)
    {
        const auto s = without_extension(file);
        if (n.fansub || (n.scene && n.season) || RX(R"([^\W_].*\((?:19|20)\d\d\))").test(s)) return false;
        const bool digit = RX(R"(\d)").test(s);
        // as long as a film: "Cut.mkv", "Final Draft.mkv"
        if (n.minutes >= 60 && !digit && !RX(R"((?i)(?:video|output|untitled|unnamed|download|temp|tmp|render|export|recording|asdf))").prefix(s)) return false;
        // Names that cameras, phones, recorders, editors and download sites give. They are nobody's title.
        const auto& machine = RX(R"~((?ix)^\W*(?:
  (?:vid-\d{8}-wa|zoom_|img|vid|dsc[nf]?|dji|pxl|mvi|mov|gopr|g[hxp]\d\d|p\d{3}|sam|cimg|100[a-z]{5})[ _.-]*(?:\d{3,}|(?<=_)\d+)
 |(?:screen[ _-]?(?:recording|recorder|capture|cast)|whatsapp[ _]video|signal|telegram|bandicam|fraps|obs|replay|gmt\d{8}|zoom|cctv|dash ?cam|camera ?\d*|webcam|ssstik|snapsave|snaptik|tiktok|instagram|facebook|twitter|reddit|fb|ig|yt5s|y2mate|savefrom)(?=$|[\W_\d]).*(?:\d{4,}|reel|story|video|recording).*
 |[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}|(?=[0-9a-f]*\d)(?=[0-9a-f]*[a-f])[0-9a-f]{16,}
 |.*(?:19|20)\d\d[-_. ]?[01]\d[-_. ]?[0-3]\d(?:[ _T-]|\ at\ |\ -\ )+[0-2]\d[-_.:]?[0-5]\d.*
 |(?:(?:new|my|final|output|untitled|unnamed|video|videoplayback|download|clip|test|temp|tmp|render(?:ed)?|export(?:ed)?|sequence|comp(?:osition)?|project|recording|record|capture|demo|intro|outro|draft|edit(?:ed)?|copy|cut|presentation|timelapse|slow ?mo|sample|file|movie|obs|asdf\w*|v\d+|\d+)[\W_]*)+
 |\d{5,}
)\W*$)~");
        // could still be a title or an episode number
        const auto& place = RX(R"((?i)^\W*(?:movie|\d{1,4}(?:[\W_]+(?:19|20)\d\d)?|(?:19|20)\d\d - \d{1,4}|final cut|the \w+)\W*$)");
        if (machine.test(s) && !place.test(s)) return true;
        auto spaced = s;
        std::replace(spaced.begin(), spaced.end(), '_', ' ');
        return digit && !n.season && !n.year.value_or(0) && !in_folders && !tech_rx().test(s)
            && RX(R"((?i)\b(?:lecture|lesson|lektion|tutorial|webinar|seminar|podcast|vlog|gameplay|let'?s play|walkthrough|playthrough|meeting|weekly sync|stand-?up|homework|practice|workout|week \d+\b(?! ?(?:of|in)))\b)").test(spaced);
    }

    std::pair<std::string, std::vector<std::string>> outside_disc(std::string file, std::vector<std::string> folders)
    {
        const auto& disc = RX(R"((?i)^(?:bdmv|stream|video_ts|certificate)$)");
        if (!folders.empty() && disc.test(folders[0]))
        {
            std::vector<std::string> up;
            for (const auto& folder : folders) if (!disc.test(folder)) up.push_back(folder);
            if (!up.empty())
            {
                const auto dot = file.rfind('.');
                file = up[0] + (dot == std::string::npos ? "" : file.substr(dot));
                up.erase(up.begin());
                return {file, up};
            }
        }
        return {std::move(file), std::move(folders)};
    }

    std::pair<file_name, std::vector<file_name>> read_names(std::string file, const std::vector<std::string>& folders, double minutes)
    {
        if (minutes >= 60 && folders.empty())
            if (const auto m = RX(R"(\s*((?:19[3-9]|20[0-3])\d) - (\d{1,4})(\.\w+)$)").prefix(file)) file = m[2] + " (" + m[1] + ")" + m[3];      // "2008 - 21"
        auto n = read_name(file);
        if (n.extra && minutes >= 60 && !n.episode) n = read_name(file, true, false);      // "The Menu.mkv" of film length is not a disc menu
        n.minutes = minutes;
        if (n.bare && minutes >= 60 && n.episode && !n.season && !n.title.empty())      // "[Group] Toy Story 3"
        {
            n.title += " " + std::to_string(*n.episode);
            n.soft = n.episode;
            n.episode.reset();
        }
        if (n.title.empty() && n.episode && !n.season && minutes > 60)      // "300.mkv", "1917.mkv", "9.mkv": a film whose name is a number
            if (const auto m = RX(R"(\W*(\d+))").prefix(RX(R"(^\s*\[[^\]]*\](?=\s*\d))").replace(file, "")); m && !m[1].starts_with("0"))
            {
                n.title = m[1];
                n.episode.reset();
            }
        if (n.title.empty() && !n.subtitle.empty() && folders.empty() && !n.extra) { n.title = n.subtitle; n.subtitle.clear(); }      // "05 - Show.mkv" on its own
        std::vector<file_name> out;
        for (const auto& folder : folders)
        {
            auto p = read_name(folder, false);
            if (n.kind.empty() && RX(R"(\b(?:specials?|sp|ovas?|oads?)\b)", true).test(folder) && length(tidy(folder)) < 30) n.kind = "special";
            const bool title_is_number = !p.title.empty() && RX(R"(\d{2,4})").full(p.title) && p.title == tidy(folder.substr(0, folder.find('('))) && out.empty() && n.season;
            if ((p.title.empty() || generic_name(p.title)) && !title_is_number)
            {
                if (p.season && !n.season) n.season = p.season;
                continue;
            }
            out.push_back(std::move(p));
        }
        return {std::move(n), std::move(out)};
    }
}
