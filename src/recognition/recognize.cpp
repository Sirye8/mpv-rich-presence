// SPDX-License-Identifier: AGPL-3.0-or-later
#include "mpv_rich_presence/recognition/recognize.hpp"
#include "mpv_rich_presence/recognition/pattern.hpp"

#include <algorithm>
#include <cmath>
#include <cstdio>

namespace mpvrp::recognition
{
    // Search answers list genres by number, details by name.
    bool japanese_animation(const nlohmann::json& hit)
    {
        const auto listed = [&](const char* name, auto test)
        {
            const auto at = hit.is_object() ? hit.find(name) : hit.end();
            return at != hit.end() && at->is_array() && std::any_of(at->begin(), at->end(), test);
        };
        if (!listed("genre_ids", [](const auto& g) { return g == 16; }) && !listed("genres", [](const auto& g) { return g.is_object() && g.contains("name") && g["name"] == "Animation"; })) return false;
        const auto language = hit.find("original_language");
        return (language != hit.end() && *language == "ja") || listed("origin_country", [](const auto& c) { return c == "JP"; });
    }

    namespace
    {
        bool cartoon(const nlohmann::json& hit)
        {
            for (const auto* name : {"genre_ids", "genres"})
                if (const auto at = hit.find(name); at != hit.end() && at->is_array() && !at->empty())
                    return std::any_of(at->begin(), at->end(), [](const auto& g) { return g == 16 || (g.is_object() && g.value("id", 0) == 16); });
            return false;
        }

        // The file's title is one of the anime's extra names, not one of its real titles.
        bool side_name(const anime& m, const std::string& title)
        {
            const auto key = [](const std::string& t) { return without_spaces(norm(t)); };
            const auto a = key(title);
            return std::any_of(m.synonyms.begin(), m.synonyms.end(), [&](const auto& t) { return key(t) == a; }) && key(m.romaji) != a && key(m.english) != a && key(m.native) != a;
        }

        std::string padded(int value)
        {
            char out[16];
            std::snprintf(out, sizeof(out), "%02d", value);
            return out;
        }

        std::string stem_of(const std::string& file) { return file.substr(0, file.rfind('.')); }

        class router
        {
        public:
            router(const media_file& input, web& net, title_list& list) : input(input), net(net), list(list) {}
            answer run();
        private:
            film_result& ask() { if (!western) western = match_film(file, minutes, net, list, kind()); return *western; }
            film_kind kind() const { return input.kinds == only::movie ? film_kind::movie : input.kinds == only::show ? film_kind::show : film_kind::by_name; }

            // A file with no name of its own is searched under its folder's name.
            film_result* ask_folder(const file_name& n)
            {
                if (ask().matched || folders.empty() || !(n.title.empty() || generic_name(n.title))) return &ask();
                auto named = folders[0];
                for (const auto& d : folders)
                    if (const auto t = read_name(d, false).title; !t.empty() && (!generic_name(t) || (all_digits(t) && length(t) > 1))) { named = d; break; }
                auto text = named;
                if (n.episode.value_or(0)) text += " S" + padded(n.season.value_or(0) ? *n.season : 1) + "E" + padded(*n.episode) + " " + n.subtitle;
                auto up = match_film(RX(R"(\s+$)").replace(text, "") + ".mkv", minutes, net, list, kind());
                out.film_requests += up.requests;
                if (up.matched) western = std::move(up);
                return &*western;
            }

            // The film database is certain, so the slower AniList searches are not needed.
            bool film_is_certain()
            {
                const auto& f = ask();
                if (!f.matched || f.tie || japanese_animation(f.hit.details)) return false;
                if (std::any_of(f.top.begin(), f.top.end(), [](const auto& z) { return z.title_score >= .9 && cartoon(z.details); })) return false;      // a cartoon may be an anime, whatever language it is listed in
                const auto& t = f.top[0];
                const auto lead = f.top.size() > 1 ? t.score - f.top[1].score : t.score;
                const auto year = f.name.year.value_or(0);
                return t.title_score >= .97 && t.points.get("length") >= 0 && (year ? f.hit.year == year : t.points.get("known") >= 3.6 && lead >= 1.5);
            }

