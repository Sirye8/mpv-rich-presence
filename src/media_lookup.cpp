// SPDX-License-Identifier: AGPL-3.0-or-later
#include "mpv_rich_presence/media_lookup.hpp"
#include "mpv_rich_presence/json_fields.hpp"
#include "mpv_rich_presence/recognition/pattern.hpp"
#include "mpv_rich_presence/sidecars.hpp"
#include "mpv_rich_presence/string_utils.hpp"

#include <algorithm>
#include <cmath>
#include <cstdlib>
#include <ctime>
#include <format>
#include <set>
#include <utility>

namespace fs = std::filesystem;
using nlohmann::json;
using namespace mpvrp::recognition;

namespace mpvrp
{
    namespace
    {
        constexpr auto video_file = R"((?i)\.(?:mkv|mp4|avi|m4v|webm|mov|ts|wmv|mpg|mpeg|m2ts|mts|flv|ogm|rmvb|vob|3gp)$)";
        constexpr auto acoustid_client = "wiBIFjWvX2";      // names the application; a lookup needs no user key

        bool is_id(const std::string& text) { return RX(R"([0-9a-fA-F]{8}(?:-[0-9a-fA-F]{4}){3}-[0-9a-fA-F]{12})").full(text) ? true : false; }
        int whole(const std::string& digits) { return !digits.empty() && digits.size() < 10 && all_digits(digits) ? std::atoi(digits.c_str()) : 0; }
        const json& array_in(const json& object, const char* name)
        {
            static const json none = json::array();
            const auto& found = child(object, name);
            return found.is_array() ? found : none;
        }
        std::string year_of(const json& row) { return (text(row, "release_date") + text(row, "first_air_date")).substr(0, 4); }
        std::string title_of(const json& row) { const auto title = text(row, "title"); return title.empty() ? text(row, "name") : title; }

        // Folders that say something about the file, nearest first: not the drive, and not the user's own home.
        std::vector<std::string> telling_folders(const std::string& path)
        {
            std::vector<std::string> out;
            auto folder = utf8_path(path).parent_path();
            const char* variable = std::getenv("USERPROFILE");
            if (!variable) variable = std::getenv("HOME");
            const auto home = variable ? normalize_path(variable) : std::string{};
            for (; folder.has_relative_path() && out.size() < 3; folder = folder.parent_path())
            {
                const auto full = path_utf8(folder);
                if (!home.empty() && to_lower(full) == to_lower(home)) break;
                if (RX(R"((?i)^(?:/mnt/[^/]+|/media/[^/]+(?:/[^/]+)?|/run/media/[^/]+(?:/[^/]+)?|/home|[a-z]:/users)$)").full(full)) break;
                out.push_back(path_utf8(folder.filename()));
            }
            return out;
        }

        struct neighbours { std::vector<std::string> names; std::vector<double> sizes; double own = 0; };
        neighbours beside(const std::string& path)
        {
            neighbours out;
            std::error_code error;
            const auto file = utf8_path(path);
            const auto mine = path_utf8(file.filename());
            const auto me = read_name(mine);
            size_t seen = 0;
            for (fs::directory_iterator at(file.parent_path(), fs::directory_options::skip_permission_denied, error), end; !error && at != end && seen < 5000; at.increment(error), ++seen)
            {
                std::error_code ignored;
                if (at->is_directory(ignored)) continue;
                auto name = path_utf8(at->path().filename());
                if (!RX(video_file).test(name)) continue;
                const auto size = static_cast<double>(at->file_size(ignored));
                if (name == mine) out.own = ignored ? 0 : size;
                else if (const auto other = read_name(name); !ignored && other.episode && !other.extra && norm(other.title) == norm(me.title)) out.sizes.push_back(size);
                if (out.names.size() < 2000) out.names.push_back(std::move(name));
            }
            return out;
        }

        // The words of a name, with apostrophes dropped or, as v2.9 saved them, taken as spaces.
        std::string plain_words(const std::string& name, bool drop)
        {
            std::u32string out;
            for (const auto c : wide(casefold(nfkc(name))))
            {
                if (drop && std::u32string_view(U"'‘’ʼ`").find(c) != std::u32string_view::npos) continue;
                if (is_word(c) && c != U'_') out += c;
                else if (!out.empty() && out.back() != U' ') out += U' ';
            }
            return trim(narrow(out));
        }
        bool shares_form(const std::string& a, const std::string& b)
        {
            const auto x = title_forms(a), y = title_forms(b);
            return !x[0].empty() && (x[0] == y[0] || x[1] == y[1]);
        }

        // Anime -------------------------------------------------------------------------

        json row_of(const anime& m)
        {
            const auto name = m.romaji.empty() ? m.english : m.romaji;
            const auto year = recognition::year_of(m).value_or(0);
            const auto shown = year ? std::to_string(year) : std::string("?");
            return {{"provider", "anilist"}, {"kind", "anime"}, {"id", m.id}, {"name", name}, {"english", m.english}, {"year", year ? shown : ""},
                {"title", std::format("{} ({}, {})", name, shown, m.format)}, {"format", m.format}, {"episodes", m.episodes.value_or(0)},
                {"rating", m.rating}, {"popularity", m.popularity}, {"cover", m.cover}, {"link", "https://anilist.co/anime/" + std::to_string(m.id)}};
        }

        std::string sentence(std::string why)
        {
            for (const std::string_view tail : {", shown but not counted", " shown but not counted"})
                if (why.ends_with(tail)) why.resize(why.size() - tail.size());
            if (!why.empty()) why[0] = static_cast<char>(std::toupper(static_cast<unsigned char>(why[0])));
            return why;
        }

        // "[Group] Show - 01.mkv" or "Show.S01E01.1080p.WEB.x264-Group.mkv"
        std::string group_in(const std::string& file)
        {
            if (const auto m = RX(R"(^\s*\[([^\]]{1,60})\])").search(file)) return m[1];
            const auto stem = without_extension(file);
            const auto m = RX(R"((?i)(?:[xh][. ]?26[45]|hevc|av1|avc|aac|ac3|dts|flac|opus|ddp?\d?|web(?:-?dl|rip)?|blu-?ray|\d{3,4}p|\d\.\d)-([A-Za-z][A-Za-z0-9]{1,24})(?:\[[^\]]*\])?$)").search(stem);
            return m ? m[1] : std::string{};
        }

        // A recap or special that was placed on an ordinary series. Its number is not an episode to mark as watched.
        bool retells(const anime_result& r, const std::string& file)
        {
            const auto& extra = RX(R"((?i)(?:^|[^A-Za-z0-9])(?:recap|special|summary|digest|ova|oad|oav)[ ._-]*[0-9]*(?:[^A-Za-z0-9]|$))");
            const auto& x = *r.entry;
            if (x.format == "OVA" || x.format == "SPECIAL" || x.format == "MOVIE" || !extra.test(without_extension(file))) return false;
            auto names = x.synonyms;
            names.insert(names.end(), {x.romaji, x.english});
            return std::ranges::none_of(names, [&](const auto& name) { return extra.test(name); });
        }

