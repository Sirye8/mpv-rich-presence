# SPDX-License-Identifier: AGPL-3.0-or-later
import json
from pathlib import Path
import subprocess
import sqlite3
import io
import sys
import tempfile
import threading
import time
import unittest
from unittest.mock import Mock, patch
import contextlib
import datetime
import http.server
import os
import urllib.error
import urllib.parse
import urllib.request

sys.path.insert(
    0, str(Path(__file__).resolve().parents[1] / "script-modules/mpv-rich-presence")
)
import account
from account import (
    AccountError,
    RateLimited,
    SharedLimit,
    ClientSecretRequired,
    callback_server,
    plan_dates,
    read_entry,
    read_extras,
    read_details,
    save_entry,
    save_extras,
    save_progress,
)
from backend import Worker, failure_message, step_targets
import mal
from providers import candidate_by_id, details, fingerprint_match, music_art, music_art_sources, musicbrainz_match, video_query, match_name, same_name, split_match_name, public_query
from settings_transfer import export_settings, import_settings


class TmdbDetailsTests(unittest.TestCase):
    def test_details_keep_a_valid_imdb_id_from_one_request(self):
        calls = []
        def fake_fetch(url, params=None, headers=None, body=None, **_):
            calls.append((url, params))
            return {"title": "Interstellar", "release_date": "2014-11-05", "imdb_id": "tt0816692"} if "/movie/" in url                 else {"name": "Show", "external_ids": {"imdb_id": "not-an-id"}}
        with patch("providers.fetch", side_effect=fake_fetch):
            movie = details("tmdb-movie", {"id": 157336, "kind": "movie", "name": "Interstellar"}, {}, lambda _: None, None, None)
            show = details("tmdb-tv", {"id": 5, "kind": "tv", "name": "Show"}, {"tmdb_key": "token"}, lambda _: None, None, None)
        self.assertEqual(movie["imdb"], "tt0816692")
        self.assertNotIn("imdb", show)
        self.assertIsNone(calls[0][1])
        self.assertEqual(calls[1], ("https://api.themoviedb.org/3/tv/5", {"append_to_response": "external_ids"}))

    def test_a_poster_path_must_be_an_image_file_name(self):
        for poster, cover in (("/abc.jpg", "https://image.tmdb.org/t/p/w500/abc.jpg"), ("/../x?y=1", None),
                              ("//evil.example/a.jpg", None)):
            with patch("providers.fetch", return_value={"title": "Film", "poster_path": poster}):
                movie = details("tmdb-movie", {"id": 1, "kind": "movie", "name": "Film"}, {}, lambda _: None, None, None)
            self.assertEqual(movie.get("cover"), cover, poster)


class VersionTests(unittest.TestCase):
    def test_user_agent_uses_the_packaged_version(self):
        import importlib.util, shutil
        with tempfile.TemporaryDirectory() as folder:
            modules = Path(folder) / "modules"
            modules.mkdir()
            shutil.copy(Path(__file__).resolve().parents[1] / "script-modules/mpv-rich-presence/providers.py", modules)
            spec = importlib.util.spec_from_file_location("packaged_providers", modules / "providers.py")
            packaged = importlib.util.module_from_spec(spec)
            spec.loader.exec_module(packaged)
            self.assertTrue(packaged.USER_AGENT.startswith("mpv-rich-presence/dev "))
            (Path(folder) / "build-info.json").write_text('{"version": "2.3"}', encoding="utf-8")
            self.assertEqual(packaged.installed_version(), "2.3")


class CandidateByIdTests(unittest.TestCase):
    def test_tmdb_and_tvmaze_ids_return_one_reviewable_result(self):
        with patch("providers.fetch", return_value={"title": "Interstellar", "release_date": "2014-11-05"}):
            self.assertEqual(candidate_by_id("tmdb-movie", 157336, {}, lambda _: None),
                             [dict(id=157336, kind="movie", name="Interstellar", year="2014", title="Interstellar (2014)")])
        show = {"id": 73, "name": "The Walking Dead", "premiered": "2010-10-31", "url": "https://www.tvmaze.com/shows/73/x",
                "type": "Scripted", "image": None}
        with patch("providers.fetch", return_value=show):
            self.assertEqual(candidate_by_id("tvmaze", 73, {}, lambda _: None)[0]["link"], show["url"])
        with patch("providers.fetch", side_effect=OSError("404")):
            self.assertEqual(candidate_by_id("tvmaze", 9, {}, lambda _: None), [])
        with self.assertRaises(AccountError):
            candidate_by_id("musicbrainz", 1, {}, lambda _: None)
        with self.assertRaises(AccountError):
            candidate_by_id("tmdb-tv", 0, {}, lambda _: None)


class CallbackTests(unittest.TestCase):
    def test_profile_confirmation_keeps_token_out_of_browser(self):
        for action, expected in (("connect", b"Connected"), ("cancel", b"Sign-in cancelled"), ("switch", b"Use another account")):
            commit = Mock(return_value=True)
            with callback_server(
                "test-state", port=0, exchange=lambda *args: "fixture-token",
                review=lambda token: {"id": 1, "name": "<Test>"},
                connect=commit,
            ) as server:
                origin = f"http://127.0.0.1:{server.server_port}"
                thread = threading.Thread(target=server.serve_forever)
                thread.start()
                try:
                    with urllib.request.urlopen(origin + "/callback?code=x&state=test-state") as response:
                        page = response.read()
                    self.assertIn(b"Connect as &lt;Test&gt;", page)
                    self.assertNotIn(b"fixture-token", page)
                    commit.assert_not_called()
                    data = urllib.parse.urlencode(dict(state="test-state", action=action)).encode()
                    with urllib.request.urlopen(origin + "/confirm", data=data) as response:
                        self.assertIn(expected, response.read())
                    self.assertEqual(commit.call_count, int(action=="connect"))
                finally:
                    server.shutdown()
                    thread.join()

    def test_personal_form(self):
        def exchange(code, secret, remember):
            if not secret:
                raise ClientSecretRequired()
            if secret != "fixture":
                raise AccountError("denied")
            return "test-token"

        for supplied, origin_header, expected in [
            ("fixture", "null", 200),
            ("fixture", None, 200),
            ("bad", "same", 400),
            ("fixture", "https://example.org", 403),
        ]:
            with callback_server(
                "test-state", port=0, exchange=exchange
            ) as server:
                origin = "http://127.0.0.1:%d" % server.server_port
                thread = threading.Thread(target=server.serve_forever)
                thread.start()
                try:
                    with urllib.request.urlopen(
                        origin + "/callback?code=x&state=test-state"
                    ) as response:
                        self.assertIn(b'type="password"', response.read())
                    # The foreign-origin check rejects the request before reading
                    # its body. An empty POST avoids a TCP reset on Windows when
                    # the server closes a socket with unread data.
                    payload = (
                        b""
                        if expected == 403
                        else urllib.parse.urlencode(
                            dict(state="test-state", secret=supplied)
                        ).encode()
                    )
                    req = urllib.request.Request(
                        origin + "/finish",
                        data=payload,
                        headers=(
                            {
                                "Origin": origin
                                if origin_header == "same"
                                else origin_header
                            }
                            if origin_header
                            else {}
                        ),
                    )
                    try:
                        with urllib.request.urlopen(req) as response:
                            status = response.status
                    except urllib.error.HTTPError as exc:
                        status = exc.code
                    self.assertEqual(status, expected)
                finally:
                    server.shutdown()
                    thread.join()

    def test_a_failed_callback_is_reported_at_once(self):
        for query, message in (({"error": "access_denied"}, "declined"), ({}, "no sign-in code")):
            with callback_server("test-state", port=0) as server:
                origin = "http://127.0.0.1:%d" % server.server_port
                thread = threading.Thread(target=server.handle_request)
                thread.start()
                params = urllib.parse.urlencode(dict(query, state="test-state"))
                with self.assertRaises(urllib.error.HTTPError):
                    urllib.request.urlopen(origin + "/callback?" + params)
                thread.join()
                self.assertIn(message, server.error or "")

    def test_code_callback_checks_the_state(self):
        with callback_server("test-state", port=0) as server:
            origin = "http://127.0.0.1:%d" % server.server_port
            thread = threading.Thread(target=server.serve_forever)
            thread.start()
            try:
                with self.assertRaises(OSError):
                    callback_server("another-state", port=server.server_port)

                def request(state):
                    params = urllib.parse.urlencode({"state": state, "code": "dummy"})
                    return urllib.request.urlopen(origin + "/callback?" + params)

                with self.assertRaises(urllib.error.HTTPError):
                    request("wrong-state")
                self.assertIsNone(server.result)
                with request("test-state") as response:
                    self.assertEqual(response.status, 200)
                self.assertEqual(server.result, "dummy")
                # The old token-in-the-URL flow is gone.
                with self.assertRaises(urllib.error.HTTPError):
                    urllib.request.urlopen(urllib.request.Request(
                        origin + "/callback", data=b"state=test-state&access_token=x", headers={"Origin": origin}))
            finally:
                server.shutdown()
                thread.join()


class PublicSignInTests(unittest.TestCase):
    def test_wake_before_login(self):
        from account import wake_exchange

        base = "https://login.example.org"
        health = dict(
            service="mpv-anilist-login",
            client_id="55822",
            redirect_uri=base + "/callback",
        )
        attempts = []

        def opening(url, timeout):
            attempts.append(url.full_url)
            if len(attempts) == 1:
                raise urllib.error.HTTPError(url, 503, "Starting", None, None)
            return io.BytesIO(json.dumps(health).encode())

        wake_exchange(base, "55822", lambda: None, opening, sleep=lambda _: None)
        self.assertEqual(attempts, [base + "/health"] * 2)
        with self.assertRaises(AccountError):
            wake_exchange(base, "other", lambda: None, opening)


