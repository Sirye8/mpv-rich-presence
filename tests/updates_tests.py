# SPDX-License-Identifier: AGPL-3.0-or-later
"""Updates from GitHub releases against stand-ins for the downloads, and a first install of mpv-aura-osd."""
import hashlib
import io
import json
import os
from pathlib import Path
import sqlite3
import stat
import sys
import tempfile
import unittest
from unittest import mock
import urllib.error
import zipfile

sys.path.insert(0, str(Path(__file__).resolve().parents[1] / "script-modules/mpv-rich-presence"))
import updates

PLUGIN = "rich-presence.dll" if os.name == "nt" else "rich-presence.so"
OWN = "scripts/mpv-rich-presence/"


def package(version, **extra):
    files = {"LICENSE": "x", "licenses/LICENSE-a": "x", "script-opts/rich-presence.conf": "on=new",
             "scripts/" + PLUGIN: "plugin " + version, OWN + "main.lua": "main " + version,
             OWN + "titles.sqlite3": "titles " + version, OWN + "modules/backend.py": "backend " + version,
             OWN + "modules/same.lua": "same", OWN + "modules/added.lua": "added", OWN + "runtime/python.exe": "python " + version,
             OWN + "build-info.json": json.dumps({"version": version})}
    files.update(extra)
    return {name: value for name, value in files.items() if value is not None}


def archive(files):
    data = io.BytesIO()
    with zipfile.ZipFile(data, "w") as out:
        for name, value in files.items():
            out.writestr(name, value)
    return data.getvalue()


class Base(unittest.TestCase):
    def setUp(self):
        place = tempfile.TemporaryDirectory()
        self.addCleanup(place.cleanup)
        self.home = Path(place.name)
        self.directory = self.home / "scripts/mpv-rich-presence"
        self.write({"scripts/" + PLUGIN: "plugin 3.2", OWN + "main.lua": "main 3.2", OWN + "titles.sqlite3": "titles 3.2",
                    OWN + "modules/backend.py": "backend 3.2", OWN + "modules/same.lua": "same",
                    OWN + "runtime/python.exe": "python 3.2", OWN + "build-info.json": json.dumps({"version": "3.2"}),
                    OWN + "rich-presence-settings.json": "mine", "script-opts/rich-presence.conf": "on=mine",
                    "scripts/other.lua": "other", "mpv.conf": "vo=gpu-next"})
        db = sqlite3.connect(self.directory / "data.sqlite3")
        db.execute("CREATE TABLE records(category TEXT,scope TEXT,value TEXT,PRIMARY KEY(category,scope))")
        db.commit()
        db.close()
        self.web, self.asked, self.releases = {}, [], {}
        name = "mpv-rich-presence-windows-x64.zip" if os.name == "nt" else "mpv-rich-presence-linux-x64.zip"
        self.asset = name
        for patch in (mock.patch.object(updates, "fetch", self.fetch), mock.patch.object(updates, "asset_name", lambda: name),
                      mock.patch.object(updates.time, "sleep", lambda _: None)):
            patch.start()
            self.addCleanup(patch.stop)
        self.updates = updates.Updates(self.directory)

    def write(self, files):
        for name, value in files.items():
            (self.home / name).parent.mkdir(parents=True, exist_ok=True)
            (self.home / name).write_text(value)

    def read(self, name):
        return (self.home / name).read_text()

    def everything(self):
        return {path.relative_to(self.home).as_posix(): path.read_bytes() for path in self.home.rglob("*")
                if path.is_file() and "updates" not in path.parts}

    def settings(self, **values):
        db = sqlite3.connect(self.directory / "data.sqlite3")
        db.execute("INSERT OR REPLACE INTO records VALUES('panel-options','global',?)", (json.dumps(values),))
        db.commit()
        db.close()

    def publish(self, version, files=None, repo=updates.REPO, asset=None, digest=None, data=None, **more):
        asset, data = asset or self.asset, data or archive(files or package(version))
        base = f"https://github.com/{repo}/releases/download/v{version}/{asset}"
        self.web[base] = data
        self.web[base + ".sha256"] = f"{digest or hashlib.sha256(data).hexdigest()}  {asset}\n".encode()
        self.web[updates.API.format(repo)] = json.dumps(dict({"tag_name": "v" + version, "assets": [
            {"name": asset, "size": len(data)}, {"name": asset + ".sha256", "size": 99}]}, **more)).encode()

    def fetch(self, url, limit, target=None, digest=None):
        self.asked.append(url)
        if url not in self.web:
            raise urllib.error.HTTPError(url, 404, "Not Found", {}, io.BytesIO())
        if isinstance(self.web[url], Exception):
            raise self.web[url]
        if target:
            target.write(self.web[url])
            digest.update(self.web[url])
        return self.web[url]

    def run_(self, command):
        return updates.run(command, self.directory)


