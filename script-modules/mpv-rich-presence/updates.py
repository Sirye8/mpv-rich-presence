# SPDX-License-Identifier: AGPL-3.0-or-later
"""Updates from the GitHub releases of this project, and a first install of mpv-aura-osd.

It runs as a program of its own: updates.py <command> <scripts/mpv-rich-presence folder> [...]. A new version is
downloaded, checked and unpacked beside the installed one. Its files only take their places after the last mpv window
has closed, because Windows keeps the plugin locked until then. Settings, history and the conf are never written.
"""

import contextlib
import hashlib
import json
import os
from pathlib import Path, PurePosixPath
import re
import shutil
import sqlite3
import stat
import sys
import tempfile
import time
import urllib.error
import urllib.parse
import urllib.request
import zipfile

API = "https://api.github.com/repos/{}/releases/latest"
SITE = "https://github.com/{}/releases/{}"
HOSTS = ("api.github.com", "github.com", ".githubusercontent.com")
REPO = "Sirye8/mpv-rich-presence"
COMPANION = "Sirye8/mpv-aura-osd"
USER_AGENT = "mpv-rich-presence"
TAG = re.compile(r"v(\d{1,4}\.\d{1,4}(?:\.\d{1,4})?)")
DAY = 24 * 3600
MAX_DOWNLOAD = 200 * 1024 * 1024
MAX_UNPACKED = 600 * 1024 * 1024
# What belongs to the program. Everything else in the package, above all script-opts, stays as the user has it.
OWN = re.compile(r"scripts/(?:rich-presence\.(?:dll|so)|mpv-rich-presence/(?:main\.lua|titles\.sqlite3|build-info\.json|(?:modules|runtime)/.+))")
NEEDED = ("scripts/mpv-rich-presence/main.lua", "scripts/mpv-rich-presence/build-info.json",
          "scripts/mpv-rich-presence/modules/backend.py", "scripts/mpv-rich-presence/titles.sqlite3")


class UpdateError(Exception):
    pass


def number(version):
    return tuple(int(part) for part in str(version).split("."))


def asset_name():
    import platform

    machine = platform.machine().lower()
    if machine in ("amd64", "x86_64"):
        if os.name == "nt":
            return "mpv-rich-presence-windows-x64.zip"
        if sys.platform.startswith("linux"):
            return "mpv-rich-presence-linux-x64.zip"
    raise UpdateError("There is no ready package for this computer.")


# Downloads --------------------------------------------------------------------


def trusted(url):
    parts = urllib.parse.urlsplit(url)
    host = parts.hostname or ""
    return parts.scheme == "https" and parts.username is None and \
        any(host.endswith(name) if name.startswith(".") else host == name for name in HOSTS)


class GitHubOnly(urllib.request.HTTPRedirectHandler):
    def redirect_request(self, req, fp, code, msg, headers, newurl):
        if not trusted(newurl):
            raise UpdateError("GitHub sent the download somewhere else.")
        return super().redirect_request(req, fp, code, msg, headers, newurl)


def fetch(url, limit, target=None, digest=None):
    """Read a file from GitHub into memory, or into an open file while its sum is taken."""
    if not trusted(url):
        raise UpdateError("This is not a GitHub address.")
    request = urllib.request.Request(url, headers={"User-Agent": USER_AGENT, "Accept": "application/vnd.github+json"
                                                   if "api." in url else "*/*"})
    data, size = [], 0
    with urllib.request.build_opener(GitHubOnly).open(request, timeout=20) as response:
        while chunk := response.read(256 * 1024):
            size += len(chunk)
            if size > limit:
                raise UpdateError("The download is larger than expected.")
            if target:
                target.write(chunk)
                digest.update(chunk)
            else:
                data.append(chunk)
    return b"".join(data)


def latest(repo):
    """The newest release, or None when the project has none yet."""
    try:
        release = json.loads(fetch(API.format(repo), 4 * 1024 * 1024))
    except urllib.error.HTTPError as exc:
        if exc.code == 404:
            return None
        if exc.code in (403, 429):
            raise UpdateError("GitHub is busy. Try again in an hour.") from None
        raise
    tag = TAG.fullmatch(str(release.get("tag_name")))
    if not tag or release.get("draft") or release.get("prerelease"):
        raise UpdateError("The latest release has no usable version.")
    return {"version": tag[1], "tag": tag[0], "assets": {
        str(one.get("name")): one for one in release.get("assets") or [] if isinstance(one, dict)}}