class RecognitionTests(unittest.TestCase):
    def test_background_lookup_cannot_publish_after_a_skip(self):
        with tempfile.TemporaryDirectory() as directory:
            worker = Worker(Path(directory) / "db", "window", {})
            worker.db.execute("CREATE TABLE records(category TEXT,scope TEXT,value TEXT,PRIMARY KEY(category,scope))")
            previous = dict(session=1, source="auto", allowed=True, video=False, title="First",
                            artist="Fixture", duration=180)
            current = dict(previous,session=2,title="Second")
            entered, release = threading.Event(), threading.Event()

            def candidates(_,title,*args,**kwargs):
                if title=="First":
                    entered.set()
                    release.wait(5)
                return [dict(id=title, name=title, artist="Fixture", duration_ms=180000)]

            worker.put("player","window",previous)
            with patch("backend.candidates",side_effect=candidates):
                old = threading.Thread(target=worker.background_lookup,args=(previous,(0,0),({},{})))
                old.start()
                try:
                    self.assertTrue(entered.wait(3))
                    worker.put("player","window",current)
                    worker.background_lookup(current,(0,0),({},{}))
                    self.assertEqual(worker.get("auto","window").get("session"),2)
                finally:
                    release.set()
                    old.join(6)
            self.assertEqual(worker.get("auto","window").get("session"),2)
            worker.db.close()

    def test_tv_catalog_survives_reopening_and_can_be_disabled(self):
        with tempfile.TemporaryDirectory() as directory:
            database = Path(directory) / "db"
            request = Mock(return_value=[{"id": 12}])
            for session, hours in enumerate((24,24,0)):
                worker = Worker(database,"window",{"catalog_cache_hours":hours})
                try:
                    worker.db.execute("CREATE TABLE IF NOT EXISTS records(category TEXT,scope TEXT,value TEXT,PRIMARY KEY(category,scope))")
                    result = worker.cached_fetch("tv-catalog/search/fixture","results",request,lambda: None,catalog=True)
                    self.assertEqual(result,[{"id":12}])
                    self.assertEqual(request.call_count,1 if session<2 else 2)
                finally:
                    worker.db.close()

    def test_tv_folder_rules_are_opt_in_and_resolve_each_episode(self):
        with tempfile.TemporaryDirectory() as directory:
            worker = Worker(":memory:", "window", {})
            self.addCleanup(worker.db.close)
            worker.db.execute("CREATE TABLE records(category TEXT,scope TEXT,value TEXT,PRIMARY KEY(category,scope))")
            folder = Path(directory).as_posix()
            worker.put("tv-rule", f"folder:{folder}", {"tvmaze:8": {
                "provider":"tvmaze", "hit":{"id":8,"name":"Fixture Show"},
                "titles":["fixture show"], "year":"2020", "dedicated":True,
            }})
            for session, name, enabled, embedded, expected in (
                (1,"Fixture Show.S02E01.mkv",False,"",None),
                (2,"Fixture Show.S02E02.mkv",True,"","S02E02"),
                (3,"Other Show.S02E02.mkv",True,"",None),
                (4,"S02E03.mkv",True,"","S02E03"),
                (5,"Fixture Show.S02E01.mkv",True,"Other Show",None),
                (6,"Fixture Show (2021) S02E02.mkv",True,"",None),
                (7,"Fixture Show (2020) S02E02.mkv",True,"","S02E02"),
            ):
                sample = dict(session=session, source="tv", title=name, filename=name, video=True,
                              allowed=True, path=f"{folder}/{name}", embedded_title=embedded,
                              recognition_options={"tv_rules":enabled})
                worker.put("player","window",sample)
                with (
                    patch("backend.candidates", return_value=[]),
                    patch("backend.details", side_effect=lambda p, h, s, t, ep, date: dict(h, numbering="S%02dE%02d" % tuple(map(int, ep)))),
                ):
                    worker.recognize(sample)
                self.assertEqual(worker.get("auto","window")["hit"].get("numbering"),expected,name)

    def test_nfo_files_select_tmdb_and_record_their_origin(self):
        import sidecars
        with tempfile.TemporaryDirectory() as directory:
            show = Path(directory) / "Loki"
            season = show / "Season 02"
            season.mkdir(parents=True)
            (show / "tvshow.nfo").write_text('<?xml version="1.0"?><tvshow><title>Loki</title><year>2021</year>'
                                             '<uniqueid type="tmdb">84958</uniqueid></tvshow>\nhttps://www.themoviedb.org/tv/84958')
            (season / "Episode 4.nfo").write_text('<episodedetails><title>Heart of the TVA</title><showtitle>Loki</showtitle>'
                                                  '<season>2</season><episode>4</episode><premiered>2023-10-26</premiered>'
                                                  '<uniqueid type="tmdb">4567</uniqueid></episodedetails>')
            fields, origin = sidecars.find(season / "Episode 4.mkv")
            self.assertEqual(fields, {"kind": "tv", "title": "Loki", "season": 2, "episode": 4, "year": "2021", "tmdb": 84958})
            self.assertEqual(origin["tmdb"], "tvshow.nfo")
            self.assertEqual(origin["episode"], "Episode 4.nfo")
            (season / "unsafe.nfo").write_text('<!DOCTYPE m [<!ENTITY x "y">]><movie><title>&x;</title></movie>')
            self.assertEqual(sidecars.read_nfo(season / "unsafe.nfo"), {})
            worker = Worker(":memory:", "window", {})
            self.addCleanup(worker.db.close)
            worker.db.execute("CREATE TABLE records(category TEXT,scope TEXT,value TEXT,PRIMARY KEY(category,scope))")
            seen = []
            for session, enabled in ((1, False), (2, True)):
                sample = dict(session=session, source="auto", title="Episode 4", filename="Episode 4.mkv", video=True,
                              allowed=True, path=(season / "Episode 4.mkv").as_posix(), duration=3000,
                              recognition_options={"sidecar_metadata": enabled})
                worker.put("player", "window", sample)
                with patch("backend.candidates", return_value=[]), patch("backend.details", side_effect=lambda provider, hit, *rest: (
                        seen.append((provider, hit.get("id"), rest[2] if len(rest) > 2 else None)) or dict(hit, name="Loki"))):
                    worker.recognize(sample)
            published = worker.get("auto", "window")
            self.assertEqual(published["metadata_origin"]["tmdb"], "tvshow.nfo")
            self.assertIn(("tmdb-tv", 84958, ("2", "4")), [(a, int(b) if b else b, c) for a, b, c in seen])

    def test_stale_search_result_cannot_be_saved(self):
        worker = Worker(":memory:", "window", {})
        self.addCleanup(worker.db.close)
        worker.db.execute("CREATE TABLE records(category TEXT,scope TEXT,value TEXT,PRIMARY KEY(category,scope))")
        worker.put("player","window",dict(session=1,allowed=True,path="/example.mkv",media=0))
        candidate = {"id":18,"name":"Fixture"}
        worker.put("search-request","window",{"id":"new"})
        worker.put("response","window",dict(context=1,search=dict(id="old",provider="anilist",results=[candidate])))
        with self.assertRaisesRegex(AccountError,"Search again"):
            worker.handle(dict(op="select",session=1,media=0,scope="file",request="old",candidate=candidate))
        self.assertFalse(worker.get("match","file:/example.mkv"))

    def test_music_match_accepts_store_score_credit(self):
        title, artist = "F1", "Hans Zimmer"
        album = "F1® The Movie (Original Score By Hans Zimmer)"
        rows = [
            dict(id="soundtrack", name=title, artist=artist, album="F1® The Movie (Original Score)", duration_ms=193657),
            dict(id="compilation", name=title, artist=artist, album="F1: The Album", duration_ms=193657),
        ]
        self.assertEqual(musicbrainz_match(rows, title, artist, album, 194)["id"], "soundtrack")

    def test_movie_release_markers_keep_the_title_and_year(self):
        for name, title, year in (
            ("Top.Gun.1986.SE.PROPER.1080p.BluRay.mp4", "Top Gun", "1986"),
            ("The.Shawshank.Redemption.1994.REMASTERED.1080p.mkv", "The Shawshank Redemption", "1994"),
            ("Jack.Reacher.2012.REPACK.1080p.mkv", "Jack Reacher", "2012"),
            ("Interstellar.2014.PROPER.IMAX.1080p.mkv", "Interstellar", "2014"),
            ("Daredevil.2003.Director.s.Cut.1080p.mkv", "Daredevil", "2003"),
            ("Blade.Runner.2049.2017.2160p.mkv", "Blade Runner 2049", "2017"),
        ):
            with self.subTest(name=name):
                self.assertEqual(video_query(name), (title, year, None, None))

    def test_titles_with_punctuation_are_searched_and_matched(self):
        for name, title, year in (
            ("Marley & Me (2008).mkv", "Marley & Me", "2008"),
            ("#Alive (2020).mkv", "#Alive", "2020"),
            ("Mission: Impossible (1996).mkv", "Mission: Impossible", "1996"),
            ("What's Up, Doc? (1972).mkv", "What's Up, Doc?", "1972"),
        ):
            with self.subTest(name=name):
                self.assertEqual(video_query(name), (title, year, None, None))
        self.assertEqual(video_query("Fate/Zero")[0], "Fate/Zero")
        for text in ("Re:Zero", "Fate/Zero", "Mission: Impossible", "Face/Off", "Marley & Me", "#Alive", "What's Up, Doc?"):
            with self.subTest(text=text):
                self.assertEqual(public_query(text), text)

    def test_paths_links_and_control_characters_are_still_rejected(self):
        for text in ("https://example.com/watch?v=1", "C:\\Videos\\file.mkv", "C:/Videos/file.mkv",
                     "/home/user/file.mkv", "\\\\server\\share", "title\x00", "title\nnext"):
            with self.subTest(text=text):
                with self.assertRaises(AccountError):
                    public_query(text)
                self.assertEqual(video_query(text)[0], "")
        with self.assertRaises(AccountError):
            public_query("x" * 181)

    def test_title_matching_ignores_apostrophes(self):
        for official in ("The Devil's Hour", "The Devil’s Hour"):
            self.assertEqual(match_name(official), match_name("The Devils Hour"))
        self.assertNotEqual(match_name("The Devil's Hour"), match_name("The Devil Hour"))

    def test_every_apostrophe_style_is_ignored(self):
        for mark in ("'", "’", "‘", "ʼ", "`", "＇"):
            with self.subTest(mark=mark):
                self.assertEqual(match_name(f"The Devil{mark}s Hour"), "the devils hour")
                self.assertTrue(same_name(f"The Devil{mark}s Hour", "The Devil’s Hour"))

    def test_titles_that_matched_before_still_match(self):
        # A file that replaced the apostrophe with a dot matched in v2.9.
        self.assertTrue(same_name("The Devil s Hour", "The Devil's Hour"))
        names = ("The Devil's Hour", "The Devil s Hour", "The Devils Hour", "Grey's Anatomy",
                 "Ocean's Eleven", "Schindler’s List", "Re:Zero", "Fate/Zero", "Steins;Gate")
        for first in names:
            for second in names:
                if split_match_name(first) == split_match_name(second):
                    self.assertTrue(same_name(first, second), (first, second))
        self.assertFalse(same_name("The Devil's Hour", "The Devil Hour"))

    def test_tv_folder_rule_saved_before_apostrophe_matching_still_applies(self):
        with tempfile.TemporaryDirectory() as directory:
            worker = Worker(":memory:", "window", {})
            self.addCleanup(worker.db.close)
            worker.db.execute("CREATE TABLE records(category TEXT,scope TEXT,value TEXT,PRIMARY KEY(category,scope))")
            folder = Path(directory).as_posix()
            # v2.9 saved this rule from "Grey's.Anatomy.S01E01.mkv".
            worker.put("tv-rule", f"folder:{folder}", {"tvmaze:9": {
                "provider":"tvmaze", "hit":{"id":9,"name":"Grey's Anatomy"},
                "titles":["grey s anatomy"], "year":"", "dedicated":False,
            }})
            for session, name in enumerate(("Grey's.Anatomy.S01E02.mkv", "Grey’s Anatomy - S01E03.mkv"), 1):
                sample = dict(session=session, source="tv", title=name, filename=name, video=True,
                              allowed=True, path=f"{folder}/{name}", embedded_title="",
                              recognition_options={"tv_rules":True})
                worker.put("player","window",sample)
                with (
                    patch("backend.candidates", return_value=[]),
                    patch("backend.details", side_effect=lambda p, h, s, t, ep, date: dict(h, numbering="S%02dE%02d" % tuple(map(int, ep)))),
                ):
                    worker.recognize(sample)
                self.assertEqual(worker.get("auto","window")["hit"].get("numbering"), "S01E%02d" % (session + 1), name)

    def test_refresh_match_refetches_a_tv_folder_rule_show(self):
        with tempfile.TemporaryDirectory() as directory:
            worker = Worker(":memory:", "window", {})
            self.addCleanup(worker.db.close)
            worker.db.execute("CREATE TABLE records(category TEXT,scope TEXT,value TEXT,PRIMARY KEY(category,scope))")
            folder = Path(directory).as_posix()
            worker.put("tv-rule", f"folder:{folder}", {"tvmaze:9": {
                "provider":"tvmaze", "hit":{"id":9,"name":"Severance"},
                "titles":["severance"], "year":"", "dedicated":False,
            }})
            name = "Severance.S01E02.mkv"
            sample = dict(session=1, source="tv", title=name, filename=name, video=True, allowed=True,
                          path=f"{folder}/{name}", embedded_title="", recognition_options={"tv_rules":True})
            worker.put("player","window",sample)
            for refresh, episode_title in ((None, "Old title"), ("again", "New title")):
                if refresh:
                    worker.put("refresh", "window", {"id": refresh})
                with (
                    patch("backend.candidates", return_value=[]),
                    patch("backend.details", return_value={"id":9,"name":"Severance","numbering":"S01E02","episode_title":episode_title}),
                ):
                    worker.recognize(sample)
                self.assertEqual(worker.get("auto","window")["hit"]["episode_title"], episode_title)

    def test_tvmaze_longer_title_requires_the_same_episode_title(self):
        with tempfile.TemporaryDirectory() as directory:
            worker = Worker(Path(directory) / "db", "window", {})
            try:
                worker.db.execute(
                    "CREATE TABLE records(category TEXT,scope TEXT,value TEXT,PRIMARY KEY(category,scope))"
                )
                for session, episode_title in enumerate(("Paint the Town Blue", "Wrong episode"), 1):
                    filename = "Arcane S02E04 Paint the Town Blue 1080p.mkv"
                    sample = dict(source="verify-tv", session=session, title=filename, filename=filename,
                                  video=True, allowed=True, anime_runtime_conflict=True)
                    worker.put("player", "window", sample)
                    worker.put("refresh", "window", {"id": session})
                    hit = dict(id=1, name="Arcane: League of Legends", year="2021", show_type="Animation")
                    with (
                        patch("backend.candidates", side_effect=[OSError("TMDB unavailable"), [hit]]),
                        patch("backend.details", return_value=dict(hit, episode_title=episode_title, numbering="S02E04")),
                    ):
                        worker.recognize(sample)
                    result = worker.get("auto", "window")
                    self.assertEqual(bool(result["hit"]), session == 1)
                    self.assertEqual(result["unavailable"], session == 2)
            finally:
                worker.db.close()

    def test_episode_verification_needs_exact_live_action_episode(self):
        with tempfile.TemporaryDirectory() as directory:
            worker = Worker(Path(directory) / "db", "window", {})
            try:
                worker.db.execute(
                    "CREATE TABLE records(category TEXT,scope TEXT,value TEXT,PRIMARY KEY(category,scope))"
                )
                filename = "Loki.S02E04.Heart.of.the.TVA.1080p.DSNP.WEB-DL.mkv"
                loki = dict(id=84958, kind="tv", name="Loki", year="2021")
                cases = (
                    (loki, "Drama, Sci-Fi & Fantasy", "S02E04", True),
                    (loki, "Animation", "S02E04", False),
                    (loki, "Drama", "", False),
                    (
                        dict(loki, name="Matantei Loki RAGNAROK"),
                        "Drama",
                        "S02E04",
                        False,
                    ),
                )
                for session, (row, genre, numbering, expected) in enumerate(cases, 1):
                    player = dict(
                        source="verify-tv",
                        session=session,
                        title=filename,
                        filename=filename,
                        video=True,
                        allowed=True,
                        duration=2891,
                    )
                    worker.put("player", "window", player)
                    worker.put("refresh", "window", {"id": session})
                    with (
                        patch("backend.candidates", return_value=[row]) as search,
                        patch(
                            "backend.details",
                            return_value=dict(row, genre=genre, numbering=numbering),
                        ) as details,
                    ):
                        worker.recognize(player)
                    self.assertEqual(
                        search.call_args_list[0].args[:2], ("tmdb-tv", "Loki")
                    )
                    self.assertEqual(
                        bool(worker.get("auto", "window")["hit"]), expected
                    )
                    if row == loki:
                        self.assertEqual(
                            details.call_args_list[0].args[4], ("02", "04")
                        )
            finally:
                worker.db.close()

    def test_automatic_short_video_does_not_search_a_bare_movie_title(self):
        with tempfile.TemporaryDirectory() as directory:
            worker = Worker(Path(directory) / "db", "window", {})
            try:
                worker.db.execute(
                    "CREATE TABLE records(category TEXT,scope TEXT,value TEXT,PRIMARY KEY(category,scope))"
                )
                player = dict(
                    source="auto",
                    session=1,
                    title="Interstellar",
                    filename="Interstellar.mp4",
                    video=True,
                    allowed=True,
                    duration=45,
                )
                worker.put("player", "window", player)
                with patch("backend.candidates") as search:
                    worker.recognize(player)
                search.assert_not_called()
            finally:
                worker.db.close()

    def recognize_stream_sample(self, directory, **fields):
        worker = Worker(Path(directory) / "db", "window", {})
        worker.db.execute("CREATE TABLE records(category TEXT,scope TEXT,value TEXT,PRIMARY KEY(category,scope))")
        player = dict(source="auto", session=1, video=True, allowed=True, remote=True, duration=6000,
                      path="stream-0123456789abcdef", title="Clayface.2026.1080p.WEBRip.x264.mp4")
        player.update(fields)
        worker.put("player", "window", player)
        try:
            with patch("backend.candidates", return_value=[]) as search, patch("backend.sidecars.find", return_value=({}, {})) as nfo:
                worker.recognize(player)
        finally:
            worker.db.close()
        return search, nfo

    def test_loopback_stream_file_name_is_matched_as_a_file(self):
        for name in ("Clayface.2026.1080p.WEBRip.x264.mp4", "Clayface.2026.1080p.mpg", "Clayface.2026.m2ts", "Clayface.2026.flv"):
            with self.subTest(name=name), tempfile.TemporaryDirectory() as directory:
                search, _ = self.recognize_stream_sample(directory, local_stream=True, title=name)
                self.assertTrue(search.called)
                self.assertEqual(search.call_args.args[1], "Clayface")

    def test_non_local_stream_with_a_video_extension_stays_a_stream(self):
        with tempfile.TemporaryDirectory() as directory:
            search, _ = self.recognize_stream_sample(directory, title="Clayface.2026.1080p.WEBRip.x264.mp4")
            search.assert_not_called()

    def test_loopback_stream_ignores_a_stray_nfo_in_the_working_directory(self):
        with tempfile.TemporaryDirectory() as directory:
            (Path(directory) / "movie.nfo").write_text("<movie><uniqueid type=\"tmdb\">603</uniqueid></movie>")
            # contextlib.chdir needs Python 3.11; the helper supports 3.9.
            previous = os.getcwd()
            os.chdir(directory)
            try:
                _, nfo = self.recognize_stream_sample(
                    directory, local_stream=True, recognition_options={"sidecar_metadata": True})
            finally:
                os.chdir(previous)
            nfo.assert_not_called()

    def test_fingerprint_fallback_keeps_tied_recordings_unresolved(self):
        rows = [
            dict(id="first", name="Track", artist="One", score=0.99, groups=[]),
            dict(id="second", name="Track", artist="Two", score=0.99, groups=[]),
        ]
        self.assertIsNone(fingerprint_match(rows, "", "", ""))
        self.assertEqual(fingerprint_match(rows, "Track", "Two", "")["id"], "second")
        self.assertIsNone(
            fingerprint_match([dict(rows[0], score=0.5)], "Track", "One", "")
        )

    def test_feature_verification_requires_title_year_and_live_action_genre(self):
        with tempfile.TemporaryDirectory() as directory:
            worker = Worker(Path(directory) / "db", "window", {})
            try:
                worker.db.execute(
                    "CREATE TABLE records(category TEXT,scope TEXT,value TEXT,PRIMARY KEY(category,scope))"
                )
                filename = "Interstellar (2014) (2160p x265 10bit HDR Tigole).mkv"
                for session, genre in enumerate(
                    ("Adventure, Science Fiction", "Animation", ""), 1
                ):
                    sample = dict(
                        source="verify-movie",
                        session=session,
                        title=filename,
                        filename=filename,
                        video=True,
                        allowed=True,
                        duration=10140,
                    )
                    worker.put("player", "window", sample)
                    worker.put("refresh", "window", {"id": session})
                    candidate = dict(
                        id=157336, kind="movie", name="Interstellar", year="2014"
                    )
                    with (
                        patch("backend.candidates", return_value=[candidate]) as search,
                        patch(
                            "backend.details",
                            return_value=dict(
                                candidate, genre=genre, provider="tmdb-movie"
                            ),
                        ),
                    ):
                        worker.recognize(sample)
                    self.assertEqual(
                        search.call_args.args[:2], ("tmdb-movie", "Interstellar (2014)")
                    )
                    self.assertEqual(
                        bool(worker.get("auto", "window")["hit"]), session == 1
                    )
            finally:
                worker.db.close()

    def test_music_matches_feature_credits_and_remaster_titles(self):
        with tempfile.TemporaryDirectory() as directory:
            worker = Worker(Path(directory) / "db", "window", {})
            try:
                worker.db.execute(
                    "CREATE TABLE records(category TEXT,scope TEXT,value TEXT,PRIMARY KEY(category,scope))"
                )
                cases = (
                    (
                        "Blame (feat. John Newman)",
                        "Calvin Harris;John Newman",
                        "Motion",
                        214,
                        "Blame",
                        "Calvin Harris feat. John Newman",
                        ["Calvin Harris", "John Newman"],
                        210253,
                    ),
                    (
                        "Hotel California - 2013 Remaster",
                        "Eagles",
                        "Hotel California (2013 Remaster)",
                        391,
                        "Hotel California",
                        "Eagles",
                        ["Eagles"],
                        390000,
                    ),
                )
                for session, (
                    title,
                    artist,
                    album,
                    duration,
                    name,
                    credit,
                    artists,
                    length,
                ) in enumerate(cases, 1):
                    sample = dict(
                        source="auto",
                        session=session,
                        title=title,
                        artist=artist,
                        album=album,
                        duration=duration,
                        video=False,
                        allowed=True,
                    )
                    worker.put("player", "window", sample)
                    hit = dict(
                        id=session,
                        kind="recording",
                        name=name,
                        artist=credit,
                        artist_names=artists,
                        album=album,
                        duration_ms=length,
                        cover="cover",
                    )
                    with (
                        patch("backend.candidates", return_value=[hit]) as search,
                        patch("backend.fingerprint") as acoustid,
                    ):
                        worker.recognize(sample)
                    self.assertEqual(search.call_args.args[:2], ("musicbrainz", name))
                    acoustid.assert_not_called()
                    self.assertEqual(
                        worker.get("auto", "window")["hit"]["provider"], "musicbrainz"
                    )
            finally:
                worker.db.close()

    def test_fingerprint_modes_follow_the_choice(self):
        with tempfile.TemporaryDirectory() as directory:
            track = Path(directory) / "unknown.flac"
            track.write_bytes(b"fLaC")
            worker = Worker(":memory:", "window", {})
            self.addCleanup(worker.db.close)
            worker.db.execute("CREATE TABLE records(category TEXT,scope TEXT,value TEXT,PRIMARY KEY(category,scope))")
            for session, options, offered, fingerprinted in (
                (1, {}, False, True),
                (2, {"confirm_fingerprint": True}, True, False),
                (3, {"fingerprint": "ask"}, True, False),
                (4, {"fingerprint": "off"}, False, False),
                (5, {"fingerprint": "auto", "confirm_fingerprint": True}, False, True),
            ):
                sample = dict(source="auto", session=session, title=f"Unknown {session}", artist="Nobody", album="", duration=200,
                              video=False, allowed=True, path=track.as_posix(), recognition_options=options)
                worker.put("player", "window", sample)
                with patch("backend.candidates", return_value=[]),                         patch("backend.fingerprint", return_value=[]) as acoustid:
                    worker.recognize(sample)
                self.assertEqual(worker.get("auto", "window").get("fingerprint_available", False), offered, options)
                self.assertEqual(acoustid.called, fingerprinted, options)

    def test_music_edition_matching_with_bilingual_titles(self):
        album = "よふかしのうた - Yofukashino Uta"
        recording = dict(
            id="recording",
            name="よふかしのうた",
            artist="Creepy Nuts",
            album="よふかしのうた",
            duration_ms=237000,
        )
        single = "20c3d5a5-297a-4b9c-8f7c-abb5ff8786ef"
        single_group = "7fa49ca2-4fd9-423f-bda9-7673ced09eb9"
        editions = [
            dict(
                recording,
                release="ep",
                release_group="ep-group",
                release_date="2019-08-07",
            ),
            dict(
                recording,
                release=single,
                release_group=single_group,
                release_date="2018-12-12",
            ),
        ]
        hit = musicbrainz_match(
            editions, album, "Creepy Nuts", album, 240, "2018-12-12"
        )
        self.assertEqual(hit["id"], "recording")
        self.assertEqual(
            music_art_sources(hit),
            (("release", single), ("release-group", single_group)),
        )
        self.assertIsNone(
            musicbrainz_match(editions, album, "Other artist", album, 240)
        )
        self.assertIsNone(musicbrainz_match(editions, album, "Creepy Nuts", album, 99))

    def test_music_album_spellings_and_available_cover(self):
        release = "78742576-dba3-4fd5-99f0-bda8b27f79bf"
        group = "8a24ae4f-704d-4065-912a-beba2659a386"
        song = dict(
            id="song",
            name="Магниты",
            artist="Aspen",
            release=release,
            release_group=group,
        )
        hit = musicbrainz_match(
            [dict(song, album="lll")], "Магниты", "Aspen", "III", 218
        )
        self.assertEqual(hit["album"], "III")
        cover = "https://archive.org/path/cover.jpg"
        with patch(
            "providers.cover_art_image",
            side_effect=lambda source, _: cover if source[0] == "release-group" else "",
        ):
            self.assertEqual(music_art(music_art_sources(hit)), cover)

    def test_music_publishes_before_artwork_and_retries_a_temporary_failure(self):
        with tempfile.TemporaryDirectory() as directory:
            worker = Worker(Path(directory) / "db", "window", {})
            try:
                worker.db.execute(
                    "CREATE TABLE records(category TEXT,scope TEXT,value TEXT,PRIMARY KEY(category,scope))"
                )
                player = dict(
                    source="auto",
                    session=1,
                    title="Artist - Track",
                    track_title="Track",
                    artist="Artist",
                    album="Album",
                    video=False,
                    allowed=True,
                )
                worker.put("player", "window", player)
                row = dict(
                    id="track",
                    kind="recording",
                    name="Track",
                    artist="Artist",
                    album="Album",
                    release="78742576-dba3-4fd5-99f0-bda8b27f79bf",
                )
                cover = "https://archive.org/path/cover.jpg"

                def artwork(_):
                    hit = worker.get("auto", "window")["hit"]
                    self.assertEqual(hit["name"], "Track")
                    self.assertNotIn("cover", hit)
                    if art.call_count <= 2:
                        raise TimeoutError()
                    return cover

                with (
                    patch("backend.candidates", return_value=[row]) as search,
                    patch("backend.music_art", side_effect=artwork) as art,
                ):
                    for _ in range(2):
                        worker.recognize(player)
                        self.assertGreater(worker.lookup_retry, time.monotonic())
                        worker.lookup_retry = time.monotonic() - 1
                    worker.recognize(player)
                    self.assertEqual(
                        worker.get("auto", "window")["hit"]["cover"], cover
                    )
                    player.update(session=2, path="different.flac")
                    worker.put("player", "window", player)
                    worker.recognize(player)
                    self.assertEqual(
                        worker.get("auto", "window")["hit"]["cover"], cover
                    )
                    self.assertEqual(search.call_count, 1)
                    self.assertEqual(art.call_count, 3)
            finally:
                worker.db.close()

    def test_scoped_video_sources(self):
        cases = [
            ("movie", "Film.2024.mkv", True, ["tmdb-movie", "wikidata"], "wikidata"),
            ("movie", "Missing Film.mkv", True, ["tmdb-movie", "wikidata"], None),
            ("tv", "Show.mkv", True, ["tmdb-tv"], "tmdb-tv"),
            ("tv", "Daily.2024-01-02.mkv", True, ["tvmaze"], "tvmaze"),
            ("movie-tv", "Show.S01E02.mkv", True, ["tmdb-tv"], "tmdb-tv"),
            ("movie-tv", "Film.mkv", True, ["tmdb-movie", "wikidata"], "wikidata"),
            (
                "movie-tv",
                "Show.mkv",
                True,
                ["tmdb-movie", "wikidata", "tmdb-tv"],
                "tmdb-tv",
            ),
            ("movie-tv", "Track.flac", False, [], None),
        ]
        with tempfile.TemporaryDirectory() as directory:
            worker = Worker(Path(directory) / "db", "window", {})
            try:
                worker.db.execute(
                    "CREATE TABLE records(category TEXT,scope TEXT,value TEXT,PRIMARY KEY(category,scope))"
                )
                for session, (source, title, video, calls, expected) in enumerate(
                    cases, 1
                ):
                    with self.subTest(source=source, title=title):
                        player = dict(
                            source=source,
                            session=session,
                            title=title,
                            allowed=True,
                            video=video,
                        )
                        worker.put("player", "window", player)

                        def lookup(provider, query, *_args, **_kwargs):
                            if provider != expected:
                                return []
                            name = query.split(" (")[0]
                            kind = "movie" if provider == "wikidata" else "tv"
                            return [dict(id=7, name=name, kind=kind, year="2024")]

                        with (
                            patch("backend.candidates", side_effect=lookup) as search,
                            patch(
                                "backend.details",
                                side_effect=lambda provider, hit, _, _throttle, episode, *args: dict(
                                    hit, provider=provider,
                                    numbering="S%02dE%02d" % tuple(map(int, episode)) if episode else "",
                                ),
                            ),
                        ):
                            worker.recognize(player)
                        self.assertEqual(
                            [call.args[0] for call in search.call_args_list],
                            [provider for provider in calls if not (
                                source=="movie-tv" and provider=="tmdb-tv"
                            )],
                        )
                        if video:
                            self.assertEqual(
                                worker.get("auto", "window")["hit"].get("provider"),
                                expected,
                            )
            finally:
                worker.db.close()

    def test_default_dispatch_and_ambiguous_remakes(self):
        with tempfile.TemporaryDirectory() as directory:
            worker = Worker(Path(directory) / "db", "window", {})
            try:
                worker.db.execute(
                    "CREATE TABLE records(category TEXT,scope TEXT,value TEXT,PRIMARY KEY(category,scope))"
                )
                cases = [
                    (
                        "Interstellar.2014.1080p.mkv",
                        True,
                        {},
                        "wikidata",
                        "Interstellar",
                        [
                            dict(
                                id="Q1", kind="movie", name="Interstellar", year="2014"
                            ),
                            dict(
                                id="Q2", kind="movie", name="Interstellar", year="2024"
                            ),
                        ],
                        "Q1",
                    ),
                    (
                        "Severance_S01E02.mkv",
                        True,
                        {},
                        "tvmaze",
                        "Severance",
                        [
                            dict(id=7, kind="tv", name="Severance"),
                        ],
                        7,
                    ),
                    (
                        "Dune.Part.Two.2024.mkv",
                        True,
                        {},
                        "tmdb-movie",
                        "Dune Part Two (2024)",
                        [dict(id=9, kind="movie", name="Dune: Part Two", year="2024")],
                        9,
                    ),
                    (
                        "Track Title",
                        False,
                        {"artist": "Artist", "album": "Album"},
                        "musicbrainz",
                        "Track Title",
                        [
                            dict(
                                id="track",
                                kind="recording",
                                name="Track Title",
                                artist="Artist",
                                album="Album",
                            ),
                        ],
                        "track",
                    ),
                    (
                        "Interstellar.mkv",
                        True,
                        {},
                        "wikidata",
                        "Interstellar",
                        [
                            dict(
                                id="Q1", kind="movie", name="Interstellar", year="2014"
                            ),
                            dict(
                                id="Q2", kind="movie", name="Interstellar", year="2024"
                            ),
                        ],
                        None,
                    ),
                ]
                for session, (
                    label,
                    video,
                    tags,
                    source,
                    title,
                    hits,
                    expected,
                ) in enumerate(cases, 1):
                    player = dict(
                        source="auto",
                        session=session,
                        title=label,
                        allowed=True,
                        video=video,
                        **tags,
                    )
                    worker.put("player", "window", player)

                    def lookup(provider, *_args, **_kwargs):
                        if provider.startswith("tmdb-") and provider != source:
                            raise AccountError("Shared TMDB token unavailable")
                        return hits

                    with (
                        patch("backend.candidates", side_effect=lookup) as search,
                        patch(
                            "backend.details",
                            side_effect=lambda provider, hit, _, _throttle, episode, *args: dict(
                                hit, provider=provider,
                                numbering="S%02dE%02d" % tuple(map(int, episode)) if episode else "",
                            ),
                        ) as detail,
                    ):
                        worker.recognize(player)
                    self.assertEqual(search.call_args.args[:2], (source, title))
                    if source in ("wikidata", "tvmaze"):
                        preferred = "tmdb-movie" if source == "wikidata" else "tmdb-tv"
                        self.assertEqual(search.call_args_list[0].args[0], preferred)
                    self.assertEqual(
                        worker.get("auto", "window")["hit"].get("id"), expected
                    )
                    if source == "tvmaze":
                        self.assertEqual(detail.call_args.args[4], ("01", "02"))

                for session, player in enumerate(
                    [
                        dict(
                            title="https://host.example/signed?id=token",
                            remote=True,
                            allowed=True,
                        ),
                        dict(title="Interstellar", allowed=False),
                    ],
                    6,
                ):
                    player.update(source="auto", session=session, video=True)
                    worker.put("player", "window", player)
                    with patch("backend.candidates") as search:
                        worker.recognize(player)
                        search.assert_not_called()
            finally:
                worker.db.close()