class UpdateTests(Base):
    def test_an_update_replaces_the_program_and_nothing_else(self):
        self.publish("3.3")
        before = self.everything()
        found = self.run_("check")
        self.assertEqual((found["version"], found["latest"], found["ready"]), ("3.2", "3.3", ""))
        self.assertEqual(self.run_("install")["ready"], "3.3")
        self.assertEqual(self.everything(), before, "Files changed while mpv was still open")
        self.assertTrue(self.updates.apply())
        after = self.everything()
        for name, value in package("3.3").items():
            if name.startswith("scripts/"):
                self.assertEqual(after[name], value.encode(), name)
        for name in ("script-opts/rich-presence.conf", "mpv.conf", "scripts/other.lua", OWN + "data.sqlite3",
                     OWN + "rich-presence-settings.json"):
            self.assertEqual(after[name], before[name], name)
        self.assertEqual(set(after) - set(before), {OWN + "modules/added.lua"})
        self.assertEqual((self.directory / "updates/backup" / OWN / "main.lua").read_text(), "main 3.2")
        self.assertFalse((self.directory / "updates/staged").exists())
        self.assertEqual(self.run_("auto").get("tell"), "updated")
        self.assertNotIn("tell", self.run_("auto"))

    def test_versions_compare_as_numbers_and_never_go_back(self):
        self.publish("3.10")
        self.assertEqual(self.run_("check")["latest"], "3.10")
        self.publish("3.1")
        self.assertEqual(self.run_("check")["latest"], "")
        self.assertIn("latest version", self.run_("install")["error"])
        self.publish("3.3")
        self.run_("install")
        self.write({OWN + "build-info.json": json.dumps({"version": "3.4"})})  # Updated by hand meanwhile.
        self.assertFalse(self.updates.apply())
        self.assertEqual(self.read(OWN + "main.lua"), "main 3.2")

    def test_a_download_that_does_not_match_is_refused(self):
        self.publish("3.3", digest="0" * 64)
        self.assertIn("checksum", self.run_("install")["error"])
        self.publish("3.3", assets=[{"name": self.asset, "digest": "sha256:" + "1" * 64}, {"name": self.asset + ".sha256"}])
        self.assertIn("checksum", self.run_("install")["error"])
        self.publish("3.3", assets=[{"name": self.asset}])
        self.assertIn("no package", self.run_("install")["error"])
        self.assertEqual(self.run_("status")["ready"], "")
        self.assertFalse((self.directory / "updates/staged").exists())

    def test_unsafe_or_incomplete_packages_are_refused(self):
        for bad in ("../evil.lua", "scripts/../../evil.lua", "/evil.lua", "C:/evil.lua", "scripts\\evil.lua",
                    OWN + "modules/../../../evil.lua", OWN + "modules/x:y"):
            info = zipfile.ZipInfo("x")
            info.filename = bad
            data = io.BytesIO()
            with zipfile.ZipFile(data, "w") as out:
                for name, value in package("3.3").items():
                    out.writestr(name, value)
                out.writestr(info, "evil")
            data = data.getvalue()
            if "\\" in bad and os.name == "nt":
                continue  # Python turns these into / here, which makes them ordinary names.
            self.publish("3.3", data=data)
            self.assertIn("unsafe", self.run_("install").get("error", ""), bad)
        link = zipfile.ZipInfo(OWN + "modules/link.lua")
        link.external_attr = (stat.S_IFLNK | 0o777) << 16
        data = io.BytesIO()
        with zipfile.ZipFile(data, "w") as out:
            out.writestr(link, "/etc/passwd")
        self.publish("3.3", data=data.getvalue())
        self.assertIn("unsafe", self.run_("install")["error"])
        for gone in (OWN + "main.lua", "scripts/" + PLUGIN, OWN + "modules/backend.py"):
            self.publish("3.3", package("3.3", **{gone: None}))
            self.assertIn("not complete", self.run_("install")["error"])
        self.publish("3.3", package("3.4"))
        self.assertIn("not complete", self.run_("install")["error"])
        self.publish("3.3", data=b"not a zip")
        self.assertTrue(self.run_("install")["error"])
        self.assertFalse(list(self.home.parent.glob("evil*")))

    def test_only_github_is_asked(self):
        for url, good in (("https://github.com/a", True), ("https://objects.githubusercontent.com/a", True),
                          ("http://github.com/a", False), ("https://github.com.evil.example/a", False),
                          ("https://evilgithubusercontent.com/a", False), ("https://x@github.com/a", False), ("file:///c:/a", False)):
            self.assertEqual(updates.trusted(url), good, url)

    def test_it_looks_once_a_day_and_only_if_allowed(self):
        self.publish("3.3")
        self.settings(update_check=False)
        self.run_("auto")
        self.assertEqual(self.asked, [])
        self.settings(magnetic=True)
        found = self.run_("auto")
        self.assertTrue(found["news"])
        self.assertEqual((found["latest"], found["ready"]), ("3.3", ""))
        asked = len(self.asked)
        self.assertNotIn("news", self.run_("auto"))
        self.assertEqual(len(self.asked), asked)
        with mock.patch.object(updates.time, "time", lambda now=updates.time.time(): now + updates.DAY + 5):
            self.assertTrue(self.run_("auto")["news"])

    def test_it_installs_by_itself_only_when_that_is_on(self):
        self.publish("3.3")
        self.settings(update_auto=True)
        self.assertEqual(self.run_("auto")["ready"], "3.3")
        self.assertEqual(self.run_("cancel")["ready"], "")

    def test_settings_that_cannot_be_read_mean_no(self):
        self.publish("3.3")
        (self.directory / "data.sqlite3").write_bytes(b"broken")
        self.run_("auto")
        self.assertEqual(self.asked, [])

    def test_a_failed_look_is_repeated_after_an_hour(self):
        self.web[updates.API.format(updates.REPO)] = urllib.error.URLError("offline")
        self.assertNotIn("error", self.run_("auto"))
        self.assertIn("reached", self.run_("check")["error"])
        self.publish("3.3")
        self.assertNotIn("news", self.run_("auto"))
        with mock.patch.object(updates.time, "time", lambda now=updates.time.time(): now + 3700):
            self.assertTrue(self.run_("auto")["news"])

    def test_an_open_window_keeps_the_old_files(self):
        self.publish("3.3")
        self.run_("install")
        before = self.everything()
        with mock.patch.object(self.updates, "in_use", lambda: True):
            self.assertFalse(self.updates.apply(wait=0))
        self.assertEqual(self.everything(), before)
        self.assertTrue(self.updates.apply())

    def test_a_failure_halfway_puts_everything_back(self):
        self.publish("3.3")
        self.run_("install")
        before, put, done = self.everything(), self.updates.put, []

        def failing(source, target):
            if "staged" in source.parts:
                if len(done) == 3:
                    raise OSError("disk")
                done.append(target)
            put(source, target)

        with mock.patch.object(self.updates, "put", failing):
            self.assertFalse(self.updates.apply())
        self.assertEqual(self.everything(), before)
        self.assertEqual(self.run_("auto").get("tell"), "failed")
        self.settings(update_auto=True)
        self.assertEqual(self.run_("auto")["ready"], "", "A failed version was fetched again by itself")
        self.assertEqual(self.run_("install")["ready"], "3.3")

    def test_an_install_that_was_cut_off_is_finished_the_next_time(self):
        self.publish("3.3")
        self.run_("install")
        put, done = self.updates.put, []

        def killed(source, target):
            if len(done) == 3:
                raise KeyboardInterrupt
            done.append(target)
            put(source, target)

        with mock.patch.object(self.updates, "put", killed), self.assertRaises(KeyboardInterrupt):
            self.updates.apply()
        self.assertEqual(self.updates.version, "3.2")
        self.assertTrue(updates.Updates(self.directory).apply())
        self.assertEqual(self.read(OWN + "main.lua"), "main 3.3")
        self.assertEqual((self.directory / "updates/backup" / OWN / "main.lua").read_text(), "main 3.2")

    def test_files_that_were_still_in_use_go_the_next_time(self):
        old = OWN + "runtime/python.exe.old"
        self.write({old: "x", "scripts/mine.old": "x"})
        (self.directory / "updates").mkdir()
        self.updates.remember(leftover=[old, "scripts/mine.old", OWN + "modules/../../mine.old"])
        self.run_("auto")
        self.assertFalse((self.home / old).exists())
        self.assertTrue((self.home / "scripts/mine.old").exists())
        self.assertNotIn("leftover", updates.read_json(self.updates.state_file))

    def test_damaged_prepared_files_are_not_used(self):
        self.publish("3.3")
        self.run_("install")
        (self.directory / "updates/staged" / OWN / "main.lua").write_text("changed")
        before = self.everything()
        self.assertFalse(self.updates.apply())
        self.assertEqual(self.everything(), before)

    def test_two_windows_do_not_get_in_each_others_way(self):
        self.publish("3.3")
        with updates.Updates(self.directory).alone():
            self.assertNotIn("error", self.run_("auto"))
            self.assertIn("Another mpv window", self.run_("install")["error"])
        self.assertEqual(self.asked, [])

    def test_a_source_copy_is_left_alone(self):
        (self.directory / "build-info.json").unlink()
        self.publish("3.3")
        self.run_("auto")
        self.assertEqual(self.asked, [])
        self.assertIn("source", self.run_("check")["error"])

    @unittest.skipUnless(os.name == "nt", "Only Windows locks a running program")
    def test_a_running_program_can_be_replaced(self):
        import shutil
        import subprocess

        target = self.home / "running.exe"
        shutil.copy2(os.environ["SystemRoot"] + "/System32/PING.EXE", target)
        process = subprocess.Popen([target, "-n", "30", "127.0.0.1"], stdout=subprocess.DEVNULL)
        try:
            self.write({"new": "new"})
            self.updates.leftover = []
            self.updates.put(self.home / "new", target)
            self.assertEqual(target.read_text(), "new")
            self.assertEqual(self.updates.leftover, [self.home / "running.exe.old"])
        finally:
            process.kill()
            process.wait()