        void fill(lookup_result& out, const anime_result& r, const std::string& file)
        {
            out.why = r.why;
            if (!r.entry) return;
            const auto& n = r.name;
            out.anime = r.entry;
            out.film = r.entry->format == "MOVIE" && r.entry->episodes.value_or(1) == 1;
            out.watch = r.watch;
            out.progress = r.progress.value_or(r.episode.value_or(0));
            if (n.episode && !out.film)
            {
                out.raw_episode = std::to_string(*n.episode);
                if (n.half) out.episode_label = out.raw_episode + ".5";
                else if (n.last.value_or(0) > *n.episode) out.episode_label = out.raw_episode + "-" + std::to_string(*n.last);
                else if (*n.episode == 0) out.episode_label = "0";
            }
            // A number that fits no entry is still what the file says.
            if (!out.film) out.episode = r.episode ? std::to_string(*r.episode) : out.episode_label.empty() ? out.raw_episode : out.episode_label;
            out.group = group_in(file);
            const bool retold = retells(r, file);
            if (out.watch && retold) { out.watch = false; out.review = "Recap or special"; }
            if (!out.film && !retold)
            {
                out.numbered = !n.half && n.episode.value_or(0) > 0;
                if (!n.half) out.entry_episode = r.episode.value_or(0);
            }
            if (out.watch || !out.review.empty()) return;
            if (n.last.value_or(0)) out.review = "Several episodes in one file";
            else if (r.why == "matched" && r.episode) out.review = "This episode isn't on AniList yet";
            else if (out.film) out.review = "Not sure this is the right film";
            else out.review = sentence(r.why == "extra" ? "a special with several parts" : r.why);
        }

        // Films and shows ---------------------------------------------------------------

        json row_of(const json& details, bool show, int id)
        {
            const auto source = text(details, "source");
            const auto year = year_of(details), name = title_of(details);
            json out{{"provider", source.empty() ? show ? "tmdb-tv" : "tmdb-movie" : source}, {"kind", show ? "tv" : "movie"}, {"name", name}, {"year", year},
                {"title", name + " (" + (year.empty() ? "?" : year) + (source == "tvmaze" ? ", " + (text(details, "language").empty() ? "?" : text(details, "language")) + ", " + (text(details, "network").empty() ? "?" : text(details, "network")) : "") + ")"},
                {"rating", std::round(number(details, "vote_average") * 10)}, {"votes", number(details, "vote_count")}, {"popularity", number(details, "popularity")}};
            if (source == "wikidata") out["id"] = "Q" + std::to_string(id); else out["id"] = id;
            const auto original = text(details, "original_title");
            if (!original.empty() && original != name) out["original"] = original;
            const auto cover = text(details, "cover");
            out["cover"] = cover.empty() ? tmdb_image(child(details, "poster_path"), "w185") : cover;
            const auto link = text(details, "link");
            out["link"] = link.empty() ? "https://www.themoviedb.org/" + std::string(show ? "tv/" : "movie/") + std::to_string(id) : link;
            if (!text(details, "show_type").empty()) out["show_type"] = text(details, "show_type");
            return out;
        }

        // Music -------------------------------------------------------------------------

        // The names one album or song goes by: both halves of a paired name, and without an edition behind it.
        std::vector<std::string> record_names(const std::string& given)
        {
            const auto name = tidy_song(given);
            std::vector<std::string> out{name};
            const auto add = [&](const std::string& x) { if (const auto t = trim(x); !t.empty() && std::find(out.begin(), out.end(), t) == out.end()) out.push_back(t); };
            const auto half = RX(R"(\s+[-–|]\s+|\s*[~～／/]\s*)").split(name);
            if (half.size() == 2 && is_ascii(half[0]) != is_ascii(half[1])) { add(half[0]); add(half[1]); }
            add(RX(R"((?i)\s*[(\[]\s*(?:bonus|deluxe|expanded)(?: edition| version)?\s*[)\]]\s*$)").replace(name, ""));
            add(RX(R"((?i)(\(original (?:score|soundtrack))\s+by\s+[^)]+\)$)").replace(name, R"(\1))"));      // stores add the composer to a score's title
            if (const auto m = RX(R"((?i)(?:album|アルバム)\s*[「『](.+?)[」』]$)").search(name)) add(m[1]);
            if (const auto m = RX(R"((?i)\s*[(（]\s*TV\s*(?:アニメ|anime\b))").search(name)) add(name.substr(0, m.start()));
            if (RX("I{2,4}").full(name)) add(std::string(name.size(), 'l'));
            if (RX("l{2,4}").full(name)) add(std::string(name.size(), 'I'));
            return out;
        }
        bool same_record(const std::string& a, const std::string& b)
        {
            if (trim(a).empty() || trim(b).empty()) return false;
            for (const auto& x : record_names(a)) for (const auto& y : record_names(b))
                if (shares_form(x, y) || compare(norm(x), norm(y)).score >= .93) return true;
            return false;
        }
        std::vector<std::string> artists_in(const std::string& credit)
        {
            std::vector<std::string> out;
            for (const auto& part : RX(R"((?i)[;\x00]|\s+(?:feat(?:uring)?|ft)\.?\s+)").split(credit)) if (const auto name = trim(part); !name.empty()) out.push_back(name);
            return out;
        }
        std::vector<std::string> credits_of(const json& entry)
        {
            std::vector<std::string> out;
            for (const auto& a : array_in(entry, "artist-credit")) if (const auto name = text(a, "name"); !name.empty()) out.push_back(name);
            return out;
        }
        bool same_artist(const std::string& expected, const std::string& actual, const std::vector<std::string>& names)
        {
            if (shares_form(expected, actual)) return true;
            const auto keys = [](const std::vector<std::string>& list) { std::set<std::string> out; for (const auto& x : list) out.insert(plain_words(x, true)); return out; };
            const auto theirs = keys(names.empty() ? artists_in(actual) : names);
            const auto mine = artists_in(expected);
            if (mine.empty()) return false;
            if (keys(mine) == theirs) return true;
            if (theirs.size() < 2) return false;
            std::vector<std::string> split;      // these separators can be part of a band's name too
            for (const auto& x : mine) for (const auto& part : RX(R"((?i),\s*|\s+(?:&|x|and)\s+)").split(x)) split.push_back(part);
            return keys(split) == theirs;
        }

        // The release a song is shown with: the tagged album, else its first real release rather than a compilation.
        void choose_release(json& hit, const json& releases, const std::string& album, const std::string& date)
        {
            std::vector<const json*> pool;
            const auto group = [](const json& r) -> const json& { return child(r, "release-group"); };
            for (const auto& r : releases)
                if (album.empty() || same_record(text(r, "title"), album) || same_record(text(group(r), "title"), album)) pool.push_back(&r);
            if (pool.empty()) return;
            const auto rank = [&](const json& r)
            {
                const auto type = text(group(r), "primary-type");
                const auto released = text(r, "date");
                const bool dated = !date.empty() && released.starts_with(date.substr(0, date.size() >= 10 ? 10 : 4));
                return std::tuple(!album.empty() && !dated, !array_in(group(r), "secondary-types").empty(), text(r, "status") != "Official" && !text(r, "status").empty(),
                    type == "Album" ? 0 : type == "Single" ? 1 : 2, released.empty() ? std::string("9999") : released);
            };
            std::stable_sort(pool.begin(), pool.end(), [&](const auto* a, const auto* b) { return rank(*a) < rank(*b); });
            const auto& best = *pool[0];
            hit["release"] = text(best, "id");
            hit["release_group"] = text(group(best), "id");
            hit["release_date"] = text(best, "date");
            hit["group_title"] = text(group(best), "title");
            hit["album"] = album.empty() ? text(best, "title") : album;
            json others = json::array();
            for (size_t i = 1; i < pool.size() && others.size() < 3; ++i) if (group(*pool[i]).is_object() && text(group(*pool[i]), "id") == text(group(best), "id")) others.push_back(text(*pool[i], "id"));
            hit["art_releases"] = std::move(others);
        }