class AccountTests(unittest.TestCase):
    def test_helper_releases_database_when_owner_is_killed(self):
        with tempfile.TemporaryDirectory() as directory:
            db_path = Path(directory) / "data.sqlite3"
            with contextlib.closing(sqlite3.connect(db_path)) as db, db:
                db.execute(
                    "CREATE TABLE records(category TEXT,scope TEXT,value TEXT,PRIMARY KEY(category,scope))"
                )
                db.executemany(
                    "INSERT INTO records VALUES(?,?,?)",
                    [
                        ("player", "test", '{"session":1}'),
                        (
                            "job",
                            "ready",
                            '{"window":"test","session":1,"op":"clear","category":"cache"}',
                        ),
                    ],
                )
            backend = (
                Path(__file__).resolve().parents[1]
                / "script-modules/mpv-rich-presence/backend.py"
            )
            supervisor = (
                "import os, subprocess, sys, time\n"
                "subprocess.Popen([sys.executable, '-B', sys.argv[1], sys.argv[2], "
                "'test', '{}', sys.argv[2]+'.conf', str(os.getpid())], "
                "stdout=sys.stdout, stderr=sys.stdout)\n"
                "time.sleep(60)\n"
            )
            owner = subprocess.Popen(
                [sys.executable, "-c", supervisor, str(backend), str(db_path)],
                stdout=subprocess.PIPE,
                stderr=subprocess.STDOUT,
            )
            try:
                deadline = time.monotonic() + 8
                with contextlib.closing(sqlite3.connect(db_path)) as db:
                    while time.monotonic() < deadline:
                        if db.execute(
                            "SELECT 1 FROM records WHERE category='response'"
                        ).fetchone():
                            break
                        time.sleep(0.05)
                    else:
                        self.fail("Account helper never opened the test database")
            finally:
                owner.kill()
                # The worker also inherited the pipe. EOF proves that it exited.
                owner.communicate(timeout=8)
            deadline = time.monotonic() + 4
            while True:
                try:
                    db_path.rename(db_path.with_name("closed.sqlite3"))
                    break
                except PermissionError as exc:
                    if (
                        getattr(exc, "winerror", None) != 32
                        or time.monotonic() >= deadline
                    ):
                        raise
                    time.sleep(0.05)

    def test_quiet_and_manual_list_refresh(self):
        with tempfile.TemporaryDirectory() as directory:
            worker = Worker(Path(directory) / "db", "window", {})
            try:
                worker.db.execute(
                    "CREATE TABLE records(category TEXT,scope TEXT,value TEXT,PRIMARY KEY(category,scope))"
                )
                worker.put("account", "current", {"id": 5, "generation": "test"})
                worker.put(
                    "player", "window", {"session": 7, "media": 18, "allowed": True}
                )
                job = {"op": "read", "account": "test", "session": 7, "media": 18}
                worker.notice_page = "AniList"
                with (
                    patch.object(worker, "credential", return_value="test"),
                    patch(
                        "backend.read_entry",
                        return_value=dict(id=3, media=18, progress=3, status="CURRENT", repeat=0),
                    ),
                    patch("backend.read_details", side_effect=AccountError("offline")),
                ):
                    worker.handle(dict(job, quiet=True))
                    response = worker.get("response", "window")
                    self.assertEqual(response["entry"]["progress"], 3)
                    self.assertNotIn("notice", response)
                    worker.handle(job)
                    response = worker.get("response", "window")
                    self.assertEqual(response["message"], "Progress refreshed.")
                    self.assertEqual(response["notice_page"], "AniList")
                    worker.handle(job)
                    self.assertNotEqual(
                        worker.get("response", "window")["notice"], response["notice"]
                    )
            finally:
                worker.db.close()

    def test_conflict_and_lost_response(self):
        row = dict(
            id=10,
            userId=1,
            mediaId=5,
            progress=6,
            status="CURRENT",
            repeat=0,
            updatedAt=1,
        )
        calls = []

        def transport(query, args, token):
            calls.append(args)
            if query.startswith("mutation"):
                self.assertEqual(args, {"id": 10, "progress": 7})
                row["progress"] = 7
                raise AccountError("timeout")
            return {"Page": {"mediaList": [dict(row)]}}

        base = dict(
            id=10,
            viewer=1,
            media=5,
            progress=6,
            status="CURRENT",
            repeat=0,
            updatedAt=1,
        )
        self.assertEqual(
            save_progress("dummy", base, 7, 12, lambda: None, transport)["progress"], 7
        )
        with self.assertRaises(AccountError):
            save_progress("dummy", base, 7, 12, lambda: None, transport)
        self.assertEqual(sum("progress" in c for c in calls), 1)

    def test_scoped_clear_and_stale_response(self):
        with tempfile.TemporaryDirectory() as temp:
            worker = Worker(Path(temp) / "db", "left", {})
            try:
                worker.db.execute(
                    "CREATE TABLE records(category TEXT,scope TEXT,value TEXT,PRIMARY KEY(category,scope))"
                )
                worker.put(
                    "player", "left", {"session": 1, "scope_path": "/private/show.mkv"}
                )
                worker.put(
                    "player",
                    "right",
                    {"session": 2, "scope_path": "/private-other/show.mkv"},
                )
                worker.put("exclude", "folder:/private", {"blocked": True})
                worker.put("cache", "art", {"url": "fixture"})
                worker.handle(
                    {
                        "op": "clear",
                        "category": "exclude",
                        "scope": "folder:/private",
                        "session": 1,
                    }
                )
                self.assertTrue(
                    worker.get("privacy", "file:/private/show.mkv")["block_lookup"]
                )
                self.assertEqual(
                    worker.get("privacy", "file:/private-other/show.mkv"), {}
                )
                self.assertEqual(worker.get("cache", "art"), {"url": "fixture"})
                worker.put("account", "current", {"id": 2, "generation": "new"})
                worker.expected = ("old", 1)
                worker.reply(entry={"viewer": 1, "progress": 7})
                self.assertNotIn("entry", worker.get("response", "left"))
            finally:
                worker.db.close()

    def test_disconnect_history_is_account_scoped(self):
        with tempfile.TemporaryDirectory() as directory:
            worker = Worker(Path(directory) / "db", "window", {})
            try:
                worker.db.execute(
                    "CREATE TABLE records(category TEXT,scope TEXT,value TEXT,PRIMARY KEY(category,scope))"
                )
                worker.put("player", "window", {"session": 1})
                for forget in (False, True):
                    other_account = {}
                    worker.put("account", "current", {"id": 1, "generation": "test"})
                    for category in (
                        "watch",
                        "history",
                        "skipped",
                        "entry",
                        "cycle",
                        "pending",
                    ):
                        for viewer in (1, 10):
                            worker.put(category, f"{viewer}/2", {"saved": True})
                        other_account[category] = worker.get(category, "10/2")
                    with patch.object(worker.vault, "forget"):
                        worker.handle(
                            {
                                "op": "disconnect",
                                "account": "test",
                                "session": 1,
                                "forget_history": forget,
                            }
                        )
                    self.assertEqual(worker.get("account", "current"), {})
                    for category in (
                        "watch",
                        "history",
                        "skipped",
                        "entry",
                        "cycle",
                        "pending",
                    ):
                        self.assertEqual(
                            bool(worker.get(category, "1/2")),
                            not forget and category != "pending",
                        )
                        self.assertEqual(worker.get(category, "10/2"), other_account[category])
            finally:
                worker.db.close()

    def test_disconnect_during_sample_does_not_restore_watch_data(self):
        with tempfile.TemporaryDirectory() as directory:
            worker = Worker(Path(directory) / "db", "window", {})
            try:
                worker.db.execute(
                    "CREATE TABLE records(category TEXT,scope TEXT,value TEXT,PRIMARY KEY(category,scope))"
                )
                worker.put("account", "current", {"id": 1, "generation": "test"})
                sample = dict(
                    session=1,
                    media=2,
                    episode="7",
                    watch_episode=True,
                    active=True,
                    speed=1,
                    seek=0,
                    tracking={"mode": "manual"},
                    wall=time.time() * 1000,
                )
                worker.put("player", "window", dict(sample, time=100, pos=100))
                worker.sample(credit_only=True)
                worker.put("player", "window", dict(sample, time=101, pos=101))
                transaction = worker.transaction

                @contextlib.contextmanager
                def disconnect_first():
                    worker.delete("account", "current")
                    with transaction():
                        yield

                with patch.object(worker, "transaction", disconnect_first):
                    worker.sample(credit_only=True)
                self.assertEqual(worker.get("watch", "1/2/7/0"), {})
            finally:
                worker.db.close()

    def test_two_processes(self):
        with tempfile.TemporaryDirectory() as directory:
            db = Path(directory) / "db"
            w = Worker(db, "parent", {})
            w.db.execute(
                "CREATE TABLE records(category TEXT,scope TEXT,value TEXT,PRIMARY KEY(category,scope))"
            )
            w.db.execute("CREATE TABLE writes(id INTEGER PRIMARY KEY)")
            w.put("account", "current", {"id": 1, "generation": "generation"})
            w.put(
                "fake",
                "entry",
                dict(
                    id=9,
                    userId=1,
                    mediaId=2,
                    progress=6,
                    status="CURRENT",
                    repeat=0,
                    updatedAt=0,
                ),
            )
            now = str(time.time())
            children = [
                subprocess.Popen(
                    [
                        sys.executable,
                        "-B",
                        str(Path(__file__).with_name("worker_processes.py")),
                        str(db),
                        window,
                        now,
                    ]
                )
                for window in ("a", "b")
            ]
            try:
                for child in children:
                    self.assertEqual(child.wait(timeout=12), 0)
                self.assertEqual(
                    w.db.execute("SELECT count(*) FROM writes").fetchone()[0], 1
                )
                self.assertAlmostEqual(w.get("watch", "1/2/7/0")["elapsed"], 1)
            finally:
                for child in children:
                    if child.poll() is None:
                        child.kill()
                        child.wait()
                w.db.close()

    def test_pause_without_repeated_samples_credits_the_same_time(self):
        # v2.5 stops rewriting the sample every second while paused. The helper must credit
        # exactly what it credited when paused samples kept arriving.
        def credited(paused_samples):
            with tempfile.TemporaryDirectory() as temp:
                worker = Worker(Path(temp) / "db", "a", {})
                try:
                    worker.db.execute(
                        "CREATE TABLE records(category TEXT,scope TEXT,value TEXT,PRIMARY KEY(category,scope))"
                    )
                    worker.put("account", "current", dict(id=1, generation="test"))
                    now = time.time()
                    timeline = [(t, t, True, 0) for t in range(6)]
                    timeline += [(t, 5, False, 1) for t in (range(6, 66) if paused_samples else [6])]
                    timeline += [(66, 5, True, 2)] + [(t, t - 61, True, 2) for t in range(67, 71)]
                    for t, pos, active, seek in timeline:
                        worker.put("player", "a", dict(
                            session=1, media=2, episode="7", watch_episode=True, active=active,
                            time=now + t, wall=(now + t) * 1000, pos=pos, speed=1, seek=seek,
                            tracking={"mode": "manual"}))
                        with patch("backend.time.time", return_value=now + t):
                            worker.sample()
                    return worker.get("watch", "1/2/7/0")["elapsed"]
                finally:
                    worker.db.close()

        before, after = credited(True), credited(False)
        self.assertAlmostEqual(before, 9)
        self.assertAlmostEqual(after, before)

    def test_elapsed(self):
        with tempfile.TemporaryDirectory() as temp:
            path = Path(temp) / "db"
            workers = [Worker(path, k, {}) for k in ["a", "b"]]
            a, b = workers
            a.db.execute(
                "CREATE TABLE records(category TEXT,scope TEXT,value TEXT,PRIMARY KEY(category,scope))"
            )
            try:
                a.put("account", "current", dict(id=1, generation="test"))
                now = time.time()
                for t, pos, active, seek in [
                    (0, 0, True, 0),
                    (1, 2, True, 0),
                    (2, 1260, True, 1),
                    (3, 1262, False, 1),
                    (4, 1262, True, 1),
                    (5, 1264, True, 1),
                ]:
                    if t == 2:
                        a.put("history", "1/2/7/0", {"progress": 7})
                    for w in workers:
                        w.put(
                            "player",
                            w.window,
                            dict(
                                session=1,
                                media=2,
                                episode="7",
                                watch_episode=True,
                                active=active,
                                time=now + t,
                                wall=(now + t) * 1000,
                                pos=pos,
                                speed=2,
                                seek=seek,
                                tracking={"mode": "manual"},
                            ),
                        )
                        from unittest.mock import patch

                        with patch("backend.time.time", return_value=now + t):
                            w.sample()
                watch = a.get("watch", "1/2/7/0")
                self.assertAlmostEqual(watch["elapsed"], 2)
                self.assertAlmostEqual(watch["first_watched"], now * 1000)
                self.assertAlmostEqual(watch["last_watched"], (now + 5) * 1000)
            finally:
                for w in workers:
                    w.db.close()

    def test_watch_time_during_blocked_account_operation(self):
        with tempfile.TemporaryDirectory() as directory:
            path = Path(directory) / "db"
            control = Worker(path, "window", {})
            control.db.execute(
                "CREATE TABLE records(category TEXT,scope TEXT,value TEXT,PRIMARY KEY(category,scope))"
            )
            control.put("account", "current", dict(id=1, generation="test"))
            sample = dict(
                session=1,
                media=2,
                episode="7",
                watch_episode=True,
                active=True,
                speed=2,
                seek=0,
                tracking={"mode": "manual"},
            )
            control.put(
                "player",
                "window",
                dict(sample, time=1000, pos=0, wall=time.time() * 1000),
            )
            stop = threading.Event()
            entered = threading.Event()

            def run():
                worker = Worker(path, "window", {})

                def blocked_request():
                    entered.set()
                    stop.wait(8)

                worker.operations = blocked_request
                worker.run()

            thread = threading.Thread(target=run)
            thread.start()
            try:
                self.assertTrue(entered.wait(2))
                time.sleep(0.3)
                for step in range(1, 4):
                    control.put(
                        "player",
                        "window",
                        dict(
                            sample,
                            time=1000 + step,
                            pos=step * 2,
                            wall=time.time() * 1000,
                        ),
                    )
                    deadline = time.monotonic() + 2
                    while (
                        time.monotonic() < deadline
                        and control.get("watch", "1/2/7/0").get("end", 0) < 1000 + step
                    ):
                        time.sleep(0.02)
                self.assertAlmostEqual(control.get("watch", "1/2/7/0")["elapsed"], 3)
            finally:
                stop.set()
                thread.join(3)
                control.db.close()