            anime_result search_anime(const std::string& name, const std::vector<std::string>& in, bool plain_search, bool last = false)
            {
                anime_options options;
                options.last_try = last;
                if (!plain_search)
                {
                    options.siblings = input.siblings;
                    options.usual = input.usual;
                    if (!last && input.kinds == only::everything) options.known = [this](bool) { return film_is_certain(); };
                }
                return match_anime(name, in, minutes, net, list, options);
            }

            answer as_anime(anime_result& x, const std::string& why) { return finish(media_kind::anime, why, &x); }
            answer finish(media_kind kind, const std::string& why, anime_result* x)
            {
                out.kind = kind;
                out.why = why;
                if (x) out.anime = std::move(*x);
                if (western) out.film = std::move(*western);
                return std::move(out);
            }

            const media_file& input;
            web& net;
            title_list& list;
            std::string file;
            std::vector<std::string> folders;
            double minutes = 0;
            std::optional<film_result> western;
            answer out;
        };

        answer router::run()
        {
            std::tie(file, folders) = outside_disc(safe_text(input.name), input.folders);
            for (auto& folder : folders) folder = safe_text(folder);
            minutes = input.seconds / 60;
            if (input.kinds == only::song || (input.kinds == only::everything && is_audio(file)))
            {
                out.song = match_song(file, input.tags, input.seconds, net, list);
                return finish(out.song->matched ? media_kind::song : media_kind::none, out.song->why, nullptr);
            }
            if (input.kinds == only::anime)
            {
                auto x = search_anime(file, folders, false);
                out.anime_requests = x.requests;
                const bool found = bool(x.entry);
                return finish(found ? media_kind::anime : media_kind::none, found ? "matched" : std::string(x.why), &x);
            }
            const auto check = input.check_personal ? judge_personal(input.facts, folders, minutes, file) : personal_check{};
            if (input.kinds != only::everything)
            {
                if (check.is == personal_check::home)
                {
                    out.personal = true;
                    return finish(media_kind::none, "a personal video: " + join(check.reasons, ", "), nullptr);
                }
                out.film_requests = ask().requests;
                const auto& f = *ask_folder(read_names(file, folders, minutes).first);
                return finish(!f.matched ? media_kind::none : f.show ? media_kind::show : media_kind::movie, f.why, nullptr);
            }
            const auto read = read_name(file);
            if (check.is == personal_check::home && !(read.fansub || read.scene || (read.season && read.episode)))
            {
                out.personal = true;
                return finish(media_kind::none, "a personal video: " + join(check.reasons, ", "), nullptr);
            }
            auto x = search_anime(file, folders, false);
            const auto n = x.name;
            out.anime_requests = x.requests;
            if (n.extra) return finish(media_kind::none, "extra or clip", &x);
            if (x.why.starts_with("a recording")) return finish(media_kind::none, x.why, &x);
            // Nothing but a few words ("Wedding.mp4"). Better a home video shown as something than a film ignored, so refuse only what clearly does not fit.
            const bool plain = folders.empty() && !n.fansub && !n.scene && !n.year.value_or(0) && !n.season && n.format.empty() && n.kind.empty() && !technical(stem_of(file));
            const auto title_words = words(norm(n.title)).size();
            if (plain && x.entry)
            {
                const auto& t = x.rows[0];
                const auto size = t.points.get("length"), known = popularity(*x.entry);
                const bool long_name = title_words >= 4 && t.title >= .78 && size > 0 && known >= 4;      // one stray word in a long name
                if ((t.title < .85 && !long_name) || size < -10 || (known < 2.5 && size <= 0)) { x.entry.reset(); x.why = "only a few words, and they do not fit"; }
            }
            const auto* top = x.rows.empty() ? nullptr : &x.rows[0];
            bool strict = true;
            if (x.entry)
            {
                const auto& m = *x.entry;
                // sure: written the way anime files are, or a long exact name whose length and year agree
                const auto size = top->points.get("length"), year = top->points.get("year");
                const double duration = m.duration.value_or(0), count = m.episodes.value_or(0);
                strict = !minutes || !duration || (count && std::abs(minutes / (duration * count) - 1) < .15) || (.8 < minutes / duration && minutes / duration < 1.25);
                const bool bad = size < 0 || year < 0;
                if (n.fansub && (!bad || (size > -6 && year >= 0))) return as_anime(x, "anime release name");
                if (!bad && top->title >= .97 && length(without_spaces(norm(n.title))) >= 12 && size > 0 && strict && popularity(m) > 4) return as_anime(x, "exact long title");
            }
            // a plain "Name" or "Name.S01E02" can be a film or show as well: ask, and let the better one win
            auto* f = &ask();
            out.film_requests = f->requests;
            const auto more = [&](const std::string& path) { ++out.film_requests; return net.film(path); };
            if (plain && f->matched)
            {
                const auto& a = f->top[0];
                const auto known = a.points.get("known");
                auto size = a.points.get("length");
                if (!a.points.has("length") && !f->show) size = length_fit(minutes, film_length(more("/movie/" + std::to_string(f->hit.id))));
                if ((a.title_score < .85 && !(title_words >= 4 && a.title_score >= .78 && size > 0 && known >= 3.6)) || size < -1.2 || (known < 1.8 && !f->show && size <= 0)) { f->matched = false; f->why = "only a few words, and they do not fit"; }
            }
            f = ask_folder(n);
            const bool off = !n.fansub && (x.entry ? !strict : top && top->title >= .9 && top->points.get("length") < 0);      // much longer than an episode of the anime
            if (f->matched && off && f->show)
            {
                std::vector<film_candidate> live, own;      // the live-action show of the same name
                for (const auto& t : f->top) if (t.title_score >= .97) (japanese_animation(t.details) ? own : live).push_back(t);
                const auto m = x.entry ? x.entry : top->entry;
                if (!live.empty() && n.episode && is_series(m->format) && minutes > m->duration.value_or(0))
                {
                    // One long episode of the anime, or the live-action show? The anime, unless the name gives the show's year or episode title,
                    // or the whole folder has the show's length. Only an anime few people know loses to length alone.
                    const auto episode_of = [&](const film_candidate& t)
                    {
                        const auto d = more("/tv/" + std::to_string(t.id) + "/season/" + std::to_string(n.season.value_or(0) ? *n.season : 1) + "/episode/" + std::to_string(*n.episode));
                        const auto name = d.is_object() && d.contains("name") && d["name"].is_string() ? norm(d["name"].get<std::string>()) : "";
                        return std::pair{length_fit(minutes, film_length(d)), !name.empty() && !RX(R"((?:episode|chapter|folge) ?\d+)").full(name) && (" " + norm(stem_of(file)) + " ").find(" " + name + " ") != std::string::npos};
                    };
                    std::stable_sort(live.begin(), live.end(), [](const auto& a, const auto& b) { return a.score > b.score; });
                    const auto year = n.year.value_or(0);
                    bool theirs = year && live[0].year == year && year_of(*m) != year;
                    if (x.entry && ((!x.episode && !m->marks().season) || x.why.find("not on AniList yet") != std::string::npos)) theirs = true;      // the anime has no such episode, the show does
                    if (!theirs)
                    {
                        const auto a = episode_of(live[0]);
                        const auto b = own.empty() ? std::pair{0., false} : episode_of(own[0]);
                        if (a.second != b.second) theirs = a.second;
                        else if (input.usual) theirs = length_fit(input.usual, m->duration) < -.3 && a.first >= 0;
                        else theirs = popularity(*m) < 3.7 && a.first >= 0;
                    }
                    if (!theirs)
                    {
                        if (x.entry) return as_anime(x, "a long episode of the anime");
                        live.clear();
                    }
                }
                if (!live.empty())
                {
                    f->hit = live[0];
                    return finish(media_kind::show, "too long for an episode of the anime", &x);
                }
            }
            if (f->matched && japanese_animation(f->hit.details))
            {
                if (x.entry) return as_anime(x, "film database agrees it is Japanese animation");
                // AniList did not find the name, but the film database knows the title
                auto text = RX(R"([\\/:*?"<>|])").replace(f->hit.title, " ");
                if (f->hit.year) text += " (" + std::to_string(*f->hit.year) + ")";
                if (n.episode) text += n.season.value_or(0) ? " S" + padded(*n.season) + "E" + padded(*n.episode) : " - " + padded(*n.episode);
                auto again = search_anime(text + ".mkv", {}, true);
                out.anime_requests += again.requests;
                if (again.entry) return as_anime(again, "found through its film database title");
                return finish(media_kind::none, "anime that AniList does not have under this name", &x);
            }
            if (!x.entry && (!f->matched || (!f->show && f->top[0].points.get("known") < 3)) && !spacing(list).joined(n.title).empty())      // "Nise monogatari": one more search with the words joined
            {
                auto again = search_anime(file, folders, false, true);
                out.anime_requests = std::max(out.anime_requests, again.requests);
                if (again.entry && again.rows[0].title >= .95 && again.rows[0].points.get("length") >= 0) { x = std::move(again); top = &x.rows[0]; }
            }
            if (input.check_personal && input.facts && check.points < 0 && plain && !x.entry && f->matched && !(f->top[0].title_score >= .97 && f->top[0].points.get("length") > 0))
            {
                out.personal = true;
                return finish(media_kind::none, "a few words, and the file looks like a personal video", &x);
            }
            if (!f->matched) return x.entry ? as_anime(x, "only AniList knows it") : finish(media_kind::none, f->why, &x);
            const auto kind = f->show ? media_kind::show : media_kind::movie;
            if (!x.entry) return finish(kind, "film or show", &x);
            // both fit: compare the same kinds of evidence
            const auto& b0 = f->top[0];
            const auto& m = *x.entry;
            const auto known = popularity(m), film_known = 1.6 * b0.points.get("known");
            double a = 78 * top->title + top->points.get("length") + top->points.get("year") + 1.6 * known;
            double b = 78 * b0.title_score + b0.points.get("length") + std::max(-25., b0.points.get("year")) + film_known;
            const auto year = n.year.value_or(0);
            if (n.fansub) a += 8;
            else if (b0.title_score >= .97 && side_name(m, n.title) && film_known >= 8) b += 8;      // "Ex Machina" is only another name of the anime, and a film everyone knows
            else if (known >= 3.7 && top->title >= b0.title_score - .01 && !(year && f->hit.year == year && year_of(m) != year)) a += 8;      // a live-action version is the rare case
            out.compared = std::pair{a, b};
            return a >= b ? as_anime(x, "fits better than the film or show") : finish(kind, "fits better than the anime", &x);
        }
    }

    bool is_audio(std::string_view file) { return RX(R"(\.(?:flac|mp3|m4a|m4b|opus|ogg|oga|wav|aac|wma|alac|ape|wv|aiff?|mka|mpc|tta|dsf|dff|ac3|dts)$)", true).test(file); }

    double usual_length(double minutes, double size, std::vector<double> sizes)
    {
        std::erase_if(sizes, [](double v) { return v <= 0; });
        if (!size || sizes.size() < 2) return 0;
        std::sort(sizes.begin(), sizes.end());
        const auto k = size / sizes[sizes.size() / 2];      // same release, so twice the size is about twice the length
        return k >= 1.4 && k <= 6 ? minutes / k : k >= .75 && k <= 1.25 ? minutes : 0;
    }

    // Is this someone's own video or a release? Points above 0 speak for a film or show, below 0 for a personal video.
    personal_check judge_personal(const std::optional<file_facts>& facts, const std::vector<std::string>& folders, double minutes, const std::string& file)
    {
        personal_check out;
        for (size_t i = 0; i < std::min<size_t>(2, folders.size()); ++i)
            if (RX(R"((?i)^(?:dcim|camera(?: roll)?|100\w{5}|whatsapp (?:video|images|animated gifs)s?|screen ?record(?:er|ings?)|screencasts?|captures|snapchat|telegram video)$)").test(folders[i]))
                return {personal_check::home, -9, {"camera or recording folder"}};
        if (!facts) return out;
        const auto& f = *facts;
        for (const auto& tag : f.tags)
            if (RX(R"((?i)^(?:com\.android\.|com\.apple\.quicktime\.(?:make|model|software|location|camera)|location|make$|model$|camera|gps|com\.(?:samsung|xiaomi|oneplus|oppo|gopro|dji)))").test(tag))
                return {personal_check::home, -9, {"camera tag " + tag}};
        std::vector<std::string> against;
        const auto add = [&](double points, const char* reason) { out.points += points; (points < 0 ? against : out.reasons).emplace_back(reason); };
        if (std::abs(f.rotation) % 180 == 90) add(-6, "rotated like a phone video");
        else if (f.height > f.width && f.width > 0) add(-6, "upright picture");
        const auto any = [&](auto test) { return std::any_of(f.audio.begin(), f.audio.end(), test); };
        if (f.audio.size() > 1) add(3, "several audio tracks");
        if (any([](const auto& a) { return !a.language.empty() && a.language != "und"; })) add(1.5, "audio language given");
        if (any([](const auto& a) { return a.channels >= 6 || a.codec == "ac3" || a.codec == "eac3" || a.codec == "dts" || a.codec == "truehd" || a.codec == "flac" || a.codec == "opus"; })) add(3, "film sound");
        if (f.subtitles) add(3, "subtitles");
        if (f.chapters >= 3) add(2, "chapters");
        if (std::abs(f.fps - 23.976) < .05 || f.fps == 24) add(2, "film frame rate");
        else if (std::abs(f.fps - 25) < .01) add(1, "25 frames");
        else if (f.fps >= 49) add(-1.5, "50 or 60 frames");
        if (f.height && static_cast<double>(f.width) / f.height >= 1.84) add(2, "wide picture");
        if (RX(R"((?i)\.(?:mkv|avi|m2ts|vob|ogm)$)").test(file)) add(1.5, "film container");
        else if (RX(R"((?i)\.(?:mov|3gp|3g2|mts)$)").test(file)) add(-1.5, "camera container");
        if (minutes >= 70) add(3, "film length");
        else if (minutes && minutes < 4) add(-1.5, "very short");
        if (f.audio.empty() && f.width) add(-1, "no sound");
        out.is = out.points <= -4 ? personal_check::home : out.points >= 3 ? personal_check::release : personal_check::unsure;
        if (out.points < 0) out.reasons = against;      // only what speaks for the answer
        return out;
    }

    int doubt(const answer& r)
    {
        constexpr double none = 99;
        double rival = none, kinds = none, title = 1, close = 0;      // close: nothing was chosen, though a title came near
        if (r.compared) kinds = std::abs(std::nearbyint(r.compared->first) - std::nearbyint(r.compared->second));
        if (r.kind == media_kind::anime)
        {
            const auto& x = *r.anime;
            if (!x.rows.empty())
            {
                double best = -1;
                bool found = false;
                // Seasons are linked one to the next, so the whole series is reached step by step.
                std::vector<const anime*> series{&*x.entry};
                for (size_t at = 0; at < series.size(); ++at)
                    for (const auto& row : x.rows)
                        if (std::none_of(series.begin(), series.end(), [&](const auto* s) { return s->id == row.entry->id; }) && related(*series[at], *row.entry)) series.push_back(&*row.entry);
                for (const auto& row : x.rows)
                {
                    if (std::any_of(series.begin(), series.end(), [&](const auto* s) { return s->id == row.entry->id; })) best = std::max(best, row.title);
                    else if (!found) { found = true; if (row.title >= .7) rival = x.rows[0].score - row.score; }
                }
                title = best >= 0 ? best : x.rows[0].title;
            }
        }
        else if (r.kind == media_kind::movie || r.kind == media_kind::show)
        {
            const auto& top = r.film->top;
            if (top.size() > 1 && top[1].title_score >= .8) rival = top[0].score - top[1].score;
            if (!top.empty()) title = top[0].title_score;
        }
        else if (r.kind == media_kind::song)
        {
            const auto& rows = r.song->rows;
            const auto other = std::find_if(rows.begin(), rows.end(), [&](const auto& x) { return compare(norm(x.artist), norm(r.song->hit.artist)).score < .5 || compare(norm(tidy_song(x.title)), norm(tidy_song(r.song->hit.title))).score < .6; });
            if (other != rows.end() && other->title_score >= .8) rival = r.song->hit.score - other->score;
            if (!rows.empty()) title = r.song->hit.title_score;
        }
        else if (!r.personal && !r.why.starts_with("extra") && !r.why.starts_with("a recording"))
        {
            if (r.anime) for (const auto& row : r.anime->rows) if (row.points.get("length") > -8) close = std::max(close, row.title);
            if (r.film) for (const auto& row : r.film->top) if (row.points.get("length") > -8) close = std::max(close, row.title_score);
            if (r.song) for (const auto& row : r.song->rows) close = std::max(close, row.title_score);
        }
        if (rival < 1.5 || kinds < 4 || close >= .85) return 1;
        if (rival < 5 || kinds < 9 || title < .8 || close >= .75) return 2;
        return rival < 10 || kinds < 16 || title < .9 ? 3 : 0;
    }

    answer recognize(const media_file& file, web& net, title_list& list) { return router(file, net, list).run(); }
}