        json song_row(const json& recording)
        {
            const auto id = text(recording, "id"), name = text(recording, "title"), artist = credited(recording);
            json out{{"provider", "musicbrainz"}, {"kind", "recording"}, {"id", id}, {"name", name}, {"artist", artist}, {"artist_names", credits_of(recording)},
                {"duration_ms", child(recording, "length")}, {"link", "https://musicbrainz.org/recording/" + id}, {"rating", 0}, {"popularity", array_in(recording, "releases").size()}, {"cover", ""}};
            choose_release(out, array_in(recording, "releases"), "", "");
            const auto album = text(out, "album");
            out["title"] = name + (album.empty() ? "" : " · " + album);
            out["year"] = text(out, "release_date").substr(0, 4);
            if (const auto group = text(out, "release_group"); is_id(group)) out["cover"] = "https://coverartarchive.org/release-group/" + group + "/front-250";
            return out;
        }

        // The tag's own spelling stays when the service only knows the name in another script.
        std::string shown_name(const std::string& tag, const std::string& found)
        {
            if (tag.empty() || found.empty()) return found.empty() ? tag : found;
            return is_ascii(tag) != is_ascii(found) ? tag : found;
        }

        // Candidates --------------------------------------------------------------------

        json reasons(const evidence& points)
        {
            json out = json::array();
            for (const auto& [name, value] : points.parts) if (std::abs(value) >= .5) out.push_back({{"name", name}, {"points", std::round(value * 10) / 10}});
            return out;
        }

        json candidates_of(const answer& r)
        {
            struct entry { double behind; json row; };
            std::vector<entry> all;
            const bool by_anime = r.kind == media_kind::anime, by_film = r.kind == media_kind::movie || r.kind == media_kind::show;
            const double gap = r.compared ? std::max(1., std::abs(r.compared->first - r.compared->second)) : 5;
            if (r.anime)
            {
                std::set<int> seen;
                const auto add = [&](const anime_ref& m, double behind, double title, const evidence& points)
                {
                    if (!m || !seen.insert(m->id).second) return;
                    auto row = row_of(*m);
                    row["match"] = std::round(title * 100);
                    row["points"] = reasons(points);
                    all.push_back({behind, std::move(row)});
                };
                const auto& rows = r.anime->rows;
                const auto best = rows.empty() ? 0 : rows[0].score;
                if (r.anime->entry)      // a later season counts as found by the row it was reached from
                {
                    const auto at = std::find_if(rows.begin(), rows.end(), [&](const auto& x) { return x.entry->id == r.anime->entry->id; });
                    const auto* from = at != rows.end() ? &*at : rows.empty() ? nullptr : &rows[0];
                    add(r.anime->entry, by_film ? gap : -1, from ? from->title : 1, from ? from->points : evidence{});
                }
                for (const auto& x : rows) if (x.title >= .45 && all.size() < 8) add(x.entry, best - x.score + (by_film ? gap : 0), x.title, x.points);
            }
            if (r.film)
            {
                const auto& f = *r.film;
                const auto count = all.size();
                auto rows = f.top;
                rows.insert(rows.end(), f.others.begin(), f.others.end());
                for (const auto& x : rows)
                {
                    if (x.title_score < .45 || all.size() - count >= 6) continue;
                    if (f.show && r.kind == media_kind::anime && japanese_animation(x.details)) continue;      // the same thing again
                    auto row = row_of(x.details, f.show, x.id);
                    row["match"] = std::round(x.title_score * 100);
                    row["points"] = reasons(x.points);
                    all.push_back({f.top[0].score - x.score + (by_anime ? gap : 0) - (by_film && x.id == f.hit.id ? 1 : 0), std::move(row)});
                }
            }
            if (r.song)
            {
                std::set<std::string> seen;
                const auto add = [&](const song_candidate& x, double behind)
                {
                    if (all.size() >= 8 || !seen.insert(norm(x.title) + "|" + norm(x.artist)).second) return;
                    auto row = song_row(x.details);
                    row["match"] = std::round(x.title_score * 100);
                    row["points"] = reasons(x.points);
                    all.push_back({behind, std::move(row)});
                };
                if (r.song->matched) add(r.song->hit, -1);
                for (const auto& x : r.song->rows) if (x.title_score >= .45) add(x, (r.song->matched ? r.song->hit.score : r.song->rows[0].score) - x.score);
            }
            std::stable_sort(all.begin(), all.end(), [](const auto& a, const auto& b) { return a.behind < b.behind; });
            if (all.size() > 8) all.resize(8);
            json out = json::array();
            for (auto& x : all)
            {
                x.row["behind"] = std::round(std::max(0., x.behind - std::max(0., all[0].behind)) * 10) / 10;      // points less than the best one
                out.push_back(std::move(x.row));
            }
            return out;
        }

        only allowed(const std::string& source)
        {
            if (source == "anime" || source == "original") return only::anime;
            if (source == "movie-tv") return only::films;
            if (source == "movie" || source == "tmdb-movie" || source == "wikidata") return only::movie;
            if (source == "tv" || source == "tmdb-tv" || source == "tvmaze") return only::show;
            return only::everything;
        }

        const std::string& on_disk(const lookup_job& job) { return job.disk.empty() ? job.path : job.disk; }

        media_file read_file(const lookup_job& job)
        {
            media_file file;
            file.name = job.name;
            file.seconds = job.seconds;
            file.facts = job.facts;
            if (!job.path.empty())
            {
                file.folders = telling_folders(on_disk(job));
                auto others = beside(on_disk(job));
                file.usual = usual_length(job.seconds / 60, others.own, std::move(others.sizes));
                file.siblings = std::move(others.names);
            }
            return file;
        }
    }

    bool lookup_job::same_file(const lookup_job& other) const
    {
        const auto key = [](const lookup_job& j) { return std::tie(j.path, j.name, j.title, j.track_title, j.artist, j.album, j.album_artist, j.date, j.recording, j.release, j.tmdb, j.channel, j.page, j.source, j.video, j.live); };
        return key(*this) == key(other) && correction == other.correction && options == other.options;
    }

    std::string tmdb_image(const json& path, const char* size)
    {
        // One file name. Anything else could point the link somewhere else.
        return path.is_string() && RX(R"(/[\w.-]{1,80}\.(?:jpg|png))").full(path.get<std::string>()) ? "https://image.tmdb.org/t/p/" + std::string(size) + path.get<std::string>() : std::string{};
    }