class TrackingTests(unittest.TestCase):
    def setUp(self):
        directory = tempfile.TemporaryDirectory()
        self.addCleanup(directory.cleanup)
        self.worker = Worker(Path(directory.name) / "db", "window", {})
        self.addCleanup(self.worker.db.close)
        self.worker.db.execute(
            "CREATE TABLE records(category TEXT,scope TEXT,value TEXT,PRIMARY KEY(category,scope))"
        )
        self.worker.step_pause = 0
        self.account = dict(id=1, generation="fixture")
        self.worker.put("account", "current", self.account)
        self.player = dict(
            session=1,
            media=195604,
            episode="4",
            total=12,
            watch_episode=True,
            watch=True,
            allowed=True,
            active=True,
            tracking={"mode": "auto", "threshold": 15},
        )
        self.row = dict(
            id=9,
            userId=1,
            mediaId=195604,
            progress=3,
            status="CURRENT",
            repeat=0,
            updatedAt=1,
        )
        self.mutations = []
        self.extras = dict(startedAt={"year": None, "month": None, "day": None},
                           completedAt={"year": None, "month": None, "day": None}, score=0)
        self.before_final_read = None
        self.lose_response = False
        patches = (
            patch.object(self.worker, "credential", return_value="fixture"),
            patch("backend.read_entry", side_effect=self.read),
            patch("backend.save_progress", side_effect=self.save),
            patch("backend.read_extras", side_effect=lambda token, entry: read_extras(token, entry, self.transport)),
            patch("backend.save_extras", side_effect=lambda token, entry, **kw: save_extras(token, entry, self.transport, **kw)),
            patch("backend.save_entry", side_effect=lambda *args: save_entry(*args, call=self.transport)),
            patch("backend.read_details", side_effect=lambda *args: read_details(*args, call=self.transport)),
        )
        for mock in patches:
            mock.start()
            self.addCleanup(mock.stop)

    def transport(self, query, args, _token):
        if "Viewer{id mediaListOptions" in query:
            return {"Viewer": {"id": 1, "mediaListOptions": {"scoreFormat": "POINT_10"}}, "Media": {},
                    "MediaList": dict(self.extras, id=self.row["id"], raw=self.extras["score"])}
        if query.startswith("query($id"):
            return {"MediaList": dict(self.extras, id=self.row["id"])}
        if query.startswith("mutation") and "progress" not in args:
            self.mutations.append(args)
            self.extras.update({k: v for k, v in args.items() if k in ("startedAt", "completedAt")})
            if "scoreRaw" in args:
                self.extras["score"] = args["scoreRaw"]
            self.row["updatedAt"] += 1
            return {"SaveMediaListEntry": dict(self.row, raw=self.extras["score"])}
        if query.startswith("mutation"):
            self.mutations.append(args)
            if self.row["id"] is None:
                self.row["id"] = 10
            self.row = dict(
                self.row,
                **{
                    k: v
                    for k, v in args.items()
                    if k in ("progress", "status", "repeat")
                },
            )
            if getattr(self, "episodes", None) and self.row["progress"] == self.episodes:
                # AniList completes an entry by itself when progress reaches the episode count.
                self.row["status"] = "COMPLETED"
            self.row["updatedAt"] += 1
            if self.lose_response:
                raise AccountError("timeout")
            return {"SaveMediaListEntry": self.row}
        return {"Page": {"mediaList": [self.row] if self.row["id"] else []}}

    def read(self, token, viewer, media):
        return read_entry(token, viewer, media, self.transport)

    def save(self, token, base, target, total, valid, **options):
        if self.before_final_read:
            self.before_final_read()
        return save_progress(
            token, base, target, total, valid, self.transport, **options
        )

    def publish(self):
        self.player["wall"] = time.time() * 1000
        self.worker.put("player", "window", self.player)

    def propose(self, elapsed=900):
        self.publish()
        key = self.worker.cycle(self.account, self.player)
        self.worker.put("watch", key, dict(elapsed=elapsed))
        self.worker.propose(self.account, self.player)
        return self.worker.get("pending", self.worker.cycle(self.account, self.player))

    def accept(self, proposal, keep_status=False):
        self.worker.handle(
            dict(
                op="accept",
                account=self.account["generation"],
                session=self.player["session"],
                media=self.player["media"],
                proposal=proposal["key"],
                keep_status=keep_status,
            )
        )


    def test_pending_updates_survive_reconnecting_the_same_user(self):
        self.worker.settings = {"broker": "https://login.example.org"}
        mine = dict(key="1/195604/5", media=195604, episode=5, account="fixture")
        theirs = dict(key="2/195604/5", media=195604, episode=5, account="someone-else")
        self.worker.put("pending", mine["key"], mine)
        self.worker.put("pending", theirs["key"], theirs)

        def sign_in(client_id, valid, **kw):
            kw["connect"]("token", {"id": 1, "name": "Viewer"})

        with patch("backend.authorize", side_effect=sign_in):
            self.worker.handle(dict(op="connect", account="fixture", session=0, session_only=True))
        generation = self.worker.get("account", "current")["generation"]
        self.assertNotEqual(generation, "fixture")
        self.assertEqual(self.worker.get("pending", mine["key"])["account"], generation)
        self.assertEqual(self.worker.get("pending", theirs["key"])["account"], "someone-else")
    def test_clear_watch_rearms_ask_for_same_episode_and_session(self):
        self.player["tracking"]["mode"] = "ask"
        first = self.propose()
        key = first["key"]
        self.worker.put("skipped", key, {"skip": True})
        self.worker.put("watch", "2/195604/4/0", {"elapsed": 900})
        self.worker.handle(
            dict(op="clear", category="watch", scope=key, session=1, account="fixture")
        )
        for category in ("watch", "pending", "skipped"):
            self.assertEqual(self.worker.get(category, key), {})
        self.assertEqual(self.worker.get("watch", "2/195604/4/0")["elapsed"], 900)
        self.assertFalse(self.propose(elapsed=899))
        second = self.propose()
        self.assertEqual(second["key"], first["key"])
        self.assertNotEqual(second["revision"], first["revision"])
        with self.assertRaisesRegex(AccountError, "expired"):
            self.worker.handle(
                dict(
                    op="skip",
                    account="fixture",
                    session=1,
                    proposal=key,
                    revision=first["revision"],
                )
            )
        self.assertEqual(self.worker.get("pending", key), second)

    def test_reset_restores_defaults_and_leaves_player_active(self):
        self.publish()
        self.worker.put("privacy", "global", {"mode": "hidden", "block_lookup": True})
        self.worker.put("sources", "global", {"source": "movie"})
        self.worker.handle(dict(op="reset", session=1, account="fixture"))
        for category, scope in (
            ("account", "current"),
            ("privacy", "global"),
            ("sources", "global"),
        ):
            self.assertEqual(self.worker.get(category, scope), {})
        self.assertEqual(self.worker.get("player", "window")["session"], 1)
        self.assertTrue(self.worker.get("generation", "cache"))
        self.assertTrue(self.worker.get("generation", "data"))

    def test_auto_uses_resolved_episode_and_rejects_saved_time_for_unclear_numbering(
        self,
    ):
        self.player["watch_episode"] = False
        self.assertFalse(self.propose())
        self.assertEqual(self.mutations, [])
        self.player["watch_episode"] = True
        self.assertFalse(self.propose(899))
        self.assertEqual(self.mutations, [])
        self.assertFalse(self.propose())
        self.assertEqual(self.mutations, [{"id": 9, "progress": 4}])
        self.assertFalse(self.propose())
        self.assertEqual(len(self.mutations), 1)

    def test_watched_film_is_offered_and_saved_as_completed(self):
        self.player.update(media=153658, episode="1", total=1)
        self.player["tracking"]["mode"] = "ask"
        for status, entry in (("PLANNING", 9), (None, None)):
            with self.subTest(status=status):
                self.row.update(id=entry, mediaId=153658, progress=0, status=status)
                for category in ("pending", "history", "watch", "entry"):
                    self.worker.delete(category, "1/153658/1/0" if category != "entry" else "1/153658")
                self.worker.tracking_probe = None
                proposal = self.propose()
                self.assertEqual((proposal["episode"], proposal["status"], proposal["total"]), (1, "COMPLETED", 1))
                self.accept(proposal)
                self.assertEqual((self.row["progress"], self.row["status"]), (1, "COMPLETED"))

    def test_auto_rechecks_resolution_after_remote_read(self):
        def invalidate():
            self.player["watch_episode"] = False
            self.publish()

        self.before_final_read = invalidate
        with self.assertRaisesRegex(AccountError, "matched episode"):
            self.propose()
        self.assertEqual(self.mutations, [])

    def test_resume_off_requires_time_from_the_current_window_and_session(self):
        self.player["tracking"]["resume"] = False
        self.publish()
        key = self.worker.cycle(self.account, self.player)
        for owner, session in (("old-window", 1), ("window", 0)):
            self.worker.put(
                "watch", key, dict(elapsed=900, owner=owner, session=session)
            )
            self.worker.propose(self.account, self.player)
            self.assertEqual(self.mutations, [])
        self.worker.put("watch", key, dict(elapsed=900, owner="window", session=1))
        self.worker.propose(self.account, self.player)
        self.assertEqual(self.mutations, [{"id": 9, "progress": 4}])

    def test_auto_rejects_an_episode_offset_change_within_the_same_file(self):
        def change_episode():
            self.player["episode"] = "5"
            self.publish()

        self.before_final_read = change_episode
        with self.assertRaisesRegex(AccountError, "matched episode"):
            self.propose()
        self.assertEqual(self.mutations, [])

    def test_ask_mode_reviews_a_consecutive_episode(self):
        self.player["tracking"]["mode"] = "ask"
        proposal = self.propose()
        self.assertEqual(proposal["episode"], 4)
        self.assertIsNone(proposal["status"])
        self.assertTrue(proposal["needs_review"])
        self.assertEqual(self.mutations, [])
        self.player["active"] = False
        self.publish()
        self.accept(proposal)
        self.assertEqual(self.mutations, [{"id": 9, "progress": 4}])

    def test_other_statuses_offer_watching_and_allow_keeping_the_status(self):
        for status in ("PLANNING", "PAUSED", "DROPPED", "COMPLETED", None):
            with self.subTest(status=status):
                self.worker.db.execute(
                    "DELETE FROM records WHERE category NOT IN ('account','player')"
                )
                self.worker.tracking_probe = None
                self.mutations.clear()
                self.row.update(id=9 if status else None, progress=3, status=status)
                proposal = self.propose()
                self.assertEqual(proposal["status"], "CURRENT")
                self.assertEqual(self.mutations, [])
                keep = status == "DROPPED"
                self.accept(proposal, keep_status=keep)
                expected = {"id": 9 if status else 195604, "progress": 4}
                if not keep:
                    expected["status"] = "CURRENT"
                if status:
                    self.assertEqual(self.mutations, [expected])
                else:
                    # A new entry starts at 0, so episodes 1 to 4 are recorded one at a time.
                    self.assertEqual(self.mutations, [{"id": 195604, "progress": 1, "status": "CURRENT"}] +
                                     [{"id": 10, "progress": n, "status": "CURRENT"} for n in (2, 3, 4)])

    def pending_job(self, op, proposal, **fields):
        self.worker.handle(dict(op=op, account=self.account["generation"], session=self.player["session"],
                                proposal=proposal["key"], **fields))
        return self.worker.get("pending", proposal["key"])

    def stop_playback(self):
        self.player.update(session=7, media=1, episode="", watch_episode=False, active=False)
        self.publish()

    def test_dates_fill_only_what_anilist_lacks(self):
        today = {"year": 2026, "month": 12, "day": 9}
        day = datetime.date(2026, 12, 9)
        empty = {"startedAt": {"year": None}, "completedAt": {"year": None}}
        self.assertEqual(plan_dates({"progress": 1, "status": "CURRENT"}, empty, day), {"startedAt": today})
        self.assertEqual(plan_dates({"progress": 12, "status": "COMPLETED"}, empty, day),
                         {"startedAt": today, "completedAt": today})
        self.assertEqual(plan_dates({"progress": 0, "status": "PLANNING"}, empty, day), {})
        kept = {"startedAt": {"year": 2020, "month": 1, "day": 2}, "completedAt": {"year": 2021}}
        self.assertEqual(plan_dates({"progress": 12, "status": "COMPLETED"}, kept, day), {})

    def test_dates_and_scores_stay_off_until_turned_on(self):
        self.player["tracking"]["mode"] = "ask"
        self.accept(self.propose())
        self.assertEqual(self.mutations, [{"id": 9, "progress": 4}])

    def test_start_date_is_set_once_and_the_next_update_still_goes_through(self):
        self.worker.put("anilist-updates", "global", {"dates": True})
        self.player["tracking"]["mode"] = "ask"
        self.accept(self.propose())
        today = datetime.date.today()
        started = {"year": today.year, "month": today.month, "day": today.day}
        self.assertEqual(self.mutations, [{"id": 9, "progress": 4}, {"id": 9, "startedAt": started}])
        # Setting the date moved updatedAt. The cached entry must follow, or episode 5 would conflict.
        self.mutations.clear()
        self.player["episode"] = "5"
        self.accept(self.propose())
        self.assertEqual(self.mutations, [{"id": 9, "progress": 5}])

    def test_completion_sets_the_finish_date_and_asks_for_a_score(self):
        self.worker.put("anilist-updates", "global", {"dates": True, "score_prompt": True})
        self.extras["startedAt"] = {"year": 2025, "month": 5, "day": 1}
        self.row.update(progress=11)
        self.episodes = 12
        self.player.update(episode="12", tracking={"mode": "ask", "threshold": 15})
        self.accept(self.propose())
        self.assertEqual(self.mutations[0], {"id": 9, "progress": 12})
        self.assertEqual(list(self.mutations[1]), ["id", "completedAt"])
        self.assertEqual(self.extras["startedAt"]["year"], 2025)
        self.assertIn("Choose a score", self.worker.get("response", "window").get("message", ""))
        self.mutations.clear()
        self.worker.handle(dict(op="score", score=8, account="fixture", session=1, media=195604))
        self.assertEqual(self.mutations, [{"id": 9, "scoreRaw": 80}])
        self.assertEqual(self.worker.get("account", "current")["score_format"], "POINT_10")
        with self.assertRaises(AccountError):
            self.worker.handle(dict(op="score", score=11, account="fixture", session=1, media=195604))

    def test_steps_cover_every_skipped_episode(self):
        self.assertEqual(step_targets(1, 4, None), [2, 3, 4])
        self.assertEqual(step_targets(3, 4, "CURRENT"), [4])
        self.assertEqual(step_targets(12, 1, "REPEATING"), [1])
        self.assertEqual(step_targets(5, 3, None), [3])

    def test_a_gap_is_sent_one_episode_at_a_time(self):
        self.player["tracking"]["mode"] = "ask"
        self.row["progress"] = 1
        proposal = self.propose()
        self.accept(proposal)
        self.assertEqual(self.mutations, [{"id": 9, "progress": n} for n in (2, 3, 4)])
        for episode in (2, 3, 4):
            self.assertEqual(self.worker.get("history", f"1/195604/{episode}/0")["progress"], episode)
        self.assertFalse(self.worker.get("pending", proposal["key"]))
        self.assertFalse(self.worker.get("write-intent", "1/195604"))

    def test_stepping_can_be_turned_off(self):
        self.worker.put("anilist-updates", "global", {"step": False})
        self.player["tracking"]["mode"] = "ask"
        self.row["progress"] = 1
        self.accept(self.propose())
        self.assertEqual(self.mutations, [{"id": 9, "progress": 4}])

    def test_a_failed_step_keeps_the_rest_for_review(self):
        self.player["tracking"]["mode"] = "ask"
        self.row["progress"] = 1
        proposal = self.propose()
        transport = self.transport

        def fail_third(query, args, token):
            if query.startswith("mutation") and args["progress"] == 3:
                raise AccountError("AniList rate limit reached. Try again later.")
            return transport(query, args, token)

        self.transport = fail_third
        with self.assertRaisesRegex(AccountError, "AniList is at episode 2"):
            self.accept(proposal)
        left = self.worker.get("pending", proposal["key"])
        self.assertEqual((left["before"], left["base"]["progress"], left["episode"]), (2, 2, 4))
        self.assertNotEqual(left["revision"], proposal["revision"])

    def test_a_rate_limited_step_waits_and_continues(self):
        self.player["tracking"]["mode"] = "ask"
        self.row["progress"] = 1
        proposal = self.propose()
        transport, refused = self.transport, []

        def limit_once(query, args, token):
            if query.startswith("mutation") and args["progress"] == 3 and not refused:
                refused.append(True)
                raise RateLimited(1)
            return transport(query, args, token)

        self.transport = limit_once
        self.accept(proposal)
        self.assertEqual(refused, [True])
        self.assertEqual(self.mutations, [{"id": 9, "progress": n} for n in (2, 3, 4)])
        self.assertFalse(self.worker.get("write-intent", "1/195604"))

    def test_cancel_stops_between_steps_and_keeps_the_rest(self):
        self.player["tracking"]["mode"] = "ask"
        self.row["progress"] = 1
        proposal = self.propose()
        transport, seen = self.transport, []

        def cancel_after_first(query, args, token):
            if query.startswith("mutation"):
                seen.append(self.worker.get("step-progress", "window"))
                self.worker.put("step-cancel", "window", {"time": 1})
            return transport(query, args, token)

        self.transport = cancel_after_first
        with self.assertRaisesRegex(AccountError, "AniList is at episode 2. Stopped by Cancel"):
            self.accept(proposal)
        self.assertEqual((seen[0]["step"], seen[0]["target"]), (2, 4))
        self.assertEqual(self.mutations, [{"id": 9, "progress": 2}])
        self.assertEqual(self.worker.get("pending", proposal["key"])["before"], 2)
        self.assertFalse(self.worker.get("step-progress", "window") or self.worker.get("step-cancel", "window"))

    def test_a_pending_update_applies_from_the_list_without_playback(self):
        self.player["tracking"]["mode"] = "ask"
        proposal = self.propose()
        self.assertEqual((proposal["total"], proposal["rewatch"]), (12, False))
        self.stop_playback()
        with self.assertRaisesRegex(AccountError, "Review now"):
            self.pending_job("apply-pending", proposal, revision=proposal["revision"])
        checked = self.pending_job("check-pending", proposal)
        self.assertEqual(checked["review"]["state"], "ready")
        self.pending_job("apply-pending", checked, revision=checked["revision"])
        self.assertEqual(self.mutations, [{"id": 9, "progress": 4}])
        self.assertFalse(self.worker.get("pending", proposal["key"]))
        self.assertEqual(self.worker.get("history", proposal["key"])["progress"], 4)

    def test_an_update_already_on_anilist_is_labelled_or_removed(self):
        self.player["tracking"]["mode"] = "ask"
        proposal = self.propose()
        self.stop_playback()
        self.row.update(progress=6, updatedAt=5)
        checked = self.pending_job("check-pending", proposal)
        self.assertEqual(checked["review"], dict(checked["review"], state="done", progress=6))
        with self.assertRaisesRegex(AccountError, "Review now"):
            self.pending_job("apply-pending", checked, revision=checked["revision"])
        self.worker.put("anilist-updates", "global", {"already_done": "remove"})
        self.assertFalse(self.pending_job("check-pending", checked))
        self.assertEqual(self.mutations, [])

    def test_a_changed_entry_is_rebuilt_or_marked_as_a_conflict(self):
        self.player["tracking"]["mode"] = "ask"
        proposal = self.propose()
        self.stop_playback()
        self.row.update(progress=2, status="PAUSED", updatedAt=5)
        self.worker.put("anilist-updates", "global", {"changed": "conflict"})
        conflict = self.pending_job("check-pending", proposal)
        self.assertEqual(conflict["review"]["state"], "conflict")
        self.worker.put("anilist-updates", "global", {})
        rebuilt = self.pending_job("check-pending", conflict)
        self.assertEqual((rebuilt["before"], rebuilt["status"], rebuilt["review"]["rebuilt"]), (2, "CURRENT", True))
        self.pending_job("apply-pending", rebuilt, revision=rebuilt["revision"])
        self.assertEqual(self.mutations, [{"id": 9, "progress": 3, "status": "CURRENT"},
                                          {"id": 9, "progress": 4, "status": "CURRENT"}])

    def test_only_the_newest_update_for_an_anime_applies(self):
        self.player["tracking"]["mode"] = "ask"
        older = self.propose()
        self.player.update(session=2, episode="5")
        newer = self.propose()
        self.stop_playback()
        older = self.pending_job("check-pending", older)
        with self.assertRaisesRegex(AccountError, "newest"):
            self.pending_job("apply-pending", older, revision=older["revision"])
        newer = self.pending_job("check-pending", newer)
        self.pending_job("apply-pending", newer, revision=newer["revision"])
        self.assertEqual(self.mutations, [{"id": 9, "progress": 4}, {"id": 9, "progress": 5}])
        self.assertFalse(self.worker.get("pending", older["key"]))

    def test_progress_gap_and_remote_change_both_require_review(self):
        self.row["progress"] = 1
        proposal = self.propose()
        self.assertEqual(proposal["before"], 1)
        self.assertEqual(self.mutations, [])
        self.row.update(progress=2, updatedAt=2)
        with self.assertRaisesRegex(AccountError, "progress changed"):
            self.accept(proposal)
        self.assertEqual(self.mutations, [])
        self.assertFalse(self.worker.get("pending", proposal["key"]))

    def test_keeping_a_status_allows_later_auto_updates_until_status_changes(self):
        self.row["status"] = "PAUSED"
        self.accept(self.propose(), keep_status=True)
        self.player.update(session=2, episode="5")
        self.assertFalse(self.propose())
        self.assertEqual(
            self.mutations, [{"id": 9, "progress": 4}, {"id": 9, "progress": 5}]
        )
        self.assertEqual(self.row["status"], "PAUSED")
        self.row.update(status="DROPPED", updatedAt=8)
        self.player.update(session=3, episode="6")
        self.assertEqual(self.propose()["status"], "CURRENT")
        self.assertEqual(len(self.mutations), 2)

    def test_completed_entry_starts_rewatch_with_fresh_time_and_explicit_approval(self):
        self.row.update(status="COMPLETED", progress=12, repeat=2)
        self.player["episode"] = "1"
        self.player["tracking"]["rewatch"] = True
        self.worker.put("history", "1/195604/1/0", {"progress": 1})
        self.assertFalse(self.propose())
        self.assertEqual(self.worker.cycle(self.account, self.player), "1/195604/1/1")
        self.assertFalse(self.propose(899))
        proposal = self.propose()
        self.assertTrue(proposal["start_rewatch"])
        self.assertEqual(proposal["status"], "REPEATING")
        self.assertEqual(self.mutations, [])
        self.accept(proposal)
        self.assertEqual(
            self.mutations, [{"id": 9, "progress": 1, "status": "REPEATING"}]
        )
        self.assertEqual(self.row["repeat"], 2)
        self.assertEqual(self.worker.cycle(self.account, self.player), "1/195604/1/1")

    def test_remote_rewatch_advances_and_finishes_once_after_a_lost_response(self):
        self.row.update(status="REPEATING", progress=3, repeat=2)
        self.worker.put("history", "1/195604/4/0", {"progress": 4})
        self.assertFalse(self.propose())
        self.assertEqual(self.worker.cycle(self.account, self.player), "1/195604/4/1")
        self.assertFalse(self.propose())
        self.assertEqual(self.mutations, [{"id": 9, "progress": 4}])
        self.assertEqual(self.row["status"], "REPEATING")
        self.row.update(progress=11, updatedAt=5)
        self.player.update(session=2, episode="12")
        self.lose_response = True
        self.assertFalse(self.propose())
        self.assertEqual(
            self.mutations[-1],
            {"id": 9, "progress": 12, "status": "COMPLETED", "repeat": 3},
        )
        self.assertFalse(self.propose())
        self.assertEqual(len(self.mutations), 2)

    def test_paused_rewatch_resumes_without_completing_an_unknown_total(self):
        self.row.update(status="REPEATING", progress=3, repeat=2)
        self.player["total"] = 0
        self.assertFalse(self.propose())
        self.row.update(status="PAUSED", updatedAt=2)
        self.player["session"] = 2
        proposal = self.propose()
        self.assertEqual(proposal["status"], "REPEATING")
        self.assertIsNone(proposal["repeat_count"])
        self.accept(proposal)
        self.assertEqual(
            self.mutations, [{"id": 9, "progress": 4, "status": "REPEATING"}]
        )
        self.assertEqual(self.row["repeat"], 2)

    def test_interrupted_auto_write_reconciles_without_a_second_mutation(self):
        with patch.object(self.worker, "finish_write", side_effect=sqlite3.OperationalError("fixture")):
            with self.assertRaises(sqlite3.OperationalError):
                self.propose()
        scope = "1/195604"
        intent = self.worker.get("write-intent", scope)
        self.assertTrue(intent)
        self.assertEqual(self.row["progress"], 4)
        result = self.worker.recover_write(self.account, scope, intent)
        self.assertEqual(result["progress"], 4)
        self.assertFalse(self.worker.get("write-intent", scope))
        self.assertTrue(self.worker.get("history", intent["key"]))
        self.assertEqual(self.mutations, [{"id": 9, "progress": 4}])

    def test_unique_coverage_counts_replayed_footage_once(self):
        self.player["tracking"] = dict(mode="manual", coverage=True)
        for tick, pos, seek in ((1,0,0),(2,2,0),(3,0,1),(4,2,1)):
            self.player.update(time=tick,pos=pos,seek=seek,speed=2)
            self.publish()
            self.worker.sample()
        watch = self.worker.get("watch",self.worker.cycle(self.account,self.player))
        self.assertEqual(watch["elapsed"],2)
        self.assertEqual(watch["coverage"],2)

    def test_completed_cleanup_requires_final_playback_and_remote_confirmation(self):
        scope,final="1/195604","1/195604/12/0"
        self.player.update(episode="12",tracking={"mode":"manual"})
        self.publish()
        now=time.time()
        self.worker.put("watch",final,{"elapsed":900,"last_watched":(now-1)*1000,"position":1100})
        self.worker.put("history",scope+"/1/0",{"progress":1})
        self.worker.put("watch","2/195604/12/0",{"elapsed":900})
        self.worker.put("match","folder:/fixture",{"id":195604})
        event=dict(account=self.account["generation"],media=195604,total=12,time=now,
                   duration=1400,threshold=15,session=self.player["session"])
        self.row.update(progress=12,status="COMPLETED")
        self.worker.put("watch-eof","window",event)
        self.worker.finish_watched_episode()
        self.assertTrue(self.worker.get("watch",final),"Seeking to the end cleared history")
        self.worker.put("watch",final,{"elapsed":900,"last_watched":(now-1)*1000,"position":1399})
        self.worker.put("watch-eof","window",event)
        self.row["status"]="CURRENT"
        self.worker.finish_watched_episode()
        self.assertTrue(self.worker.get("watch",final))
        self.row["status"]="COMPLETED"
        self.worker.handle(dict(op="read",account=self.account["generation"],session=self.player["session"],media=195604))
        self.assertFalse(self.worker.get("watch",final))
        self.assertFalse(self.worker.get("history",scope+"/1/0"))
        self.assertTrue(self.worker.get("watch","2/195604/12/0"))
        self.assertTrue(self.worker.get("match","folder:/fixture"))
        self.assertTrue(self.worker.completed_in_window(scope,self.player))
        self.assertFalse(self.worker.completed_in_window(scope,dict(self.player,session=999)))

    def test_completion_cleanup_waits_for_rewatch_to_be_saved(self):
        scope="1/195604"
        self.worker.put("watch-finished",scope,dict(total=12,rewatch=True,repeat=2,time=time.time()))
        self.worker.put("watch",scope+"/12/1",{"elapsed":900})
        with self.worker.transaction():
            self.assertFalse(self.worker.clear_completed_watch(scope,dict(status="COMPLETED",progress=12,repeat=2)))
            self.assertTrue(self.worker.clear_completed_watch(scope,dict(status="COMPLETED",progress=12,repeat=3)))
        self.assertFalse(self.worker.get("watch",scope+"/12/1"))

    def test_retention_keeps_active_cycles_and_unresolved_writes(self):
        old=time.time()-100*86400
        for key in ("1/10/1/0","1/10/2/1","1/11/1/0","1/12/1/0","1/13/1/0"):
            self.worker.put("watch",key,{"last_watched":old*1000})
        self.worker.put("watch","1/10/3/1",{"last_watched":time.time()*1000})
        self.worker.put("history","1/11/1/0",{"activity":old,"progress":1})
        self.worker.put("cycle","1/11",{"number":0,"activity":old})
        self.worker.put("pending","1/10/1/0",{"activity":old})
        self.worker.put("write-intent","1/12",{"unresolved":True})
        self.worker.put("watch-retention","global",{"months":0})
        self.worker.sweep_watch(force=True)
        self.assertTrue(self.worker.get("watch","1/11/1/0"))
        self.worker.delete("watch-retention","global")
        self.worker.sweep_watch(force=True)
        for category,key in (("watch","1/10/1/0"),("pending","1/10/1/0"),("cycle","1/11"),("history","1/11/1/0"),("watch","1/13/1/0")):
            self.assertFalse(self.worker.get(category,key),key)
        self.assertTrue(self.worker.get("watch","1/10/2/1"))
        self.assertTrue(self.worker.get("watch","1/12/1/0"))

    def test_a_customized_high_contrast_theme_imports_whole(self):
        theme={"preset":"custom","background":"000000","accent":"FF8800","opacity":100,"blur":False,
               "strength":6,"contrast":True}
        self.worker.put("panel-theme","global",theme)
        path=self.worker.directory/"settings.json"
        export_settings(self.worker.db,str(path))
        self.worker.delete("panel-theme","global")
        with self.worker.transaction():
            count,notes=import_settings(self.worker.db,str(path))
        self.assertEqual(notes,[])
        self.assertEqual(self.worker.get("panel-theme","global"),theme)

    def test_settings_transfer_round_trips_through_v2_0(self):
        older=Worker(":memory:","legacy",{})
        self.addCleanup(older.db.close)
        older.db.execute("CREATE TABLE records(category TEXT, scope TEXT, value TEXT, PRIMARY KEY(category,scope))")
        self.worker.put("appearance","folder:/Anime",{"anime_layout":{"preset":"clean"}})
        theme={"preset":"custom","strength":32,"method":"gaussian","opacity":87}
        self.worker.put("panel-theme","global",theme)
        self.worker.put("watch-retention","global",{"months":2})
        self.worker.put("watch","1/195604/4/0",{"elapsed":900})
        path=self.worker.directory/"settings.json"
        self.assertEqual(export_settings(self.worker.db,str(path)),3)
        self.assertNotIn("account",{row["category"] for row in json.loads(path.read_text())["records"]})
        with older.transaction():
            count,notes=import_settings(older.db,str(path),legacy=True)
        self.assertEqual((count,notes),(2,["panel-theme.method","panel-theme.strength","watch-retention.months"]))
        self.assertEqual(older.get("panel-theme","global"),{"preset":"custom","opacity":87})
        self.worker.delete("panel-theme","global")
        path.unlink()
        export_settings(older.db,str(path))
        with self.worker.transaction():
            self.assertEqual(import_settings(self.worker.db,str(path)),(3,[]))
        self.assertEqual(self.worker.get("panel-theme","global"),theme)
        self.assertEqual(self.worker.get("watch","1/195604/4/0")["elapsed"],900)
        with self.assertRaisesRegex(ValueError,"already exists"):
            export_settings(self.worker.db,str(path))

    def test_button_slots_transfer_and_wait_for_older_targets(self):
        slots=[{"site":"lastfm","fallback":"provider"},{"site":"custom","label":"Find {title}","url":"https://example.com/?q={title}"}]
        self.worker.put("appearance","global",{"button":False,"recording_layout":{"button_slots":slots}})
        path=self.worker.directory/"buttons.json"
        export_settings(self.worker.db,str(path))
        for target,expected in (((2,2),["appearance.recording_layout"]),((2,3),[])):
            older=Worker(":memory:","older",{})
            self.addCleanup(older.db.close)
            older.db.execute("CREATE TABLE records(category TEXT, scope TEXT, value TEXT, PRIMARY KEY(category,scope))")
            with older.transaction():
                self.assertEqual(import_settings(older.db,str(path),target=target),(1,expected))
            layout=older.get("appearance","global").get("recording_layout")
            self.assertEqual(layout,None if expected else {"button_slots":slots})
        bad=self.worker.directory/"bad-buttons.json"
        bad.write_text(json.dumps({"format":"mpv-rich-presence-settings","version":1,"records":[dict(
            category="appearance",scope="global",value={"button_slots":[{"site":"custom","fallback":"custom"}]})]}),encoding="utf-8")
        with self.worker.transaction():
            self.assertEqual(import_settings(self.worker.db,str(bad)),(0,["appearance.button_slots"]))

    def test_high_contrast_theme_waits_for_older_targets(self):
        self.worker.put("panel-theme","global",{"preset":"contrast"})
        path=self.worker.directory/"theme.json"
        export_settings(self.worker.db,str(path))
        for target,expected in (((2,5),["panel-theme.preset"]),((2,6),[])):
            older=Worker(":memory:","older",{})
            self.addCleanup(older.db.close)
            older.db.execute("CREATE TABLE records(category TEXT, scope TEXT, value TEXT, PRIMARY KEY(category,scope))")
            with older.transaction():
                self.assertEqual(import_settings(older.db,str(path),target=target)[1],expected)

    def test_v27_settings_wait_for_older_targets(self):
        self.worker.put("appearance","global",{"button_slots":[{"site":"anilist"},{"site":"lastfm-profile"}]})
        self.worker.put("anilist-updates","global",{"step":False,"changed":"conflict"})
        path=self.worker.directory/"v27.json"
        export_settings(self.worker.db,str(path))
        for target,expected in (((2,6),["anilist-updates.changed","anilist-updates.step","appearance.button_slots"]),((2,7),[])):
            older=Worker(":memory:","older",{})
            self.addCleanup(older.db.close)
            older.db.execute("CREATE TABLE records(category TEXT, scope TEXT, value TEXT, PRIMARY KEY(category,scope))")
            with older.transaction():
                self.assertEqual(sorted(import_settings(older.db,str(path),target=target)[1]),expected)

    def test_v211_settings_wait_for_older_targets_and_sign_ins_stay_out(self):
        chosen={"list":"myanimelist","view":"covers","disagree":"ask","score_format":"POINT_100","dates":True}
        self.worker.put("appearance","global",{"button_slots":[{"site":"anilist"},{"site":"myanimelist-profile"}]})
        self.worker.put("anilist-updates","global",chosen)
        for category in ("mal-account","mal-queue","mal-id","rate-limit","list-undo"):
            self.worker.put(category,"current",{"name":"private"})
        path=self.worker.directory/"v211.json"
        export_settings(self.worker.db,str(path))
        self.assertNotIn("private",path.read_text(encoding="utf-8"))
        held=["anilist-updates.disagree","anilist-updates.list","anilist-updates.score_format","anilist-updates.view","appearance.button_slots"]
        for target,expected in (((2,10),held),((2,11),[])):
            older=Worker(":memory:","older",{})
            self.addCleanup(older.db.close)
            older.db.execute("CREATE TABLE records(category TEXT, scope TEXT, value TEXT, PRIMARY KEY(category,scope))")
            with older.transaction():
                self.assertEqual(sorted(import_settings(older.db,str(path),target=target)[1]),expected)
            self.assertEqual(older.get("anilist-updates","global"),{"dates":True} if expected else chosen)

    def test_imported_pins_keep_only_https_images(self):
        path=self.worker.directory/"pins.json"
        pin=dict(id=14, name="Fixture", provider="tmdb-tv", kind="tv", cover="https://image.tmdb.org/t/p/w500/a.jpg",
                 still="file:///etc/passwd")
        path.write_text(json.dumps({"format":"mpv-rich-presence-settings","version":1,"records":[
            dict(category="provider",scope="file:/fixture.mkv",value=pin)]}),encoding="utf-8")
        with self.worker.transaction():
            _, notes = import_settings(self.worker.db,str(path))
        saved = self.worker.get("provider","file:/fixture.mkv")
        self.assertEqual(saved.get("cover"), pin["cover"])
        self.assertNotIn("still", saved)
        self.assertIn("provider.still", notes)

    def test_invalid_settings_import_rolls_back(self):
        path=self.worker.directory/"malformed.json"
        path.write_text(json.dumps({"format":"mpv-rich-presence-settings","version":1,"records":[
            dict(category="save-scopes",scope="global",value={"New page":"global"}),
            dict(category="account",scope="current",value={"id":2}),
        ]}),encoding="utf-8")
        with self.assertRaises(ValueError), self.worker.transaction():
            import_settings(self.worker.db,str(path))
        self.assertEqual(self.worker.get("account","current"),self.account)
        self.assertFalse(self.worker.db.execute("SELECT 1 FROM records WHERE category='settings-transfer'").fetchone())

    def test_match_and_conditional_settings_transfer_without_metadata_loss(self):
        tv_hit = dict(id=14, name="Fixture", title="Fixture (2020)", kind="tv",
                      show_type="Animation", link="https://example.com/fixture")
        records = {
            ("provider", "file:/fixture.flac"): dict(
                id="fixture", name="Recording", kind="recording", provider="musicbrainz",
                artist_names=["Fixture artist"], release=None, release_group=None, duration_ms=None,
                release_date="2020-03-14", link="https://example.com/recording"),
            ("provider", "file:/fixture.mkv"): dict(tv_hit, provider="tvmaze", numbering="S02E04"),
            ("tv-rule", "folder:/fixture"): {"tvmaze:14": dict(
                provider="tvmaze", hit=tv_hit, titles=["fixture"], dedicated=True, year="2020")},
            ("tracking", "file:/fixture.mkv"): dict(
                mode="off", ask_timeout=0, ask_timing="leave", ask_position="top-right",
                ask_leave_position="center", keep_pending=True, coverage=True, rewatch=True),
            ("watch-retention", "global"): {"months": 0},
        }
        for (category, scope), value in records.items():
            self.worker.put(category, scope, value)
        path = str(self.worker.directory / "settings.json")
        export_settings(self.worker.db, path)
        with self.worker.transaction():
            self.worker.db.execute("DELETE FROM records WHERE category!='account'")
            self.assertEqual(import_settings(self.worker.db, path), (len(records), []))
        for (category, scope), value in records.items():
            self.assertEqual(self.worker.get(category, scope), value)

    def test_watch_reset_clears_all_accounts_without_touching_settings_or_credentials(self):
        watch_categories = ("watch", "cycle", "history", "pending", "skipped", "entry",
                            "watch-finished", "watch-completed", "watch-eof", "write-intent", "watch-sweep")
        for category in watch_categories:
            for viewer in (1, 10):
                self.worker.put(category, f"{viewer}/2", {"fixture": True})
        kept = (("tracking", "global"), ("watch-retention", "global"), ("match", "file:/fixture"),
                ("appearance", "global"), ("cache", "fixture"))
        for category, scope in kept:
            self.worker.put(category, scope, {"fixture": True})
        self.publish()
        self.worker.put("response", "other", {"entry": {"progress": 3}, "proposal": {}, "search": {"id": "search"}})
        self.worker.put("job", "stale", {"op": "accept", "window": "other"})
        self.worker.put("job", "keep", {"op": "export-settings", "window": "other"})
        with patch.object(self.worker, "credential") as credential:
            self.worker.handle(dict(op="reset-watch", account=self.account["generation"],
                                    session=self.player["session"]))
            credential.assert_not_called()
        for category in watch_categories:
            self.assertFalse(self.worker.db.execute("SELECT 1 FROM records WHERE category=?", (category,)).fetchone())
        for category, scope in kept:
            self.assertEqual(self.worker.get(category, scope), {"fixture": True})
        self.assertEqual(self.worker.get("account", "current"), self.account)
        self.assertEqual(self.worker.get("response", "other"), {"search": {"id": "search"}})
        self.assertFalse(self.worker.get("job", "stale"))
        self.assertEqual(self.worker.get("job", "keep")["op"], "export-settings")



