# SPDX-License-Identifier: AGPL-3.0-or-later
"""Move one mpv config between this build and an older release, and back.

Usage: python downgrade_tests.py <new package dir> <old package dir> <mpv>

The older release creates the database, and the new build uses it in WAL mode. The older release must
still load it, read every row and save changes, also while a new window has
it open. Then the new build must load what the older one saved.
"""

import contextlib
import json
import os
from pathlib import Path
import shutil
import sqlite3
import subprocess
import sys
import tempfile
import time

new, old, mpv = Path(sys.argv[1]).resolve(), Path(sys.argv[2]).resolve(), sys.argv[3]
# Opens the panel and saves one setting over the panel's own messages, which every version understands.
SAVE = """
local utils=require("mp.utils")
local change=os.getenv("MPVRP_SAVE")
mp.add_timeout(1,function() mp.commandv("script-message-to","mpv_rich_presence","menu","Menu") end)
mp.add_timeout(2,function()
    local value=change~="" and utils.parse_json(change)
    if value then value.action="apply"; mp.commandv("script-message-to","rich_presence","panel",utils.format_json(value)) end
end)
mp.add_timeout(3.5,function() mp.commandv("quit") end)
"""
CLEAN = {"category": "appearance", "scope": "global", "values": {"preset": "clean"}}
CORNER = {"category": "panel", "values": {"position": "bottom-right"}}
# Recent activity keeps these rows out of the watch-retention cleanup in every version.
NOW = int(time.time())
SENTINELS = {("watch", "7/8/1/0"): {"seconds": 41, "activity": NOW},
             ("history", "7/8/1/0"): {"episodes": [1, 2], "activity": NOW},
             # Both sign-ins, settings and updates still waiting to be sent, as v2.10 saves them. The
             # sign-ins are made up and marked expired, so no window contacts either site.
             ("account", "current"): {"id": 7, "name": "Viewer", "generation": "a1", "persistent": True, "expired": True},
             ("mal-account", "current"): {"id": 9, "name": "Viewer", "generation": "m1", "persistent": True, "expired": True},
             ("pending", "7/8/2/0"): {"key": "7/8/2/0", "media": 8, "episode": 2, "before": 1, "account": "a1", "window": "w",
                                      "title": "Fixture", "status": None, "revision": "r1", "needs_review": True, "total": 12,
                                      "base": {"id": 5, "viewer": 7, "media": 8, "progress": 1, "status": "CURRENT",
                                               "repeat": 0, "updatedAt": 1}, "activity": NOW},
             ("mal-queue", "80"): {"mal": 80, "media": 8, "status": "CURRENT", "progress": 1, "dates": False,
                                   "time": NOW, "account": "m1"},
             ("tracking", "global"): {"mode": "ask", "threshold": 10},
             ("anilist-updates", "global"): {"step": False, "dates": True, "score_prompt": True}}


def install(config, package):
    # Swap the program files and keep the saved data, as an upgrade or downgrade does.
    data = config / "scripts/mpv-rich-presence"
    kept = {p.name: p.read_bytes() for p in data.glob("data.sqlite3*")} if data.is_dir() else {}
    shutil.rmtree(config / "scripts", ignore_errors=True)
    shutil.copytree(package / "scripts", config / "scripts")
    shutil.copytree(package / "script-opts", config / "script-opts", dirs_exist_ok=True)
    for name, content in kept.items():
        (data / name).write_bytes(content)


def run(config, change, label, wait=None):
    log = config.parent / f"{label}.log"
    command = [mpv, "--config-dir=" + str(config), "--idle=yes", "--no-terminal", "--vo=null", "--ao=null",
               "--log-file=" + str(log)]
    if not wait:
        script = config.parent / "save.lua"
        script.write_text(SAVE, encoding="utf-8")
        command.append("--script=" + str(script))
    process = subprocess.Popen(command, env=dict(os.environ, MPVRP_SAVE=json.dumps(change) if change else ""))
    if wait:
        wait()
        process.terminate()
    process.wait(timeout=20)
    # The helper follows mpv out a moment later. Until then Windows keeps its files locked.
    time.sleep(2)
    text = log.read_text(encoding="utf-8", errors="replace")
    assert "Configuration complete received from bridge" in text, f"{label}: the plugin did not start\n{text[-4000:]}"
    assert "stack traceback" not in text, f"{label}: a script failed\n{text[-4000:]}"
    for problem in ("database is locked", "Unsupported saved data version", "malformed", "Could not open saved data"):
        assert problem not in text, f"{label}: {problem}\n{text[-4000:]}"