    std::string folder_of(const lookup_job& job) { return path_utf8(utf8_path(job.path).parent_path()); }
    std::vector<std::string> title_forms(const std::string& name) { return {plain_words(name, true), plain_words(name, false)}; }

    // Saved choices ---------------------------------------------------------------------

    choice_scopes scopes_of(const lookup_job& job)
    {
        choice_scopes out;
        if (job.remote && !job.local_stream) return out;
        if (!job.path.empty()) out.file = "file:" + job.path;
        if (!job.video)
        {
            const auto title = norm(tidy_song(job.track_title.empty() ? without_extension(job.name) : job.track_title));
            if (title.empty()) return out;
            out.series = "song:" + title + "|" + norm(job.artist);
            out.label = job.track_title.empty() ? without_extension(job.name) : job.artist.empty() ? job.track_title : job.artist + " - " + job.track_title;
            return out;
        }
        const auto [n, folders] = read_names(job.name, job.path.empty() ? std::vector<std::string>{} : telling_folders(on_disk(job)), job.seconds / 60);
        std::string title = n.title;
        if (title.empty() || generic_name(title)) for (const auto& f : folders) if (!f.title.empty() && !generic_name(f.title)) { title = f.title; break; }
        const auto key = norm(title);
        if (key.empty()) return out;
        out.label = title;
        out.episodes = n.episode || n.kind == "ova" || n.kind == "special" || n.extra;
        if (!out.episodes)
        {
            const auto year = n.year.value_or(0) ? *n.year : !folders.empty() && folders[0].title == title ? folders[0].year.value_or(0) : 0;
            out.series = "title:" + key + "|" + (year ? std::to_string(year) : "");
            if (year) out.label += " (" + std::to_string(year) + ")";
            return out;
        }
        // "Season 2" inside the show's own folder belongs to the show's folder.
        auto folder = utf8_path(job.path).parent_path();
        const auto nearest = folder;
        for (int up = 0; up < 3 && folder.has_relative_path(); ++up, folder = folder.parent_path())
        {
            const auto name = path_utf8(folder.filename());
            if (const auto f = read_name(name, false); !f.title.empty() && !generic_name(f.title)) break;
        }
        const bool found = folder.has_relative_path() && !telling_folders(path_utf8(folder / "x")).empty();
        out.series = "series:" + (job.path.empty() ? std::string{} : path_utf8(found ? folder : nearest)) + "|" + key;
        if (n.season.value_or(0)) out.season = out.series + "|" + std::to_string(*n.season);
        return out;
    }

    json choice_of(const json& candidate, const std::string& label)
    {
        const auto provider = text(candidate, "provider");
        json value{{"provider", provider}, {"label", label}, {"saved", static_cast<int64_t>(std::time(nullptr))}};
        if (provider != "none") for (const auto* name : {"id", "kind", "name", "title", "year", "cover", "artist", "artist_names", "album", "release", "release_group", "link", "groups"}) if (candidate.contains(name)) value[name] = candidate[name];
        return value;
    }

    void save_choice(profile_store& store, const lookup_job& job, const json& candidate, const std::string& reach)
    {
        const auto scopes = scopes_of(job);
        const auto provider = text(candidate, "provider");
        const auto value = choice_of(candidate, scopes.label.empty() ? job.name : scopes.label);
        if (reach == "file" || scopes.series.empty())
        {
            if (!scopes.file.empty()) store.put("choice", scopes.file, value);
            return;
        }
        // One AniList entry is one season. A show, or "do not recognize", is every season.
        const bool season = provider == "anilist" && !scopes.season.empty();
        if (!scopes.file.empty()) store.clear("choice", scopes.file);
        if (!season && !scopes.season.empty()) store.clear("choice", scopes.season);
        store.put("choice", season ? scopes.season : scopes.series, value);
    }

    media_lookup::numbers media_lookup::numbers_of(const lookup_job& job)
    {
        numbers out;
        const auto n = read_names(job.name, job.path.empty() ? std::vector<std::string>{} : telling_folders(on_disk(job)), job.seconds / 60).first;
        if (const auto m = RX(R"((?<!\d)((?:19|20)\d{2})[-. ](0[1-9]|1[0-2])[-. ](0[1-9]|[12]\d|3[01])(?!\d))").search(job.name); m && !RX(R"((?i)(?<!\w)s\d{1,2}[ ._-]*e\d)").test(job.name)) out.airdate = m[1] + "-" + m[2] + "-" + m[3];
        if (!out.airdate.empty()) return out;
        if (n.episode) { out.episode = n.episode; out.season = n.season.value_or(0) || RX(R"((?i)(?<!\w)s0+[ ._-]*e\d)").test(job.name) ? n.season : 1; out.last = n.last; }
        return out;
    }

    // Details ---------------------------------------------------------------------------

    json media_lookup::film_hit(bool show, int id, const numbers& at, const json& known)
    {
        const std::string base = std::string(show ? "/tv/" : "/movie/") + std::to_string(id);
        json full = known;
        try { if (auto more = net.film(base); !more.empty()) full = std::move(more); }
        catch (const unavailable&) { net.check(); if (known.empty()) throw; }
        if (full.empty()) return {};
        auto hit = row_of(full, show, id);
        for (const auto* name : {"popularity", "votes", "rating"}) hit.erase(name);
        std::string genres;
        for (const auto& g : array_in(full, "genres")) if (const auto name = text(g, "name"); !name.empty()) genres += (genres.empty() ? "" : ", ") + name;
        hit["genre"] = genres;
        if (const auto cover = tmdb_image(child(full, "poster_path"), "w500"); !cover.empty()) hit["cover"] = cover;
        if (text(hit, "cover").empty()) hit.erase("cover");
        if (const auto imdb = text(full, "imdb_id"); RX(R"(tt\d{5,10})").full(imdb)) hit["imdb"] = imdb;
        if (!show || !at.episode || !at.season) return hit;
        hit["numbering"] = std::format("S{:02}E{:02}", *at.season, *at.episode) + (at.last.value_or(0) > *at.episode ? std::format("-E{:02}", *at.last) : "");
        if (*at.season > 99 || *at.episode < 1 || *at.episode > 999) return hit;
        try
        {
            const auto episode = net.film(base + std::format("/season/{}/episode/{}", *at.season, *at.episode));
            if (const auto name = text(episode, "name"); !name.empty()) hit["episode_title"] = name;
            auto still = tmdb_image(child(episode, "still_path"), "w780");
            if (const auto other = text(episode, "still"); still.empty() && RX(R"(https://static\.tvmaze\.com/[\w./-]{1,200})").full(other)) still = other;
            if (!still.empty()) hit["still"] = still;
        }
        catch (const unavailable&) { net.check(); }      // the show itself is known, its episode name is only nice to have
        return hit;
    }