class CompanionTests(Base):
    def setUp(self):
        super().setUp()
        self.files = {"README.md": "x", "fonts/AuraInter-Regular.ttf": "font", "scripts/aura/main.lua": "aura",
                      "scripts/aura/lib/app.lua": "app", "scripts/uosc.lua": "stand-in", "script-opts/aura.conf": "theirs"}

    def release(self, **more):
        self.publish("1.0", self.files, repo=updates.COMPANION, asset="mpv-aura-osd-v1.0.zip", **more)

    def test_without_a_release_it_is_not_available(self):
        self.assertEqual(self.run_("companion")["companion"], {"available": False})
        self.assertEqual(self.run_("get-companion")["companion"], {"available": False})

    def test_looking_downloads_nothing(self):
        self.release()
        before = self.everything()
        found = self.run_("companion")["companion"]
        self.assertEqual((found["version"], found["available"]), ("1.0", True))
        self.assertGreater(found["size"], 0)
        self.assertEqual(self.everything(), before)
        self.assertEqual(len(self.asked), 1)

    def test_it_only_adds_files(self):
        self.release()
        self.write({"script-opts/aura.conf": "mine", "scripts/uosc/main.lua": "uosc"})
        before = self.everything()
        done = self.run_("get-companion")["companion"]
        self.assertEqual((done["installed"], done["others"]), (True, ["uosc"]))
        after = self.everything()
        self.assertEqual({name: after[name] for name in before}, before)
        self.assertEqual(set(after) - set(before), {"fonts/AuraInter-Regular.ttf", "scripts/aura/main.lua", "scripts/aura/lib/app.lua"})
        self.assertIn("already", self.run_("companion")["error"])

    def test_a_failure_takes_its_files_out_again(self):
        self.release()
        before, copy, done = self.everything(), updates.shutil.copy2, []

        def failing(source, target):
            if len(done) == 2:
                raise OSError("disk")
            done.append(target)
            return copy(source, target)

        with mock.patch.object(updates.shutil, "copy2", failing):
            self.assertTrue(self.run_("get-companion")["error"])
        self.assertEqual(self.everything(), before)
        self.assertFalse((self.home / "fonts").exists() or (self.home / "scripts/aura").exists())
        self.release(digest="0" * 64)
        self.assertIn("checksum", self.run_("get-companion")["error"])
        self.assertEqual(self.everything(), before)


if __name__ == "__main__":
    unittest.main()