def check(database, label, journal="wal"):
    with contextlib.closing(sqlite3.connect(database)) as db:
        assert db.execute("PRAGMA integrity_check").fetchone()[0] == "ok", f"{label}: integrity check failed"
        if journal:
            assert db.execute("PRAGMA journal_mode").fetchone()[0] == journal, f"{label}: journal mode changed"
        for (category, scope), value in SENTINELS.items():
            row = db.execute("SELECT value FROM records WHERE category=? AND scope=?", (category, scope)).fetchone()
            assert row and json.loads(row[0]) == value, f"{label}: {category} row lost"
        rows = dict(db.execute("SELECT category, value FROM records WHERE scope='global' AND category IN ('appearance','panel')"))
    return {key: json.loads(value) for key, value in rows.items()}


with tempfile.TemporaryDirectory() as directory:
    config = Path(directory) / "mpv"
    database = config / "scripts/mpv-rich-presence/data.sqlite3"

    # The older release creates the database, as on a real upgrade.
    install(config, old)
    run(config, None, "old-first")
    with contextlib.closing(sqlite3.connect(database)) as db, db:
        for (category, scope), value in SENTINELS.items():
            db.execute("INSERT OR REPLACE INTO records VALUES(?,?,?)", (category, scope, json.dumps(value)))
    # v2.9 and earlier do not use WAL.
    check(database, "old first", journal=None)

    install(config, new)
    run(config, CLEAN, "new-first")
    assert check(database, "new")["appearance"]["preset"] == "clean"
    # What v2.11 and this build add. The older release must keep all of it.
    pending = SENTINELS["pending", "7/8/2/0"]
    SENTINELS.update({("watch", "mal:9/8/1/0"): {"seconds": 17, "activity": NOW},
                      ("pending", "mal:9/8/2/0"): dict(pending, key="mal:9/8/2/0", account="m1",
                                                       base=dict(pending["base"], viewer="mal:9")),
                      ("anilist-updates", "global"): {"step": False, "dates": True, "score_prompt": True, "list": "both",
                                                      "disagree": "ask", "score_format": "POINT_100", "view": "covers"},
                      ("list-undo", "7/last"): {"id": "u", "media": 8, "title": "Show", "fields": {"progress": 1}, "after": {"progress": 2},
                                                "added": False, "removed": False, "names": [], "time": NOW},
                      ("choice", "title:show|"): {"provider": "anilist", "id": 8, "label": "Show"},
                      ("choice", "title:clip|"): {"provider": "none", "label": "Clip"},
                      ("personal-videos", "global"): {"mode": "ask", "folders": ["C:/Camera"]},
                      ("recognition-prompt", "global"): {"level": "often", "seconds": 0},
                      ("panel-theme", "global"): {"preset": "light"},
                      ("panel-options", "global"): {"density": "compact", "accent": "cover", "zoom": 120, "lock_place": True}})
    with contextlib.closing(sqlite3.connect(database)) as db, db:
        for (category, scope), value in SENTINELS.items():
            db.execute("INSERT OR REPLACE INTO records VALUES(?,?,?)", (category, scope, json.dumps(value)))

    install(config, old)
    run(config, CORNER, "old")
    assert check(database, "old")["panel"]["position"] == "bottom-right", "The older release did not save"

    # A new window keeps the database open while the older release's Python writes to it.
    install(config, new)
    runtime = old / "scripts/mpv-rich-presence/runtime/python.exe"
    writer = (
        "import sqlite3,sys,json\n"
        "db=sqlite3.connect(sys.argv[1],isolation_level=None,timeout=4)\n"
        "for i in range(200):\n"
        "    db.execute(\"INSERT INTO records VALUES('watch',?,?) ON CONFLICT(category,scope) DO UPDATE SET value=excluded.value\","
        "('mixed/%d'%(i%10),json.dumps({'seconds':i})))\n"
        "    db.execute('SELECT count(*) FROM records').fetchone()\n"
    )

    def write_from_old():
        time.sleep(2)
        subprocess.run([str(runtime) if runtime.is_file() else sys.executable, "-I", "-c", writer, str(database)],
                       check=True, timeout=60)

    run(config, None, "mixed", wait=write_from_old)
    check(database, "mixed")

    run(config, CLEAN, "new-again")
    saved = check(database, "new again")
    assert saved["panel"]["position"] == "bottom-right", "The new build lost the older release's change"
    print("Upgrade, downgrade, mixed windows and upgrade again kept every row in WAL mode.")