class PanelImageTests(unittest.TestCase):
    def test_avatars_stay_on_account_hosts_and_card_images_need_https(self):
        import avatar
        for address, mode in (("https://example.com/a.png", "avatar"), ("http://example.com/a.png", "cover"),
                              ("file:///C:/a.png", "badge"), ("https:///a.png", "cover")):
            with self.subTest(address=address, mode=mode), self.assertRaisesRegex(ValueError, "host"):
                avatar.main(address, "1", mode)
        redirect = avatar.HttpsRedirect()
        request = urllib.request.Request("https://coverartarchive.org/release/x/front")
        self.assertIsNone(redirect.redirect_request(request, None, 307, "", {}, "http://archive.org/x.jpg"))
        self.assertIsNotNone(redirect.redirect_request(request, None, 307, "", {}, "https://archive.org/x.jpg"))

    def test_one_bad_cover_does_not_cost_the_others(self):
        import avatar

        def decode(images, pid, mode):
            if b"broken" in images:
                raise ValueError("Unexpected image dimensions.")
            return [data.upper() for data in images]

        def fetch(address, mode):
            if address == "missing":
                raise OSError("404")
            return address.encode()

        for addresses, expected in ((("a", "missing", "b"), b"1A01B"), (("a", "broken", "b"), b"1A01B"), (("missing",), b"0")):
            with patch("avatar.fetch", fetch), patch("avatar.decode", decode), patch("sys.stdout") as stdout:
                stdout.buffer = io.BytesIO()
                avatar.covers("1", *addresses)
                self.assertEqual(stdout.buffer.getvalue(), expected)
        with self.assertRaisesRegex(ValueError, "host"):
            avatar.fetch("https://image.tmdb.org/a.jpg", "poster")