def size_of(release, name):
    size = (release["assets"].get(name) or {}).get("size")
    return size if type(size) is int and size > 0 else 0


def download(repo, release, name, target):
    """Save one file of a release. It has to match the sum that was published with it."""
    if name not in release["assets"] or name + ".sha256" not in release["assets"]:
        raise UpdateError("The release has no package for this computer.")
    base = SITE.format(repo, "download/" + release["tag"]) + "/"
    line = fetch(base + name + ".sha256", 4096).decode("ascii", "replace").split()
    if len(line) != 2 or not re.fullmatch("[0-9a-fA-F]{64}", line[0]) or line[1].lstrip("*") != name:
        raise UpdateError("The checksum file of the release can't be read.")
    digest = hashlib.sha256()
    with open(target, "wb") as file:
        fetch(base + name, MAX_DOWNLOAD, file, digest)
    sums = {line[0].lower()}
    # GitHub's own sum of the file, when it gives one.
    if (own := str(release["assets"][name].get("digest") or "")).startswith("sha256:"):
        sums.add(own[7:].lower())
    if sums != {digest.hexdigest()}:
        raise UpdateError("The download doesn't match its checksum, so nothing was installed.")


def members(archive):
    """The files of a package with safe names."""
    total = 0
    for info in archive.infolist():
        name = info.filename
        if info.is_dir():
            continue
        parts = name.split("/")
        if "\\" in name or ":" in name or "\0" in name or any(part.strip(" .") == "" for part in parts) \
                or stat.S_ISLNK(info.external_attr >> 16):
            raise UpdateError("The package has a file with an unsafe name.")
        total += info.file_size
        if total > MAX_UNPACKED:
            raise UpdateError("The package is larger than expected.")
        yield info


def unpack(archive, info, target):
    target.parent.mkdir(parents=True, exist_ok=True)
    digest = hashlib.sha256()
    with archive.open(info) as source, open(target, "wb") as file:
        while chunk := source.read(1024 * 1024):
            file.write(chunk)
            digest.update(chunk)
    if os.name != "nt" and info.external_attr >> 16 & 0o100:
        target.chmod(0o755)
    return digest.hexdigest()


def sum_of(path):
    digest = hashlib.sha256()
    with open(path, "rb") as file:
        while chunk := file.read(1024 * 1024):
            digest.update(chunk)
    return digest.hexdigest()


# Updating this project --------------------------------------------------------


def read_json(path):
    try:
        value = json.loads(path.read_text(encoding="utf-8"))
        return value if isinstance(value, dict) else {}
    except (OSError, ValueError):
        return {}


def write_json(path, value):
    part = path.with_suffix(".part")
    part.write_text(json.dumps(value), encoding="utf-8")
    os.replace(part, path)


def patient(action, *args):
    """A virus scanner can hold a new file for a moment."""
    for wait in (.1, .3, .6, 1, 2, 0):
        try:
            return action(*args)
        except PermissionError:
            if not wait:
                raise
            time.sleep(wait)


