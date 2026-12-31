// SPDX-License-Identifier: AGPL-3.0-or-later
// Runs recognition on saved answers: recognition-compare <titles> <anime db> <film db> <kitsu db> <music db> < cases.jsonl
// Each line is a file; each answer line says what it was taken for. Nothing touches the network.
#include "mpv_rich_presence/recognition/recognize.hpp"
#include "mpv_rich_presence/recognition/text.hpp"

#include <sqlite3.h>

#include <chrono>
#include <iostream>
#include <sstream>

using namespace mpvrp::recognition;
using nlohmann::json;

namespace
{
    using timer = std::chrono::steady_clock;
    double since(timer::time_point start) { return std::chrono::duration<double, std::milli>(timer::now() - start).count(); }
    double reading = 0;     // time spent on the saved answers, not on recognition

    class saved
    {
    public:
        explicit saved(const char* path)
        {
            if (sqlite3_open_v2(path, &database, SQLITE_OPEN_READONLY, nullptr) == SQLITE_OK) sqlite3_prepare_v2(database, "SELECT v FROM c WHERE k=?1", -1, &statement, nullptr);
        }
        ~saved() { sqlite3_finalize(statement); sqlite3_close(database); }
        std::optional<json> get(const std::string& key)
        {
            if (!statement) return {};
            const struct clock { timer::time_point start = timer::now(); ~clock() { reading += since(start); } } count;
            sqlite3_reset(statement);
            sqlite3_bind_text(statement, 1, key.data(), static_cast<int>(key.size()), SQLITE_TRANSIENT);
            if (sqlite3_step(statement) != SQLITE_ROW) return {};
            return json::parse(reinterpret_cast<const char*>(sqlite3_column_text(statement, 0)));
        }
        json need(const std::string& key) { if (auto v = get(key)) return *v; throw unavailable("no saved answer: " + key); }
    private:
        sqlite3* database = nullptr;
        sqlite3_stmt* statement = nullptr;
    };

    class saved_web : public web
    {
    public:
        saved_web(char** paths) : anime_answers(paths[0]), films(paths[1]), kitsu(paths[2]), songs(paths[3]) {}
        std::vector<std::vector<anime_ref>> search_anime(const std::vector<std::string>& queries) override
        {
            std::vector<std::vector<anime_ref>> out;
            for (const auto& q : queries) { out.emplace_back(); for (const auto& m : anime_answers.need("s:" + q)) if (auto entry = read_anime(m)) out.back().push_back(entry); }
            return out;
        }
        std::vector<anime_ref> anime_by_id(const std::vector<int>& ids) override
        {
            std::vector<anime_ref> out;
            for (const auto id : ids)
            {
                if (const auto m = anime_answers.get("a:" + std::to_string(id))) out.push_back(read_anime(*m));
                else anime_answers.need("x:" + std::to_string(id));
            }
            return out;
        }
        std::map<int, std::vector<std::string>> anime_episodes(const std::vector<int>& ids) override
        {
            std::map<int, std::vector<std::string>> out;
            for (const auto id : ids) for (const auto& t : anime_answers.need("z:" + std::to_string(id))) out[id].push_back(t.get<std::string>());
            return out;
        }
        std::vector<int> suggest_anime(const std::string& q) override { return kitsu.need(q).get<std::vector<int>>(); }
        json film(const std::string& path) override { return films.need(path); }
        json music(const std::string& what, const std::string& q, int limit) override { return songs.need((what == "recording" ? "" : what + ":") + std::to_string(limit) + ":" + q); }
    private:
        saved anime_answers, films, kitsu, songs;
    };

    json number(const std::optional<int>& value) { return value ? json(*value) : json(nullptr); }
    std::vector<std::string> strings(const json& object, const char* name) { return object.contains(name) ? object[name].get<std::vector<std::string>>() : std::vector<std::string>{}; }

    json describe(const file_name& n)
    {
        return {n.title, number(n.season), number(n.part), number(n.episode), number(n.last), n.half, n.kind, number(n.year), n.subtitle, n.extra, n.final, n.fansub, n.scene, n.alts, number(n.soft), number(n.absolute), number(n.split), n.raw, n.format, n.whole};
    }
}

