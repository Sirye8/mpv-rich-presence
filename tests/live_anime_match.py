# SPDX-License-Identifier: AGPL-3.0-or-later
"""Play named test clips in real mpv windows and check what the installed plugin makes of them.

It asks the real services, keeps Discord sharing off and signs in nowhere. Every case has its own
throwaway mpv config, and four run at a time.
"""

import argparse
from concurrent.futures import ThreadPoolExecutor
from contextlib import closing
from http.server import BaseHTTPRequestHandler, HTTPServer
import json
import os
from pathlib import Path
import shutil
import sqlite3
import subprocess
import tempfile
import threading
import time
import zipfile

# Goes in front of the plugin's own Lua file, to keep a copy of each answer the panel asks for.
LISTEN = r"""
do
    local utils=require("mp.utils")
    local register=mp.register_script_message
    local function send(fields) mp.commandv("script-message-to","rich_presence","panel",utils.format_json(fields)) end
    mp.register_script_message=function(name,run)
        if name~="snapshot" then return register(name,run) end
        register(name,function(raw,...)
            local path=os.getenv("MPVRP_TEST_OUT")
            local f=io.open(path..".new","w"); f:write(raw); f:close()
            os.remove(path); os.rename(path..".new",path)
            return run(raw,...)
        end)
    end
    mp.add_periodic_timer(.25,function()
        if utils.file_info(os.getenv("MPVRP_TEST_DONE")) then return mp.commandv("quit") end
        send({action="snapshot",nonce="menu",page="Match evidence"})
    end)
    for at,step in pairs(utils.parse_json(os.getenv("MPVRP_TEST_STEPS")) or {}) do
        mp.add_timeout(tonumber(at),function() send(step) end)
    end
end
"""


class Offline(BaseHTTPRequestHandler):
    """A proxy that refuses every site, as an outage would."""

    def do_CONNECT(self):
        self.server.asked.append(self.path)
        self.send_error(503)

    def log_message(self, *args):
        pass


class Case:
    def __init__(self, tools, name, check, *, folder="", records=(), steps=None, options=(), offline=False, playing=False, wait=100):
        self.tools, self.name, self.check, self.folder, self.records = tools, name, check, folder, records
        self.steps, self.options, self.offline, self.playing, self.wait = steps or {}, options, offline, playing, wait

    def run(self):
        package, mpv, clip, root = self.tools
        home = Path(tempfile.mkdtemp(dir=root))
        config = home / "mpv"
        for part in ("scripts", "script-opts"):
            shutil.copytree(package / part, config / part)
        main = config / "scripts/mpv-rich-presence/main.lua"
        main.write_text(LISTEN + main.read_text(encoding="utf-8"), encoding="utf-8")
        self.database = config / "scripts/mpv-rich-presence/data.sqlite3"
        self.media = home / self.folder / self.name
        self.media.parent.mkdir(exist_ok=True)
        os.link(clip, self.media)
        records = [("tracking", "global", {"mode": "manual", "without_sharing": True})]
        records += self.records(self.media) if callable(self.records) else self.records
        with closing(sqlite3.connect(self.database)) as db, db:
            db.execute("CREATE TABLE records(category TEXT, scope TEXT, value TEXT, PRIMARY KEY(category, scope))")
            db.executemany("INSERT OR REPLACE INTO records VALUES (?,?,?)", ((c, s, json.dumps(v)) for c, s, v in records))
        out, done = home / "snapshot.json", home / "done"
        environment = dict(os.environ, MPVRP_TEST_OUT=str(out), MPVRP_TEST_DONE=str(done), MPVRP_TEST_STEPS=json.dumps(self.steps))
        proxy = None
        if self.offline:
            proxy = HTTPServer(("127.0.0.1", 0), Offline)
            proxy.asked = self.asked = []
            threading.Thread(target=proxy.serve_forever, daemon=True).start()
            url = f"http://127.0.0.1:{proxy.server_port}"
            environment.update(https_proxy=url, HTTPS_PROXY=url, NO_PROXY="", no_proxy="")
        started = time.monotonic()
        process = subprocess.Popen(
            [mpv, "--config-dir=" + str(config), "--script-opts=rich-presence-on=no", "--no-terminal", "--vo=null", "--ao=null",
             "--pause=" + ("no" if self.playing else "yes"), *self.options, str(self.media)], env=environment)
        seen = {}
        try:
            while process.poll() is None and time.monotonic() - started < self.wait:
                try:
                    seen = json.loads(out.read_text(encoding="utf-8"))
                except (OSError, ValueError):
                    seen = {}
                self.elapsed = time.monotonic() - started
                if seen.get("has_file") and self.check(self, seen):
                    return f"{self.folder + '/' if self.folder else ''}{self.name}: {self.elapsed:.1f} s"
                time.sleep(0.1)
            why = seen.get("why") or {}
            # AniList allows about 30 requests a minute. The plugin waits for the next free slot.
            limited = self.saved("rate").get("anilist", {}).get("next", 0) > time.time()
            raise AssertionError(f"{self.name}:{' waiting for the AniList request limit,' * limited} stopped at {seen.get('recognition_status')}, {seen.get('provider')}, "
                                 f"{seen.get('title')!r} episode {seen.get('episode')}, {why.get('reason')}")
        finally:
            done.touch()
            try:
                process.wait(8)
            except subprocess.TimeoutExpired:
                process.terminate()
                process.wait()
            if proxy:
                proxy.shutdown()
                proxy.server_close()

    def saved(self, category):
        with closing(sqlite3.connect(self.database)) as db:
            return {scope: json.loads(value) for scope, value in db.execute("SELECT scope, value FROM records WHERE category=?", (category,))}