class Updates:
    def __init__(self, directory):
        self.directory = Path(directory)
        self.home = self.directory.parent.parent
        self.folder = self.directory / "updates"
        self.state_file = self.folder / "state.json"
        self.staged, self.plan_file = self.folder / "staged", self.folder / "staged.json"
        self.backup, self.journal = self.folder / "backup", self.folder / "installing.json"

    @property
    def version(self):
        version = str(read_json(self.directory / "build-info.json").get("version") or "")
        return version if TAG.fullmatch("v" + version) else ""

    @contextlib.contextmanager
    def alone(self):
        """One window at a time. The system lets go of the lock when the program ends."""
        self.folder.mkdir(exist_ok=True)
        with open(self.folder / "lock", "a+b") as file:
            try:
                if os.name == "nt":
                    import msvcrt

                    file.seek(0)
                    msvcrt.locking(file.fileno(), msvcrt.LK_NBLCK, 1)
                else:
                    import fcntl

                    fcntl.flock(file, fcntl.LOCK_EX | fcntl.LOCK_NB)
            except OSError:
                raise UpdateError("Another mpv window is working on an update.") from None
            yield

    def remember(self, **values):
        state = dict(read_json(self.state_file), **values)
        write_json(self.state_file, {key: value for key, value in state.items() if value is not None})

    def settings(self):
        """The two switches, read from the saved settings without changing anything there."""
        values = {}
        try:
            uri = (self.directory / "data.sqlite3").absolute().as_uri() + "?mode=ro"
            with contextlib.closing(sqlite3.connect(uri, uri=True, timeout=4)) as db:
                row = db.execute("SELECT value FROM records WHERE category='panel-options' AND scope='global'").fetchone()
                values = json.loads(row[0]) if row else {}
        except (sqlite3.Error, ValueError, OSError):
            return False, False  # Not readable now, so nothing happens without being asked for.
        return values.get("update_check") is not False, values.get("update_auto") is True

    def status(self, **more):
        state, version = read_json(self.state_file), self.version
        found = str(state.get("latest") or "")
        newer = bool(version and TAG.fullmatch("v" + found) and number(found) > number(version))
        ready = str(read_json(self.plan_file).get("version") or "")
        result = {"version": version, "latest": found if newer else "", "size": state.get("size", 0) if newer else 0,
                  "checked": state.get("checked", 0), "ready": ready if ready and version and number(ready) > number(version) else "",
                  "failed": state.get("failed", ""), "updated": state.get("updated", "") if state.get("updated") == version else ""}
        return dict(result, **more)

    def check(self):
        if not self.version:
            raise UpdateError("This copy was built from source, so it can't be compared with a release.")
        release = latest(REPO)
        if not release:
            raise UpdateError("There is no release yet.")
        with contextlib.suppress(UpdateError):
            self.remember(size=size_of(release, asset_name()))
        self.remember(latest=release["version"], checked=int(time.time()))
        return release

    def prepare(self, release):
        """Download a release and put its files beside the installed ones."""
        if self.version and number(release["version"]) <= number(self.version):
            raise UpdateError("You already have the latest version.")
        if read_json(self.plan_file).get("version") == release["version"]:
            return
        plugin = self.home / "scripts" / ("rich-presence.dll" if os.name == "nt" else "rich-presence.so")
        if not plugin.is_file() or any(path.is_symlink() for path in (plugin, self.directory, self.directory / "modules")):
            raise UpdateError("This install is arranged differently from the package. Update it by hand.")
        name = asset_name()
        self.discard()
        try:
            with tempfile.TemporaryDirectory(dir=self.folder) as place:
                package = Path(place) / "package.zip"
                download(REPO, release, name, package)
                with zipfile.ZipFile(package) as archive:
                    files = {info.filename: unpack(archive, info, self.staged / info.filename)
                             for info in members(archive) if OWN.fullmatch(info.filename)}
            inside = str(read_json(self.staged / NEEDED[1]).get("version"))
            if inside != release["version"] or any(one not in files for one in (*NEEDED, "scripts/" + plugin.name)):
                raise UpdateError("The package is not complete, so nothing was installed.")
            write_json(self.plan_file, {"version": release["version"], "files": files})
        except BaseException:
            self.discard()
            raise
        self.remember(failed=None)

    def discard(self):
        self.plan_file.unlink(missing_ok=True)
        shutil.rmtree(self.staged, ignore_errors=True)

    def auto(self):
        """What happens by itself: look once a day, and download only if that was switched on."""
        wanted, install = self.settings()
        state = read_json(self.state_file)
        if state.get("leftover"):
            self.tidy()
        for key in ("updated", "failed"):  # How the last update went is told once.
            if state.get(key) and state.get("told") != key + state[key]:
                self.remember(told=key + state[key])
                return self.status(tell=key)
        now = time.time()
        if not wanted or not self.version or 0 <= now - state.get("tried", 0) < DAY:
            return self.status()
        try:
            self.remember(tried=int(now))
            release = self.check()
            if number(release["version"]) <= number(self.version):
                return self.status()
            if install and state.get("failed") != release["version"]:
                self.prepare(release)
        except (UpdateError, urllib.error.URLError, OSError, ValueError, zipfile.BadZipFile):
            self.remember(tried=int(now) - DAY + 3600)  # Again in an hour.
            return self.status()
        return self.status(news=True)

    # Installing ---------------------------------------------------------------

    def in_use(self):
        """Whether any mpv still has the plugin loaded."""
        if os.name == "nt":
            plugin = self.home / "scripts" / "rich-presence.dll"
            try:
                with open(plugin, "r+b"):
                    return False
            except FileNotFoundError:
                return False
            except OSError:
                return True
        plugin = os.path.realpath(self.home / "scripts" / "rich-presence.so")
        for maps in Path("/proc").glob("[0-9]*/maps"):
            with contextlib.suppress(OSError):
                if plugin in maps.read_text(errors="replace"):
                    return True
        return False

    def put(self, source, target):
        """Put a file in its place in one step. Windows lets a running program be renamed, but not replaced."""
        target.parent.mkdir(parents=True, exist_ok=True)
        try:
            os.replace(source, target)
        except PermissionError:
            aside = target.with_name(target.name + ".old")
            with contextlib.suppress(OSError):
                aside.unlink()
            if not target.exists() or aside.exists():
                return patient(os.replace, source, target)
            os.replace(target, aside)
            try:
                patient(os.replace, source, target)
            except BaseException:
                os.replace(aside, target)
                raise
            self.leftover.append(aside)

    def apply(self, wait=20):
        """Swap the files once no mpv uses them. What was stopped halfway is finished the next time."""
        deadline = time.monotonic() + wait
        while self.in_use():
            if time.monotonic() >= deadline:
                return False  # Another window is open. It does this when it closes.
            time.sleep(.25)
        with self.alone():
            plan = read_json(self.plan_file)
            files, version = plan.get("files"), plan.get("version")
            begun = read_json(self.journal)
            if not isinstance(files, dict) or not files or (self.version and number(version) <= number(self.version)
                                                            and begun.get("version") != version):
                self.discard()
                return False
            self.leftover = []
            resumed = begun.get("version") == version
            try:
                todo = []
                for name, digest in files.items():
                    if not OWN.fullmatch(name) or ".." in PurePosixPath(name).parts:
                        raise UpdateError("The prepared update is damaged.")
                    source, target = self.staged / name, self.home / name
                    if target.is_file() and sum_of(target) == digest:
                        continue
                    if not source.is_file() or sum_of(source) != digest:
                        raise UpdateError("The prepared update is damaged.")
                    todo.append(name)
                if not resumed:
                    shutil.rmtree(self.backup, ignore_errors=True)
                    begun = {"version": version, "from": self.version, "changed": [], "new": []}
                    for name in todo:
                        target = self.home / name
                        if target.is_file():
                            kept = self.backup / name
                            kept.parent.mkdir(parents=True, exist_ok=True)
                            shutil.copy2(target, kept)
                            begun["changed"].append(name)
                        else:
                            begun["new"].append(name)
                    write_json(self.journal, begun)
                # The version is written last, so a half-done update never looks finished.
                for name in sorted(todo, key=lambda name: name.endswith("build-info.json")):
                    self.put(self.staged / name, self.home / name)
            except (UpdateError, OSError):
                if begun.get("version") == version:
                    self.restore(begun)
                self.remember(failed=version)
                self.journal.unlink(missing_ok=True)
                self.discard()
                return False
            self.journal.unlink(missing_ok=True)
            self.discard()
            # The Python that runs this is among them, so its files can only go the next time.
            self.remember(updated=version, before=begun.get("from"), failed=None,
                          leftover=[path.relative_to(self.home).as_posix() for path in self.leftover])
            self.tidy()
            return True

    def tidy(self):
        left = []
        for name in read_json(self.state_file).get("leftover", []):
            if OWN.fullmatch(name.removesuffix(".old")) and ".." not in PurePosixPath(name).parts:
                try:
                    (self.home / name).unlink(missing_ok=True)
                except OSError:
                    left.append(name)
        self.remember(leftover=left or None)

    def restore(self, begun):
        for name in begun.get("changed", []):
            kept, target = self.backup / name, self.home / name
            if kept.is_file() and not (target.is_file() and sum_of(kept) == sum_of(target)):
                part = target.with_name(target.name + ".part")
                shutil.copy2(kept, part)
                self.put(part, target)
        for name in begun.get("new", []):
            with contextlib.suppress(OSError):
                (self.home / name).unlink()

    # mpv-aura-osd --------------------------------------------------------------

    def companion(self, install=False):
        """Look for a release of mpv-aura-osd, or install it. Files that are already there stay as they are."""
        if (self.home / "scripts" / "aura").exists():
            raise UpdateError("mpv-aura-osd is already in your mpv folder.")
        release = latest(COMPANION)
        if not release:
            return self.status(companion={"available": False})
        name = f"mpv-aura-osd-{release['tag']}.zip"
        found = {"available": True, "version": release["version"], "size": size_of(release, name)}
        if not install:
            return self.status(companion=found)
        made = []
        try:
            with tempfile.TemporaryDirectory(dir=self.folder) as place:
                package = Path(place) / "package.zip"
                download(COMPANION, release, name, package)
                with zipfile.ZipFile(package) as archive:
                    files = [info for info in members(archive)
                             if info.filename.split("/")[0] in ("fonts", "scripts", "script-opts")]
                    if not any(info.filename == "scripts/aura/main.lua" for info in files):
                        raise UpdateError("The package is not complete, so nothing was installed.")
                    # Unpacked in full before anything is put where mpv looks for it.
                    for info in files:
                        unpack(archive, info, Path(place) / "files" / info.filename)
                # A folder named uosc does the same as the small stand-in of that name.
                skip = {"scripts/uosc.lua"} if (self.home / "scripts" / "uosc").exists() else set()
                for info in files:
                    target = self.home / info.filename
                    if info.filename in skip or target.exists():
                        continue
                    missing = [one for one in target.parents if not one.exists()]
                    target.parent.mkdir(parents=True, exist_ok=True)
                    made[:0] = missing
                    shutil.copy2(Path(place) / "files" / info.filename, target)
                    made.insert(0, target)
        except BaseException:
            for path in made:
                with contextlib.suppress(OSError):
                    path.rmdir() if path.is_dir() else path.unlink()
            raise
        other = [name for name in ("uosc", "uosc.lua", "modernz.lua", "modernx.lua", "osc.lua")
                 if (path := self.home / "scripts" / name).exists() and path not in made]
        return self.status(companion=dict(found, installed=True, others=other))