class SharedLimitTests(unittest.TestCase):
    """AniList limits requests per address, so every mpv window waits once one is limited."""

    def setUp(self):
        self.directory = tempfile.TemporaryDirectory()
        self.db_path = Path(self.directory.name) / "data.sqlite3"
        with contextlib.closing(sqlite3.connect(self.db_path)) as db, db:
            db.execute("CREATE TABLE records(category TEXT,scope TEXT,value TEXT,PRIMARY KEY(category,scope))")
        self.addCleanup(self.directory.cleanup)
        self.addCleanup(setattr, account, "shared_limit", None)

    def response(self, remaining=None, limit="90"):
        reply = Mock()
        reply.__enter__ = Mock(return_value=io.BytesIO(b'{"data":{"Viewer":{"id":1}}}'))
        reply.__exit__ = Mock(return_value=False)
        reply.__enter__.return_value.headers = {} if remaining is None else {
            "X-RateLimit-Remaining": str(remaining), "X-RateLimit-Limit": limit}
        return reply

    def test_a_429_in_one_window_holds_requests_in_another(self):
        account.shared_limit = SharedLimit(self.db_path)
        refused = urllib.error.HTTPError("https://graphql.anilist.co", 429, "Too Many Requests",
                                         {"Retry-After": "40"}, None)
        with patch("urllib.request.OpenerDirector.open", side_effect=refused):
            with self.assertRaises(RateLimited):
                account.graphql("query{Viewer{id}}", {}, "token")
        # Another window has its own helper process and its own SharedLimit.
        account.shared_limit = SharedLimit(self.db_path)
        with patch("urllib.request.OpenerDirector.open") as send:
            with self.assertRaises(RateLimited) as caught:
                account.graphql("query{Viewer{id}}", {}, "token")
        send.assert_not_called()
        self.assertTrue(30 <= caught.exception.retry_after <= 40)

    def test_a_short_wait_from_the_headers_is_slept_through(self):
        account.shared_limit = SharedLimit(self.db_path)
        with patch("urllib.request.OpenerDirector.open", return_value=self.response(remaining=2, limit="30")):
            account.graphql("query{Viewer{id}}", {}, "token")
        with patch("urllib.request.OpenerDirector.open", return_value=self.response()) as send,                 patch("account.time.sleep") as sleep:
            self.assertEqual(account.graphql("query{Viewer{id}}", {}, "token"), {"Viewer": {"id": 1}})
        send.assert_called_once()
        self.assertTrue(0 < sleep.call_args[0][0] <= 2)

    def test_a_damaged_wait_row_never_blocks_requests(self):
        limit = SharedLimit(self.db_path)
        for value in ("[1]", '{"until":"soon"}', "not json"):
            with contextlib.closing(sqlite3.connect(self.db_path)) as db, db:
                db.execute("INSERT OR REPLACE INTO records VALUES('rate-limit','anilist',?)", (value,))
            self.assertEqual(limit.wait(), 0)

    def test_a_shorter_wait_never_replaces_a_longer_one(self):
        first, second = SharedLimit(self.db_path), SharedLimit(self.db_path)
        first.hold(120)
        second.hold(5)
        self.assertGreater(first.wait(), 100)