def anime(ident, episode):
    def check(case, seen):
        if seen["recognition_status"] != "Matched":
            return False
        assert (seen["match"], seen["episode"], seen["watch_episode"]) == (ident, episode, True), (case.name, seen["title"], seen["episode"])
        return True
    return check


def shown(provider, name):
    def check(case, seen):
        if seen["recognition_status"] != "Matched":
            return False
        assert seen["provider"] == provider and seen["card"]["name"] == name, (case.name, seen["provider"], seen["card"]["name"])
        assert not seen["match"] and not seen["watch_episode"], f"{case.name}: must not reach an anime list"
        return True
    return check


def stays_local(seconds, status=None):
    def check(case, seen):
        assert not seen["match"] and seen["provider"] == "local", (case.name, seen["provider"], seen["title"])
        assert not status or case.elapsed < 3 or seen["recognition_status"] == status, (case.name, seen["recognition_status"])
        return case.elapsed >= seconds
    return check


def several_episodes(case, seen):
    if not seen["match"]:
        return False
    assert not seen["watch_episode"] and seen["episode_review"] == "Several episodes in one file", (case.name, seen["episode_review"])
    return True


def counts_time(case, seen):
    # Tracking starts Off. The step in the case turns Manual on, and only then may time be counted.
    row = case.saved("watch").get("1/195604/4/0")
    assert not row or seen["tracking"]["mode"] == "manual", case.name
    return bool(row) and row["elapsed"] >= 2


def filter_steps(case, seen):
    case.states = getattr(case, "states", [])
    if not case.states or case.states[-1] != seen["allowed"]:
        case.states.append(seen["allowed"])
    return case.states == [False, True, False, True] and case.saved("folder-filter").get("global", {}).get("mode") == "disabled"


def outage(case, seen):
    assert not seen["match"] and seen["provider"] == "local", f"{case.name}: guessed during an outage"
    return bool(case.asked) and case.elapsed >= 6


def verify(package, mpv, ffmpeg):
    with tempfile.TemporaryDirectory(ignore_cleanup_errors=True) as directory:
        root = Path(directory)
        if package.is_file():
            with zipfile.ZipFile(package) as archive:
                archive.extractall(root / "package")
            package = root / "package"
        clip, film = root / "clip.mkv", root / "film.mkv"
        # Real lengths, since the length is one of the things that is compared.
        for path, seconds in ((clip, 1420), (film, 8880)):
            subprocess.run([ffmpeg, "-loglevel", "error", "-f", "lavfi", "-i", "color=black:s=160x90:r=1", "-t", str(seconds),
                            "-c:v", "ffv1", str(path)], check=True)
        tools, movie = (package, mpv, clip, root), (package, mpv, film, root)
        cases = [
            Case(tools, "[SubsPlease] Youjo Senki S2 - 08 (1080p).mkv", anime(135865, "8")),
            Case(tools, "08.mkv", anime(135865, "8"), folder="Youjo Senki S2"),
            Case(tools, "[Judas] Black Clover - S04E16 (170).mkv", anime(97940, "170")),
            Case(tools, "[SubsPlease] Black Clover - 172 (1080p).mkv", anime(195604, "2")),
            Case(tools, "[SubsPlease] Black Clover - 174-175 (1080p).mkv", several_episodes),
            Case(tools, "Sosou no Friren - 08.mkv", anime(154587, "8")),
            Case(tools, "[SubsPlease] Match Fixture - 06 (1080p).mkv", anime(195604, "4"),
                 records=[("match", "global", {"id": 195604, "offset": -2})]),
            Case(tools, "[SubsPlease] Black Clover - 174 (1080p) [720FB31C].mkv", counts_time, playing=True,
                 records=[("account", "current", {"id": 1, "generation": "watch-test"}), ("tracking", "global", {"mode": "off", "without_sharing": True})],
                 steps={"3": {"action": "apply", "category": "tracking", "scope": "global", "values": {"mode": "manual"}}}),
            Case(movie, "Loki.S02E04.Heart.of.the.TVA.1080p.DSNP.WEB-DL.DDP5.1.H.264-NTb.mkv", shown("tmdb-tv", "Loki")),
            Case(movie, "Inception.2010.1080p.BluRay.x264.mkv", shown("tmdb-movie", "Inception")),
            Case(tools, "Screen Recording 2026-11-12.mkv", stays_local(6)),
            Case(tools, "Frieren - 08.mkv", stays_local(6, "Personal video"), folder="Camera",
                 records=lambda media: [("personal-videos", "global", {"folders": [media.parent.as_posix()]})]),
            Case(tools, "Holiday.mkv", filter_steps, options=("--script-opts-append=rich-presence-folder_filter_mode=whitelist",),
                 steps={"1.5": {"action": "folder_exception", "mode": "window"}, "3": {"action": "private", "enabled": True},
                        "4.5": {"action": "private", "enabled": False}, "6": {"action": "folder_filter", "mode": "disabled"}}),
            Case(movie, "Severance.S01E02.mkv", outage, offline=True),
        ]
        failed = 0
        with ThreadPoolExecutor(4) as pool:
            for result in [pool.submit(case.run) for case in cases]:
                try:
                    print(result.result(), flush=True)
                except AssertionError as problem:
                    failed += 1
                    print("FAILED", problem, flush=True)
        if failed:
            raise SystemExit(f"{failed} of {len(cases)} cases failed")
        print(f"All {len(cases)} cases passed.")


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("package", type=Path)
    parser.add_argument("mpv")
    parser.add_argument("ffmpeg")
    args = parser.parse_args()
    verify(args.package.resolve(), args.mpv, args.ffmpeg)