def run(command, directory):
    updates = Updates(directory)
    try:
        if command == "status":
            return updates.status()
        if command == "apply":
            with contextlib.suppress(UpdateError):  # Another window's program is doing it.
                updates.apply()
            return {}
        with updates.alone():
            if command == "auto":
                return updates.auto()
            if command == "check":
                updates.check()
                return updates.status(news=True)
            if command == "install":
                updates.prepare(updates.check())
                return updates.status()
            if command == "cancel":
                if not updates.journal.exists():
                    updates.discard()
                return updates.status()
            if command in ("companion", "get-companion"):
                return updates.companion(install=command == "get-companion")
        raise UpdateError("Unknown command.")
    except UpdateError as exc:
        # Nobody asked for the daily look, so another window doing it is nothing to report.
        return updates.status() if command == "auto" else updates.status(error=str(exc))
    except urllib.error.URLError:
        return updates.status(error="GitHub can't be reached right now.")
    except (OSError, ValueError, zipfile.BadZipFile) as exc:
        kind = "Your mpv folder can't be written to." if isinstance(exc, PermissionError) else \
            "There is not enough space on the disk." if getattr(exc, "errno", None) == 28 else "The download was interrupted."
        return updates.status(error=kind)


if __name__ == "__main__":
    answer = run(sys.argv[1], sys.argv[2])
    if answer:
        print(json.dumps(answer))