class ServiceStatusTests(unittest.TestCase):
    def setUp(self):
        import service_status
        self.status = service_status
        service_status.states.clear()

    def http(self, code, headers=None):
        import urllib.error
        return urllib.error.HTTPError("https://relay.invalid/metadata", code, "", headers or {}, None)

    def relay(self, failure):
        import providers
        with patch("providers.fetch", side_effect=failure):
            with self.assertRaises(AccountError):
                providers.tmdb_request("/search/movie", {}, {"query": "x"})
        return self.status.states["tmdb-relay"]

    def test_relay_failures_are_named(self):
        import socket
        self.assertEqual(self.relay(socket.timeout("timed out"))["state"], "Unreachable")
        self.assertEqual(self.relay(ValueError("Expecting value"))["state"], "Unexpected reply")
        self.assertEqual(self.relay(self.http(302, {"Location": "https://elsewhere.invalid"}))["state"], "Unexpected reply")
        limited = self.relay(self.http(429, {"Retry-After": "60"}))
        self.assertEqual((limited["state"], limited["retry_after"]), ("Rate limited", 60))
        self.assertEqual(self.relay(self.http(503, {"X-Relay-Reason": "not-configured"}))["state"], "Not configured")
        self.assertEqual(self.relay(self.http(502))["state"], "Unreachable")
        self.assertEqual(self.relay(self.http(404))["state"], "OK")

    def test_sign_in_failures_are_named(self):
        self.assertEqual(self.status.classify(self.http(400), "Sign-in failed at ticket validation. Reconnect in mpv.")[0], "Sign-in expired")
        self.assertEqual(self.status.classify(self.http(400), "AniList code exchange failed (HTTP 400, invalid_grant).")[0], "Sign-in expired")
        self.assertEqual(self.status.classify(self.http(503), "Owner setup required.")[0], "Not configured")
        self.assertEqual(self.status.classify(self.http(403), "")[0], "Rejected")

    def test_status_reaches_saved_data_without_titles(self):
        worker = Worker(":memory:", "window", {})
        self.addCleanup(worker.db.close)
        worker.db.execute("CREATE TABLE records(category TEXT,scope TEXT,value TEXT,PRIMARY KEY(category,scope))")
        self.relay(self.http(429, {"Retry-After": "30"}))
        worker.flush_service_status()
        saved = worker.get("service-status", "global")
        self.assertEqual(saved["tmdb-relay"]["state"], "Rate limited")
        self.assertEqual(set(saved["tmdb-relay"]), {"state", "time", "retry_after"})