    json media_lookup::details(const lookup_job& job, const json& row)
    {
        const auto provider = text(row, "provider");
        if (provider == "musicbrainz" || provider == "acoustid")
        {
            json hit{{"provider", provider}, {"kind", "recording"}};
            for (const auto* name : {"id", "name", "artist", "artist_names", "album", "release", "release_group", "art_releases", "link", "year"}) if (row.contains(name)) hit[name] = row[name];
            if (!job.album.empty()) hit["album"] = job.album;
            bool failed = false;
            if (const auto cover = cover_of(hit, failed); !cover.empty()) hit["cover"] = cover;
            return hit;
        }
        const bool show = provider == "tmdb-tv" || provider == "tvmaze";
        const auto& raw = child(row, "id");
        const auto id = raw.is_number_integer() ? raw.get<int>() : raw.is_string() ? whole(raw.get<std::string>().substr(raw.get<std::string>().starts_with('Q') ? 1 : 0)) : 0;
        if (id <= 0) return {};
        const auto at = numbers_of(job);
        const auto was = std::exchange(net.backup, provider == "tvmaze" || provider == "wikidata");
        struct put_back { bool& value; bool was; ~put_back() { value = was; } } restore{net.backup, was};
        auto hit = film_hit(show, id, at, {});
        if (provider == "tvmaze" && !hit.empty() && !at.airdate.empty())
        {
            const auto found = net.tvmaze("/shows/" + std::to_string(id) + "/episodesbydate?date=" + at.airdate);
            if (found.is_array() && found.size() == 1)
            {
                hit["episode_title"] = text(found[0], "name");
                if (const auto still = text(child(found[0], "image"), "original"); RX(R"(https://static\.tvmaze\.com/[\w./-]{1,200})").full(still)) hit["still"] = still;
            }
            hit["numbering"] = at.airdate;
        }
        return hit;
    }

    // Video -----------------------------------------------------------------------------

    bool media_lookup::pinned(const lookup_job& job, lookup_result& out)
    {
        const auto id = static_cast<int>(number(job.correction, "id"));
        if (id <= 0) return false;
        const auto found = net.anime_by_id({id});
        if (found.empty()) return false;
        auto file = read_file(job);
        fill(out, place_anime(found[0], file.name, file.folders, file.seconds / 60, static_cast<int>(number(job.correction, "offset")), net, list, {file.siblings, file.usual, {}, false}), job.name);
        return true;
    }

    bool media_lookup::chosen(const lookup_job& job, lookup_result& out)
    {
        if (!store) return false;
        const auto scopes = scopes_of(job);
        for (const auto& scope : {scopes.file, scopes.season, scopes.series})
        {
            if (scope.empty()) continue;
            const auto choice = store->get("choice", scope);
            const auto provider = text(choice, "provider");
            if (provider.empty()) continue;
            out.chosen_by = scope;
            out.chosen = choice;
            if (provider == "none") { out.skipped = true; out.why = "you chose not to recognize it"; return true; }
            if (provider == "anilist")
            {
                auto pick = job;
                pick.correction = {{"id", choice.value("id", 0)}, {"offset", number(job.correction, "offset")}};
                if (!pinned(pick, out)) { out = {}; return false; }
            }
            else
            {
                out.hit = details(job, choice);
                if (out.hit.empty()) { out = {}; return false; }
            }
            out.why = "you picked it";
            return true;
        }
        return false;
    }

    bool media_lookup::folder_rule(const lookup_job& job, lookup_result& out)
    {
        if (!store || job.path.empty() || !flag(job.options, "tv_rules")) return false;
        const auto at = numbers_of(job);
        if (!at.episode && at.airdate.empty()) return false;
        const auto rules = store->get("tv-rule", "folder:" + folder_of(job));
        if (rules.empty()) return false;
        std::vector<std::vector<std::string>> titles;      // each name in every way it may have been saved
        const auto n = read_name(job.name);
        for (const auto& name : {job.name, job.embedded_title})
        {
            std::vector<std::string> forms;
            const auto read = read_name(name);
            const auto plain = without_extension(name);
            const auto numbered = RX(R"((?i)(?<!\w)(?:s\d{1,2}[ ._-]*e\d{1,3}|\d{1,2}x\d{2,3})(?!\d)|(?<!\d)\d{4}-\d{2}-\d{2}(?!\d))").search(plain);
            for (const auto& t : {read.title, numbered ? plain.substr(0, numbered.start()) : std::string{}}) for (auto& f : title_forms(t)) if (!f.empty()) forms.push_back(std::move(f));
            if (!forms.empty()) titles.push_back(std::move(forms));
        }
        std::vector<json> fitting;
        for (const auto& [key, rule] : rules.items())
        {
            const auto& hit = child(rule, "hit");
            const auto provider = text(rule, "provider");
            if (!hit.is_object() || provider.empty()) continue;
            if (all_digits(job.tmdb) && !job.tmdb.empty() && (provider != "tmdb-tv" || child(hit, "id").dump() != job.tmdb)) continue;
            const auto& saved = child(rule, "year");
            const auto year = saved.is_string() ? saved.get<std::string>() : saved.is_number_integer() ? saved.dump() : std::string{};
            if (n.year.value_or(0) && !year.empty() && year != std::to_string(*n.year)) continue;
            const auto& names = array_in(rule, "titles");
            const bool fits = titles.empty() ? flag(rule, "dedicated") : std::all_of(titles.begin(), titles.end(), [&](const auto& forms)
                { return std::any_of(forms.begin(), forms.end(), [&](const auto& f) { return std::find(names.begin(), names.end(), json(f)) != names.end(); }); });
            if (!fits) continue;
            fitting.push_back(hit);
            fitting.back()["provider"] = provider;
        }
        if (fitting.size() != 1) return false;
        out.hit = details(job, fitting[0]);
        if (!out.hit.contains("episode_title")) { out.hit = json::object(); return false; }
        out.why = "a TV rule for this folder";
        out.chosen_by = "tv-rule";
        return true;
    }

    // "The Daily Show 2026-05-14": only TVmaze can look up an episode by its date.
    bool media_lookup::daily_show(const lookup_job& job, lookup_result& out)
    {
        const auto at = numbers_of(job);
        if (at.airdate.empty()) return false;
        auto date = RX(R"((?<!\d)(?:19|20)\d{2}[-. ]\d\d[-. ]\d\d(?!\d))").search(job.name);
        auto title = job.name.substr(0, date.start());
        std::replace_if(title.begin(), title.end(), [](char c) { return c == '.' || c == '_'; }, ' ');
        title = tidy(title);
        const auto n = read_name(title + ".mkv");
        if (length(norm(title)) < 3 || generic_name(title) || private_name(title + ".mkv", n)) return false;
        std::vector<json> exact;
        for (const auto& row : search(job, "tvmaze", title, 0)) if (shares_form(text(row, "name"), title)) exact.push_back(row);
        if (exact.size() != 1) return false;
        out.hit = details(job, exact[0]);
        if (!out.hit.contains("episode_title")) { out.hit = json::object(); return false; }
        out.why = "matched";
        return true;
    }