int main(int count, char** arguments)
{
    if (count != 6) return 1;
    std::ios::sync_with_stdio(false);
    title_list list(arguments[1]);
    saved_web net(arguments + 2);
    double longest = 0, all = 0;
    int files = 0;
    std::string slowest;
    for (std::string line; std::getline(std::cin, line);)
    {
        const auto c = json::parse(line);
        json out;
        if (c.contains("names"))
        {
            const auto [n, folders] = read_names(c["file"], strings(c, "folders"), c.value("minutes", 0.));
            out["n"] = describe(n);
            out["f"] = json::array();
            for (const auto& f : folders) out["f"].push_back(describe(f));
            out["norm"] = norm(c["file"].get<std::string>());
        }
        else if (c.contains("spacing"))
        {
            spacing cut(list);
            const auto t = c["spacing"].get<std::string>();
            json films = json::array(), shows = json::array();
            for (const auto& x : list.western(t, false)) films.push_back({x.letters_off, x.name});
            for (const auto& x : list.western(t, true)) shows.push_back({x.letters_off, x.name});
            out = {cut.spaced(t), cut.part(t), cut.regrouped(t), cut.mended(t), cut.joined(t), list.apart(t), list.anime(t), films, shows};
        }
        else
        {
            media_file f;
            f.name = c["file"];
            f.folders = strings(c, "folders");
            f.seconds = c["minutes"].get<double>() * 60;
            f.siblings = strings(c, "siblings");
            f.usual = c.value("usual", 0.);
            if (c.contains("tags")) { const auto& t = c["tags"]; f.tags = {t.value("title", ""), t.value("artist", ""), t.value("album", ""), t.value("isrc", "")}; }
            if (c.contains("facts") && c["facts"].is_object())
            {
                const auto& g = c["facts"];
                file_facts facts;
                if (g.contains("tags")) for (const auto& [k, v] : g["tags"].items()) facts.tags.push_back(k);
                const auto value = [&](const char* name) { return g.contains(name) && g[name].is_number() ? g[name].get<double>() : 0; };
                facts.width = static_cast<int>(value("w")); facts.height = static_cast<int>(value("h")); facts.rotation = static_cast<int>(value("rotation"));
                facts.subtitles = static_cast<int>(value("subs")); facts.chapters = static_cast<int>(value("chapters")); facts.fps = value("fps");
                if (g.contains("audio")) for (const auto& a : g["audio"])
                    facts.audio.push_back({a.contains("codec") && a["codec"].is_string() ? a["codec"].get<std::string>() : "", a.contains("lang") && a["lang"].is_string() ? a["lang"].get<std::string>() : "", a.contains("channels") && a["channels"].is_number() ? a["channels"].get<int>() : 0});
                f.facts = facts;
            }
            const auto start = timer::now();
            const auto before = reading;
            try
            {
                const auto r = recognize(f, net, list);
                constexpr const char* kinds[] = {nullptr, "anime", "movie", "tv", "music"};
                const auto* kind = kinds[static_cast<int>(r.kind)];
                out["kind"] = kind ? json(kind) : json(nullptr);
                out["why"] = r.why;
                if (r.kind == media_kind::anime)
                {
                    const auto& x = *r.anime;
                    out["id"] = x.entry ? json(x.entry->id) : json(nullptr);
                    out["episode"] = number(x.episode);
                    out["watch"] = x.watch;
                    out["detail"] = x.why;
                    out["score"] = x.score;
                }
                else if (r.kind == media_kind::song) { out["id"] = r.song->hit.id; out["score"] = r.song->hit.score; }
                else if (r.kind != media_kind::none) { out["id"] = r.film->hit.id; out["score"] = r.film->hit.score; }
                out["doubt"] = doubt(r);
                out["requests"] = {r.anime_requests, r.film_requests, r.song ? r.song->requests : 0};
            }
            catch (const unavailable&) { out["waiting"] = true; }
            const double took = since(start) - (reading - before);
            out["ms"] = took;
            all += took; ++files;
            if (took > longest) { longest = took; slowest = f.name; }
        }
        std::cout << out.dump(-1, ' ', false, json::error_handler_t::replace) << "\n";
    }
    if (files) std::cerr << "files " << files << ", average " << all / files << " ms, slowest " << longest << " ms: " << slowest << "\n";
}