class FailureMessageTests(unittest.TestCase):
    def test_messages_name_the_action_and_the_fix(self):
        import urllib.error
        busy = failure_message({"op": "write"}, sqlite3.OperationalError("database is locked"))
        self.assertEqual(busy, "Updating your list failed. Saved data is busy in another mpv window. Try again in a moment.")
        offline = failure_message({"op": "lastfm-send"}, urllib.error.URLError("offline"))
        self.assertTrue(offline.startswith("Sending queued scrobbles failed. The service could not be reached."))
        limited = failure_message({"op": "search"}, urllib.error.HTTPError("u", 429, "", {}, None))
        self.assertIn("limiting requests", limited)
        self.assertEqual(failure_message(None, ValueError("x")),
                         "The request failed. Try again. If it keeps failing, check Diagnostics.")

    def test_a_long_write_in_another_window_is_waited_for_then_named(self):
        import backend
        with tempfile.TemporaryDirectory() as folder:
            folder = Path(folder)
            held, release = threading.Event(), threading.Event()

            def other_window():
                with backend.serialized(folder):
                    held.set()
                    release.wait(30)

            thread = threading.Thread(target=other_window)
            thread.start()
            held.wait(5)
            try:
                # A write that finishes within the wait goes ahead.
                threading.Timer(1.5, release.set).start()
                started = time.monotonic()
                with patch.object(backend, "LOCK_WAIT", 20):
                    with backend.serialized(folder):
                        pass
                self.assertGreater(time.monotonic() - started, 1)
                thread.join(5)
                # One that never finishes is named, not reported as a disk problem.
                release.clear()
                held.clear()
                thread = threading.Thread(target=other_window)
                thread.start()
                held.wait(5)
                with patch.object(backend, "LOCK_WAIT", 0.5):
                    with self.assertRaises(backend.AnotherWindowBusy) as caught:
                        with backend.serialized(folder):
                            pass
                self.assertEqual(failure_message({"op": "write"}, caught.exception),
                                 "Updating your list failed. Another mpv window is updating your list. Try again in a moment.")
                self.assertIn("Another mpv window is updating Last.fm.",
                              failure_message({"op": "lastfm-send"}, caught.exception))
            finally:
                release.set()
                thread.join(5)


class MyAnimeListTests(unittest.TestCase):
    def test_plan_follows_anilist_without_lowering_progress(self):
        day = datetime.date(2026, 12, 9)
        self.assertEqual(mal.plan("CURRENT", 4, {}), {"num_watched_episodes": 4, "status": "watching"})
        self.assertIsNone(mal.plan("CURRENT", 4, {"num_episodes_watched": 4, "status": "watching"}))
        # MyAnimeList is ahead: leave it.
        self.assertIsNone(mal.plan("CURRENT", 3, {"num_episodes_watched": 6, "status": "watching"}))
        self.assertEqual(mal.plan("COMPLETED", 12, {"num_episodes_watched": 11, "status": "watching"}),
                         {"num_watched_episodes": 12, "status": "completed"})
        # A rewatch restarts the count, and completing it again ends the rewatch.
        self.assertEqual(mal.plan("REPEATING", 1, {"num_episodes_watched": 12, "status": "completed"}),
                         {"is_rewatching": "true", "num_watched_episodes": 1})
        self.assertEqual(mal.plan("COMPLETED", 12, {"num_episodes_watched": 11, "status": "completed", "is_rewatching": True}),
                         {"num_watched_episodes": 12, "status": "completed", "is_rewatching": "false"})
        self.assertEqual(mal.plan("PAUSED", 5, {"num_episodes_watched": 5, "status": "watching"}), {"status": "on_hold"})
        self.assertEqual(mal.plan("CURRENT", 1, {}, day, dates=True),
                         {"num_watched_episodes": 1, "status": "watching", "start_date": "2026-12-09"})
        self.assertNotIn("start_date", mal.plan("COMPLETED", 12, {"start_date": "2020-01-01"}, day, dates=True))

    def test_sign_in_uses_pkce_on_the_loopback_port(self):
        sent = []

        def opener(request, timeout):
            sent.append(urllib.parse.parse_qs(request.data.decode()))
            return io.BytesIO(json.dumps({"access_token": "a", "refresh_token": "r", "expires_in": 100}).encode())

        def browser(url):
            query = urllib.parse.parse_qs(urllib.parse.urlsplit(url).query)
            self.assertEqual(query["code_challenge_method"], ["plain"])
            self.assertEqual(query["redirect_uri"], [mal.REDIRECT])
            self.verifier = query["code_challenge"][0]
            callback = f"http://127.0.0.1:{mal.PORT}/callback?code=xyz&state={query['state'][0]}"
            threading.Thread(target=lambda: urllib.request.urlopen(callback, timeout=5).read(), daemon=True).start()
            return True

        saved = mal.sign_in(lambda: None, browser, opener, timeout=10)
        self.assertEqual((saved["access"], saved["refresh"]), ("a", "r"))
        self.assertEqual(sent[0]["code"], ["xyz"])
        self.assertEqual(sent[0]["code_verifier"], [self.verifier])
        self.assertTrue(43 <= len(self.verifier) <= 128)

    def test_a_wrong_state_never_completes_sign_in(self):
        def browser(url):
            callback = f"http://127.0.0.1:{mal.PORT}/callback?code=xyz&state=forged"
            def visit():
                try:
                    urllib.request.urlopen(callback, timeout=5)
                except urllib.error.HTTPError:
                    pass
            threading.Thread(target=visit, daemon=True).start()
            return True

        with self.assertRaises(mal.MalError):
            mal.sign_in(lambda: None, browser, timeout=1.5)


class MyAnimeListRedirectTests(unittest.TestCase):
    def test_the_token_never_follows_a_redirect(self):
        seen = []

        class Handler(http.server.BaseHTTPRequestHandler):
            def do_GET(self):
                seen.append(self.path)
                self.send_response(302 if self.path == "/start" else 200)
                self.send_header("Location", "/elsewhere")
                self.end_headers()

            def log_message(self, *args):
                pass
        server = http.server.HTTPServer(("127.0.0.1", 0), Handler)
        self.addCleanup(server.server_close)
        threading.Thread(target=server.serve_forever, daemon=True).start()
        self.addCleanup(server.shutdown)
        with self.assertRaises(mal.MalError):
            mal.call("GET", f"http://127.0.0.1:{server.server_port}/start", "secret")
        self.assertEqual(seen, ["/start"])


class MyAnimeListSyncTests(unittest.TestCase):
    def setUp(self):
        directory = tempfile.TemporaryDirectory()
        self.addCleanup(directory.cleanup)
        self.worker = Worker(Path(directory.name) / "db", "window", {})
        self.addCleanup(self.worker.db.close)
        self.worker.db.execute("CREATE TABLE records(category TEXT,scope TEXT,value TEXT,PRIMARY KEY(category,scope))")
        self.worker.put("account", "current", {"id": 1, "generation": "fixture"})
        self.worker.put("mal-account", "current", {"generation": "g1", "name": "Viewer", "persistent": False})
        self.worker.put("player", "window", {"media": 195604, "mal": 52991})
        self.worker.vault.write("mal-g1", json.dumps({"access": "a", "refresh": "r", "expires": time.time() + 9e6}), False)
        self.remote = {}
        self.sent = []
        self.offline = False
        for name, fake in (("read_anime", self.read), ("update", self.update)):
            mock = patch("backend.mal." + name, side_effect=fake)
            mock.start()
            self.addCleanup(mock.stop)

    def read(self, token, mal_id):
        if self.offline:
            raise mal.MalError("MyAnimeList is offline or timed out.", retry=True)
        return dict(self.remote), 12

    def update(self, token, mal_id, fields):
        self.sent.append((mal_id, fields))
        return {}

    def test_a_confirmed_anilist_update_is_copied(self):
        note = self.worker.mal_follow({"media": 195604, "status": "CURRENT", "progress": 4}, False)
        self.assertEqual(note, "")
        self.assertEqual(self.sent, [(52991, {"num_watched_episodes": 4, "status": "watching"})])
        self.assertFalse(self.worker.get("mal-queue", "52991"))

    def test_offline_updates_wait_and_go_out_later(self):
        self.offline = True
        note = self.worker.mal_follow({"media": 195604, "status": "CURRENT", "progress": 4}, False)
        self.assertIn("waits to be sent", note)
        self.worker.mal_follow({"media": 195604, "status": "CURRENT", "progress": 5}, False)
        self.assertEqual(self.worker.get("mal-queue", "52991")["progress"], 5)
        self.offline = False
        self.worker.mal_next = 0
        self.worker.mal_tick()
        self.assertEqual(self.sent, [(52991, {"num_watched_episodes": 5, "status": "watching"})])
        self.assertFalse(self.worker.get("mal-queue", "52991"))

    def test_an_expired_sign_in_keeps_the_update(self):
        with patch("backend.mal.read_anime", side_effect=mal.MalExpired("expired")):
            note = self.worker.mal_follow({"media": 195604, "status": "CURRENT", "progress": 4}, False)
        self.assertIn("waits to be sent", note)
        self.assertTrue(self.worker.get("mal-account", "current")["expired"])
        self.assertTrue(self.worker.get("mal-queue", "52991"))

    def test_nothing_happens_without_a_myanimelist_account(self):
        self.worker.delete("mal-account", "current")
        self.assertEqual(self.worker.mal_follow({"media": 195604, "status": "CURRENT", "progress": 4}, False), "")
        self.assertEqual(self.sent, [])


if __name__ == "__main__":
    unittest.main()