    answer media_lookup::recognized(const lookup_job& job, media_file file)
    {
        const bool films = file.kinds != only::anime && file.kinds != only::song;
        try
        {
            auto out = recognize(file, net, list);
            const auto numbered = [&] { const auto n = read_names(file.name, file.folders, file.seconds / 60).first; return n.season.value_or(0) && n.episode.value_or(0) && !n.extra; };
            if (out.kind == media_kind::none && films && !out.personal && !net.backup && numbered())
            {
                // TVmaze knows some shows that TMDB does not.
                net.backup = true;
                auto again = file;
                again.kinds = only::show;
                try { if (auto other = recognize(again, net, list); other.kind == media_kind::show) { other.anime = out.anime; return other; } }
                catch (const unavailable&) { net.check(); }
                net.backup = false;
            }
            return out;
        }
        catch (const unavailable&)
        {
            net.check();
            if (films && net.film_down && !net.backup)
            {
                net.backup = true;
                return recognized(job, std::move(file));
            }
            // AniList is out of reach: a film or show that is surely not Japanese animation can still be named.
            if (!job.last_try || file.kinds != only::everything) throw;
            file.kinds = only::films;
            auto out = recognize(file, net, list);
            if (!out.film || !out.film->matched || japanese_animation(out.film->hit.details)) throw;
            return out;
        }
    }

    lookup_result media_lookup::video(const lookup_job& job)
    {
        lookup_result out;
        const auto kinds = allowed(job.source);
        const bool no_anime = flag(job.correction, "not_anime"), automatic = job.source == "auto";
        const bool sidecars = flag(job.options, "sidecar_metadata") && !job.path.empty() && job.source != "original" && job.source != "anime";
        const bool shows = kinds != only::anime && kinds != only::movie;
        if (!no_anime && pinned(job, out))
        {
            // A fixed episode number wins over the file's own.
            if (const auto& fixed = child(job.correction, "episode"); fixed.is_number_integer() && !out.film)
            {
                const auto episode = fixed.get<int>();
                out.episode = std::to_string(episode);
                out.progress = episode;
                out.watch = episode > 0 && (!out.anime->episodes || episode <= *out.anime->episodes);
                out.review = out.watch ? "" : "Corrected episode is outside the trackable range";
            }
            out.chosen_by = "match";
            out.why = "you picked it";
            return out;
        }
        if (shows && folder_rule(job, out)) return out;

        auto file = read_file(job);
        file.kinds = kinds == only::everything && no_anime ? only::films : kinds;
        const auto personal = text(job.options, "personal");
        file.check_personal = automatic && personal != "media";
        net.backup = job.source == "tvmaze" || job.source == "wikidata";

        // Sidecar files, or an id in the file's own tags.
        sidecar beside_it;
        if (sidecars) beside_it = find_sidecars(utf8_path(on_disk(job)));
        out.origin = beside_it.origin;
        if (const auto m = RX(R"((?i)(?:(movie|tv)/)?(\d{1,9}))").full(job.tmdb); m && !beside_it.tmdb)
        {
            beside_it.tmdb = whole(m[2]);
            beside_it.kind = m.has(1) ? to_lower(m[1]) : kinds == only::show || (kinds != only::movie && numbers_of(job).episode) ? "tv" : "movie";
        }
        const bool fits = kinds == only::everything || kinds == only::films || (kinds == only::movie && beside_it.kind == "movie") || (kinds == only::show && beside_it.kind == "tv");
        if (kinds != only::anime && beside_it.tmdb && !beside_it.kind.empty() && fits)
        {
            const bool show = beside_it.kind == "tv";
            auto at = numbers_of(job);
            if (beside_it.episode) { at.season = beside_it.season; at.episode = beside_it.episode; at.last.reset(); }
            json known;
            try { known = net.film(std::string(show ? "/tv/" : "/movie/") + std::to_string(beside_it.tmdb)); }
            catch (const unavailable&) { net.check(); }
            if (!known.empty())
            {
                if (automatic && !no_anime && japanese_animation(known))
                {
                    auto as_anime = file;
                    as_anime.kinds = only::anime;
                    auto found = recognize(as_anime, net, list);
                    if (found.kind != media_kind::anime)
                    {
                        as_anime.name = title_of(known) + (at.episode ? std::format(" S{:02}E{:02}", at.season.value_or(1), *at.episode) : year_of(known).empty() ? "" : " (" + year_of(known) + ")") + ".mkv";
                        found = recognize(as_anime, net, list);
                    }
                    if (found.kind == media_kind::anime)
                    {
                        fill(out, *found.anime, job.name);
                        out.candidates = candidates_of(found);
                        return out;
                    }
                }
                out.hit = film_hit(show, beside_it.tmdb, at, known);
                out.why = beside_it.origin.empty() ? "the id saved with the file" : "a file beside it";
                return out;
            }
        }
        if (!beside_it.title.empty() || beside_it.episode)
        {
            const auto n = read_name(job.name);
            auto name = beside_it.title.empty() ? n.title : beside_it.title;
            if (beside_it.year) name += " (" + std::to_string(beside_it.year) + ")";
            if (beside_it.episode) name += std::format(" S{:02}E{:02}", beside_it.season.value_or(1), *beside_it.episode);
            else if (n.episode) name += (n.season ? std::format(" S{:02}E{:02}", *n.season, *n.episode) : std::format(" - {:02}", *n.episode)) + (n.half ? ".5" : "") + (n.kind == "ova" || n.kind == "special" ? " " + upper(n.kind) : "");
            if (!norm(name).empty()) file.name = name + ".mkv";
        }

        if (!no_anime || kinds != only::anime)
        {
            if (shows && beside_it.title.empty() && daily_show(job, out)) return out;
            auto personal_folder = false;
            if (automatic) for (const auto& folder : array_in(job.options, "personal_folders"))
                if (folder.is_string() && !job.path.empty()) personal_folder |= passes_resolved_folder_filter(job.path, "whitelist", {folder.get<std::string>()});
            answer found;
            if (personal_folder) { found.personal = true; found.why = "a personal video: it is in a folder you marked"; }
            else
            {
                found = recognized(job, file);
                // "movie.mkv" can still carry its title inside.
                if (found.kind == media_kind::none && !found.personal && !norm(job.embedded_title).empty() && job.embedded_title.size() < 200 && !RX(R"(://|www\.|\.(?:com|net|org)\b)").test(job.embedded_title)
                    && compare(norm(job.embedded_title), norm(without_extension(job.name))).score < .9)
                {
                    const auto n = read_name(job.name);
                    auto inside = file;
                    inside.name = job.embedded_title;
                    if (const auto own = read_name(job.embedded_title + ".mkv"); !own.episode && n.episode) inside.name += n.season ? std::format(" S{:02}E{:02}", *n.season, *n.episode) : std::format(" - {:02}", *n.episode);
                    inside.name += ".mkv";
                    inside.folders.clear();
                    if (auto other = recognized(job, inside); other.kind != media_kind::none) found = std::move(other);
                }
            }
            if (found.personal && personal == "ask")
            {
                file.check_personal = false;
                const auto guess = recognized(job, file);
                out.candidates = candidates_of(guess);
                out.doubt = 1;
            }
            else
            {
                out.candidates = candidates_of(found);
                out.doubt = automatic ? doubt(found) : 0;
            }
            out.personal = found.personal;
            out.why = found.why;
            // AniList's reason says more than an empty film search does.
            if (found.kind == media_kind::none && out.why == "nothing found" && found.anime && !found.anime->rows.empty()) out.why = found.anime->why;
            if (found.anime && found.kind == media_kind::anime)
            {
                auto placed = *found.anime;
                const auto offset = static_cast<int>(number(job.correction, "offset"));
                if (offset) placed = place_anime(placed.entry, file.name, file.folders, file.seconds / 60, offset, net, list, {file.siblings, file.usual, {}, false});
                fill(out, placed, job.name);
            }
            else if (found.kind == media_kind::movie || found.kind == media_kind::show)
            {
                auto at = numbers_of(job);
                const auto& n = found.film->name;
                if (n.episode) at = {n.season ? n.season : std::optional(1), n.episode, n.last, {}};
                out.hit = film_hit(found.film->show, found.film->hit.id, at, found.film->hit.details);
            }
            else out.ambiguous = out.doubt == 1 && (RX(R"(equally well|two |several |tie)").test(out.why) || (found.film && found.film->tie));
            if (out.ambiguous) out.review = "Several titles fit this name";
        }
        return out;
    }

    // Music -----------------------------------------------------------------------------

    std::string media_lookup::cover_of(const json& hit, bool& failed)
    {
        std::vector<std::pair<std::string, std::string>> sources;
        const auto add = [&](const char* kind, const std::string& id) { if (is_id(id) && std::find(sources.begin(), sources.end(), std::pair(std::string(kind), id)) == sources.end()) sources.emplace_back(kind, id); };
        add("release", text(hit, "release"));
        add("release-group", text(hit, "release_group"));
        for (const auto& id : array_in(hit, "art_releases")) if (id.is_string()) add("release", id.get<std::string>());
        for (const auto& [kind, id] : sources)
            try { if (auto cover = net.cover_art(kind, id); !cover.empty()) return cover; }
            catch (const unavailable&) { net.check(); failed = true; }
        return {};
    }

    // A tagged album whose song is not listed can still give its cover.
    json media_lookup::album_release(const std::string& artist, const std::string& album, const std::string& date)
    {
        const auto credits = artists_in(artist);
        if (credits.empty()) return {};
        const auto quote = [](const std::string& s) { return "\"" + RX(R"(([\\"]))").replace(s, R"(\\\1)") + "\""; };
        std::string names;
        for (const auto& name : record_names(album)) names += (names.empty() ? "release:" : " OR release:") + quote(name);
        json fitting = json::array();
        std::set<std::string> groups;
        const auto answer = net.music("release", "(" + names + ") AND artist:" + quote(credits[0]), 8);
        for (const auto& r : array_in(answer, "releases"))
            if (same_record(text(r, "title"), album) && same_artist(artist, credited(r), credits_of(r))) fitting.push_back(r);
        json out = json::object();
        choose_release(out, fitting, album, date);
        for (const auto& r : fitting) if (date.empty() || text(r, "date").starts_with(date.substr(0, 4)) || text(child(r, "release-group"), "id") != text(out, "release_group")) groups.insert(text(child(r, "release-group"), "id"));
        if (groups.size() > 1) return {};
        if (!out.empty()) out["link"] = "https://musicbrainz.org/release/" + text(out, "release");
        return out;
    }

    json media_lookup::fingerprint_rows(const lookup_job& job)
    {
        if (!fingerprint || job.path.empty()) return json::array();
        const auto made = json::parse(fingerprint(on_disk(job)), nullptr, false);
        net.check();
        const auto print = text(made, "fingerprint");
        if (print.empty()) throw unavailable("fpcalc could not read this file.");
        const auto answer = net.acoustid(job.acoustid_key.empty() ? acoustid_client : job.acoustid_key, print, static_cast<int>(number(made, "duration")));
        json out = json::array();
        for (const auto& result : array_in(answer, "results"))
            for (const auto& recording : array_in(result, "recordings"))
            {
                const auto name = text(recording, "title"), id = text(recording, "id");
                if (name.empty() || out.size() >= 30) continue;
                std::string artist;
                json names = json::array(), groups = json::array();
                for (const auto& a : array_in(recording, "artists")) if (const auto one = text(a, "name"); !one.empty()) { artist += (artist.empty() ? "" : ", ") + one; names.push_back(one); }
                for (const auto& g : array_in(recording, "releasegroups")) if (!text(g, "id").empty() && !text(g, "title").empty()) groups.push_back(g);
                json row{{"provider", "acoustid"}, {"kind", "recording"}, {"id", id}, {"name", name}, {"title", name + (artist.empty() ? "" : " · " + artist)}, {"artist", artist}, {"artist_names", names},
                    {"score", number(result, "score")}, {"link", "https://musicbrainz.org/recording/" + id}};
                std::vector<json> fitting, albums;
                for (const auto& g : groups) { if (same_record(text(g, "title"), job.album)) fitting.push_back(g); if (text(g, "type") == "Album") albums.push_back(g); }
                const auto& pool = fitting.empty() ? albums : fitting;
                if (pool.size() == 1) { row["album"] = text(pool[0], "title"); row["release_group"] = text(pool[0], "id"); }
                out.push_back(std::move(row));
            }
        return out;
    }

    json media_lookup::fingerprinted(const lookup_job& job)
    {
        std::map<std::string, json> sure;
        for (const auto& row : fingerprint_rows(job)) if (number(row, "score") >= .9) sure[text(row, "id")] = row;
        std::vector<json> tagged;
        for (const auto& [id, row] : sure)
            if ((job.track_title.empty() || same_record(text(row, "name"), job.track_title)) && (job.artist.empty() || same_artist(job.artist, text(row, "artist"), row["artist_names"].get<std::vector<std::string>>()))) tagged.push_back(row);
        // Tags decide between equal database entries. A single result can correct a wrong tag.
        return tagged.size() == 1 ? tagged[0] : sure.size() == 1 ? sure.begin()->second : json{};
    }

    void media_lookup::music(const lookup_job& job, const publisher& publish)
    {
        lookup_result out;
        if (chosen(job, out)) return publish(out);
        const bool automatic = job.source == "auto";
        const auto album_artist = !job.album_artist.empty() ? job.album_artist : [&] { const auto all = artists_in(job.artist); return all.empty() ? std::string{} : all[0]; }();
        bool failed = false;
        json hit;
        const auto show = [&] { out.hit = hit; publish(out); };
        if (job.source != "acoustid")
        {
            if (is_id(job.recording) && !job.track_title.empty())
            {
                hit = {{"provider", "musicbrainz"}, {"kind", "recording"}, {"id", job.recording}, {"name", tidy_song(job.track_title)}, {"artist", job.artist}, {"album", job.album},
                    {"release", job.release}, {"link", "https://musicbrainz.org/recording/" + job.recording}};
                out.why = "the MusicBrainz id in its tags";
            }
            else
                try
                {
                    media_file file;
                    file.name = job.name;
                    file.seconds = job.seconds;
                    file.tags = {job.track_title, job.artist, job.album, job.isrc};
                    file.kinds = only::song;
                    const auto found = recognize(file, net, list);
                    out.candidates = candidates_of(found);
                    out.doubt = automatic ? doubt(found) : 0;
                    out.why = found.why;
                    if (found.kind == media_kind::song)
                    {
                        hit = song_row(found.song->hit.details);
                        for (const auto* name : {"release", "release_group", "group_title", "release_date", "art_releases", "album", "rating", "popularity", "cover", "title", "year"}) hit.erase(name);
                        hit["name"] = shown_name(tidy_song(job.track_title), text(hit, "name"));
                        hit["artist"] = shown_name(job.artist, text(hit, "artist"));
                        choose_release(hit, array_in(found.song->hit.details, "releases"), job.album, job.date);
                        if (!job.album.empty()) hit["album"] = job.album;
                        hit["year"] = text(hit, "release_date").substr(0, 4);
                    }
                }
                catch (const unavailable&) { net.check(); failed = true; }
            if (!hit.empty())
            {
                show();
                if (const auto cover = cover_of(hit, failed); !cover.empty()) { hit["cover"] = cover; return show(); }
            }
            if (!job.album.empty() && !album_artist.empty())
                try
                {
                    if (const auto release = album_release(album_artist, job.album, job.date); !release.empty())
                    {
                        if (hit.empty() && !job.track_title.empty())
                        {
                            hit = release;
                            hit.update({{"provider", "musicbrainz"}, {"kind", "recording"}, {"name", tidy_song(job.track_title)}, {"artist", job.artist}, {"album", job.album}});
                            out.why = "its album";
                            out.doubt = 0;
                            show();
                        }
                        if (!hit.empty()) if (const auto cover = cover_of(release, failed); !cover.empty()) { hit["cover"] = cover; return show(); }
                    }
                }
                catch (const unavailable&) { net.check(); failed = true; }
        }
        if (hit.empty() && !job.path.empty() && fingerprint)
        {
            auto mode = text(job.options, "fingerprint");
            if (mode.empty()) mode = flag(job.options, "confirm_fingerprint") ? "ask" : "auto";
            if (automatic && mode == "ask") out.fingerprint_available = true;
            else if (job.source == "acoustid" || (automatic && mode == "auto"))
                try
                {
                    if (hit = fingerprinted(job); !hit.empty())
                    {
                        out.why = "its audio fingerprint";
                        out.doubt = 0;
                        failed = false;
                        show();
                        if (const auto cover = cover_of(hit, failed); !cover.empty()) hit["cover"] = cover;
                    }
                }
                catch (const unavailable&) { net.check(); failed = true; }
        }
        out.unavailable = hit.empty() && failed && !out.fingerprint_available;
        show();
    }

    void media_lookup::run(const lookup_job& given, const publisher& send)
    {
        const auto publish = [&](const lookup_result& result)
        {
            net.check();
            auto out = result;
            if (!out.hit.is_object()) out.hit = json::object();
            send(out);
        };
        auto job = given;
        // A stream from this computer has a real file name, so it is read like a file. Its address says nothing.
        if (job.remote && job.local_stream && job.video && RX(video_file).test(job.title))
        {
            job.remote = false;
            job.name = job.title;
            job.path.clear();
        }
        else job.local_stream = false;
        lookup_result out;
        const bool for_songs = job.source == "musicbrainz" || job.source == "acoustid", pin = number(job.correction, "id") > 0 && !flag(job.correction, "not_anime");
        if (job.remote && !pin)
        {
            if ((job.source == "auto" || job.source == "stream") && (!job.page.empty() || !job.channel.empty()))
            {
                out.hit = {{"provider", "stream"}, {"kind", "stream"}, {"name", job.channel.empty() ? job.title : job.channel}, {"stream_title", job.title}, {"live", job.live}};
                if (!job.page.empty()) out.hit["link"] = job.page;
            }
            return publish(out);
        }
        if (!job.video)
        {
            if (job.source == "auto" || for_songs) return music(job, publish);
            return publish(out);
        }
        if (for_songs || job.source == "stream" || job.source == "local") return publish(out);
        if (!pin && chosen(job, out)) return publish(out);
        try { publish(video(job)); }
        catch (const unavailable&)
        {
            net.check();
            out = {};
            out.unavailable = true;
            publish(out);
        }
    }

    // Search ----------------------------------------------------------------------------

    json media_lookup::search(const lookup_job& job, const std::string& provider, const std::string& query, int identifier)
    {
        json out = json::array();
        if (provider == "anilist" || provider == "myanimelist")
        {
            std::vector<anime_ref> found;
            if (identifier && provider == "myanimelist") { if (auto one = net.anime_by_mal(identifier)) found.push_back(std::move(one)); }
            else if (identifier) found = net.anime_by_id({identifier});
            else if (auto lists = net.search_anime({query}); !lists.empty()) found = std::move(lists[0]);
            for (const auto& m : found) out.push_back(row_of(*m));
            return out;
        }
        if (provider == "acoustid") return fingerprint_rows(job);
        if (provider == "file")      // what recognition itself would list for this file
        {
            auto file = read_file(job);
            file.check_personal = false;
            return candidates_of(recognized(job, std::move(file)));
        }
        if (provider == "musicbrainz")
        {
            if (RX(R"(\s[-–—]\s)").test(query))
            {
                media_file file;
                file.name = query;
                file.kinds = only::song;
                if (auto rows = candidates_of(recognize(file, net, list)); !rows.empty()) return rows;
            }
            // The artist may be anywhere in the words.
            std::string terms;
            for (const auto& word : words(norm(query))) terms += (terms.empty() ? "" : " ") + word;
            if (terms.empty()) return out;
            const auto answer = net.music("recording", "recording:\"" + terms + "\"^3 OR (recording:(" + terms + ") AND artist:(" + terms + "))^2 OR recording:(" + terms + ")", 40);
            std::set<std::string> seen;
            for (const auto& r : array_in(answer, "recordings"))
                if (out.size() < 24 && seen.insert(norm(text(r, "title")) + "|" + norm(credited(r))).second) out.push_back(song_row(r));
            return out;
        }
        const bool show = provider == "tmdb-tv" || provider == "tvmaze";
        const auto was = std::exchange(net.backup, provider == "tvmaze" || provider == "wikidata" || net.backup);
        struct put_back { bool& value; bool was; ~put_back() { value = was; } } restore{net.backup, was};
        const std::string kind = show ? "tv" : "movie";
        const auto ask = [&]
        {
            if (identifier)
            {
                const auto one = net.film("/" + kind + "/" + std::to_string(identifier));
                if (!one.empty()) out.push_back(row_of(one, show, identifier));
                return;
            }
            auto wanted = query;
            std::string year;
            if (const auto m = RX(R"(\s*\((\d{4})\)$)").search(query)) { year = m[1]; wanted = query.substr(0, m.start()); }
            const auto answer = net.film("/search/" + kind + "?query=" + live_web::encoded(wanted) + (year.empty() ? "" : (show ? "&first_air_date_year=" : "&year=") + year));
            for (const auto& row : array_in(answer, "results"))
            {
                const auto& id = child(row, "id");
                if (id.is_number_integer() && id > 0 && !title_of(row).empty()) out.push_back(row_of(row, show, id.get<int>()));
            }
        };
        try { ask(); }
        catch (const unavailable&)
        {
            net.check();
            if (net.backup || identifier) throw;
            net.backup = true;
            ask();
        }
        return out;
    }
}
