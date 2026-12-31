# SPDX-License-Identifier: AGPL-3.0-or-later
"""Optional off-thread account and metadata worker, one per interested player."""

import contextlib
from concurrent.futures import ThreadPoolExecutor
import hashlib
import json
import os
from pathlib import Path
import re
import secrets
import sqlite3
import sys
import threading
import time
from types import SimpleNamespace
import datetime
import urllib.error

# mpv starts Python in isolated mode. Load siblings only from this installation.
sys.path.insert(0, str(Path(__file__).resolve().parent))
from account import (
    AccountError,
    EntryChanged,
    RateLimited,
    SessionExpired,
    Unavailable,
    Vault,
    authorize,
    delete_entry,
    graphql,
    plan_dates,
    read_details,
    read_library,
    read_entry,
    read_extras,
    save_entry,
    save_extras,
    save_progress,
)
from providers import (
    candidate_by_id,
    candidates,
    details,
    fingerprint,
    fingerprint_match,
    NAME_FORMS,
    match_name,
    music_art,
    music_art_sources,
    music_artists,
    music_names,
    music_title,
    musicbrainz_album,
    musicbrainz_match,
    name_forms,
    same_name,
    tmdb_details,
    video_query,
    generic_clip,
)
from settings_transfer import export_settings, import_settings, summary as import_summary
import account
import lastfm
from library import ListTools
import listsync
import mal
import service_status
import sidecars

PUBLIC_EXCHANGE = "https://mpv-anilist-login.si-based.workers.dev"
MUSIC_RETRY_DELAYS = (5, 15)
VIDEO_RETRY_DELAYS = (5, 15)
DAY = 86400


def tv_rule_matches(rule, titles, year, provider_id, provider):
    if provider_id and (provider != "tmdb-tv" or str(rule["hit"]["id"]) != provider_id):
        return False
    if year and rule.get("year") and str(rule["year"]) != str(year):
        return False
    # Each title comes in both forms (see providers.NAME_FORMS): rules saved
    # by v2.9 and earlier hold only the split form, newer rules hold both.
    return all(forms & set(rule["titles"]) for forms in titles) if titles else rule.get("dedicated", False)


def plan_update(entry, episode, total, rewatch, phase, kept_status):
    """How an AniList entry should change when an episode is recorded, or None when it already has it."""
    remote_status = entry["status"]
    start_rewatch = bool(remote_status == "COMPLETED" and episode == 1 and rewatch and phase == "ready")
    if entry["progress"] >= episode and not start_rewatch:
        return None
    status_accepted = entry["id"] and remote_status is not None and remote_status == kept_status
    active_status = remote_status in ("CURRENT", "REPEATING") or status_accepted
    resume_rewatch = remote_status in ("PAUSED", "DROPPED") and phase == "active"
    rewatching = start_rewatch or resume_rewatch or remote_status == "REPEATING"
    finish_rewatch = rewatching and episode == total
    status = None
    if finish_rewatch:
        status = "COMPLETED"
    elif start_rewatch or resume_rewatch:
        status = "REPEATING"
    elif not active_status:
        # A film is finished once it is watched.
        status = "COMPLETED" if episode == total == 1 else "CURRENT"
    return dict(
        status=status,
        repeat_count=min(entry["repeat"] + 1, 1000) if finish_rewatch else None,
        start_rewatch=start_rewatch,
        can_advance=bool(entry["id"] and active_status and not start_rewatch and not resume_rewatch
                         and entry["progress"] + 1 == episode),
    )


class AniListSite:
    """AniList behind the calls that mal.Site offers for MyAnimeList."""

    name = "AniList"

    def read_entry(self, token, viewer, media):
        return read_entry(token, viewer, media)

    def final_status(self, status, base, target, total):
        return status  # AniList completes an entry by itself.

    def save_progress(self, *args, **options):
        return save_progress(*args, **options)

    def read_extras(self, token, entry):
        return read_extras(token, entry["id"])

    def save_extras(self, token, entry, **fields):
        save_extras(token, entry["id"], **fields)

    def read_details(self, token, entry):
        return read_details(token, entry)

    def read_library(self, token, viewer):
        return read_library(token, viewer)

    def save_entry(self, token, base, fields, valid):
        return save_entry(token, base, fields, valid)

    def delete_entry(self, token, base, valid):
        delete_entry(token, base, valid)


ANILIST = AniListSite()


def step_targets(before, target, status):
    """Episodes to send one at a time, so AniList activity lists each watched episode."""
    if before is None or target <= before + 1 or (status == "REPEATING" and target == 1):
        return [target]
    return list(range(before + 1, target + 1))


JOB_LABELS = {
    "read": "Reading your list entry",
    "write": "Updating your list",
    "accept": "Updating your list",
    "edit-entry": "Saving the list entry",
    "remove-entry": "Removing the list entry",
    "list-read": "Reading your list",
    "list-open": "Opening the anime",
    "list-step": "Recording the episode",
    "undo": "Undoing the change",
    "score": "Saving the score",
    "mal-connect": "Connecting MyAnimeList",
    "mal-disconnect": "Disconnecting MyAnimeList",
    "mal-send": "Sending waiting MyAnimeList updates",
    "check-pending": "Checking the update",
    "apply-pending": "Updating your list",
    "skip": "Skipping the update",
    "rearm": "Starting a new viewing cycle",
    "connect": "Connecting AniList",
    "disconnect": "Disconnecting AniList",
    "reset": "Resetting saved data",
    "reset-watch": "Clearing watch data",
    "clear": "Clearing saved records",
    "search": "Searching",
    "select": "Saving the match",
    "export-settings": "Exporting settings",
    "import-settings": "Importing settings",
    "lastfm-connect": "Connecting Last.fm",
    "lastfm-disconnect": "Disconnecting Last.fm",
    "lastfm-love": "Loving the track on Last.fm",
    "lastfm-unlove": "Removing the love on Last.fm",
    "lastfm-send": "Sending queued scrobbles",
}


def failure_message(job, exc):
    """Say which action failed and what to try, without internal error text."""
    action = JOB_LABELS.get((job or {}).get("op"), "The request")
    if isinstance(exc, AnotherWindowBusy):
        service = "Last.fm" if str((job or {}).get("op", "")).startswith("lastfm") else "your list"
        advice = f"Another mpv window is updating {service}. Try again in a moment."
    elif isinstance(exc, sqlite3.OperationalError) and "locked" in str(exc).lower():
        advice = "Saved data is busy in another mpv window. Try again in a moment."
    elif isinstance(exc, urllib.error.HTTPError):
        if exc.code in (401, 403):
            advice = "The service refused the sign-in. Reconnect the account and try again."
        elif exc.code == 429:
            advice = "The service is limiting requests. Try again in a minute."
        elif exc.code >= 500:
            advice = "The service is having problems. Try again later."
        else:
            advice = f"The service answered with error {exc.code}."
    elif isinstance(exc, (urllib.error.URLError, TimeoutError, ConnectionError)):
        advice = "The service could not be reached. Check the internet connection and try again."
    elif isinstance(exc, (OSError, sqlite3.Error)):
        advice = "Saved data could not be read or written. Check free disk space and try again."
    else:
        advice = "Try again. If it keeps failing, check Diagnostics."
    return f"{action} failed. {advice}"


class AnotherWindowBusy(Exception):
    """Another mpv window held the write lock for longer than LOCK_WAIT."""


# Seconds to wait for another window's write. A full AniList update can take about a minute.
LOCK_WAIT = 120


@contextlib.contextmanager
def serialized(directory, name="anilist-write.lock"):
    # Every site shares this file on purpose: older versions running in other windows still use it.
    path = directory / name
    with open(path, "a+b") as f:
        if os.name == "nt":
            import msvcrt

            if f.tell() == 0:
                f.write(b"0")
                f.flush()
            f.seek(0)
            lock = lambda: msvcrt.locking(f.fileno(), msvcrt.LK_NBLCK, 1)
            unlock = lambda: msvcrt.locking(f.fileno(), msvcrt.LK_UNLCK, 1)
        else:
            import fcntl

            lock = lambda: fcntl.flock(f, fcntl.LOCK_EX | fcntl.LOCK_NB)
            unlock = lambda: fcntl.flock(f, fcntl.LOCK_UN)
        # Poll instead of a blocking lock: Windows gives up after 10 seconds and reports a
        # disk error, and a lock held by a hung window would otherwise wait forever.
        deadline = time.monotonic() + LOCK_WAIT
        while True:
            try:
                lock()
                break
            except OSError:
                if time.monotonic() >= deadline:
                    raise AnotherWindowBusy("Another mpv window is updating your list.") from None
                time.sleep(0.1)
        try:
            yield
        finally:
            unlock()


class Worker(ListTools):
    def __init__(self, db_path, window, settings):
        self.db_path = db_path
        self.db = sqlite3.connect(db_path, isolation_level=None, timeout=4)
        account.shared_limit = account.SharedLimit(db_path)
        mal.shared_limit = account.SharedLimit(db_path, "MyAnimeList")
        self.mal_site = mal.Site(self.mal_id)
        self.notice_page = ""
        self.directory = Path(db_path).parent
        self.window = window
        self.settings = settings
        self.vault = Vault()
        self.previous = None
        self.tracking_probe = None
        self.resolved = None
        self.lookup_retry = 0
        self.music_attempts = 0
        self.video_attempts = 0
        self.expected = None
        self.step_pause = 4.0
        self.data_generation = None
        self.cache_generation = None
        self.lookup_pool = None
        self.artwork_pool = None
        self.lookup_valid = None
        self.listen_previous = None
        self.lastfm_retry = 0
        self.lastfm_backoff = 0

    def get(self, category, scope, default=None):
        row = self.db.execute(
            "SELECT value FROM records WHERE category=? AND scope=?", (category, scope)
        ).fetchone()
        return json.loads(row[0]) if row else ({} if default is None else default)

    def put(self, category, scope, value):
        if category in ("skipped", "history", "cycle") and "activity" not in value:
            value = dict(value, activity=time.time())
        self.db.execute(
            "INSERT INTO records VALUES(?,?,?) ON CONFLICT(category,scope) "
            "DO UPDATE SET value=excluded.value WHERE records.value<>excluded.value",
            (category, scope, json.dumps(value)),
        )

    def sweep_watch(self, *, force=False):
        now = time.time()
        if not force and now-self.get("watch-sweep", "global").get("time",0) < DAY:
            return
        with self.transaction():
            if not force and now-self.get("watch-sweep", "global").get("time",0) < DAY:
                return
            months = self.get("watch-retention", "global").get("months", 3)
            self.put("watch-sweep", "global", {"time":now})
            if months == 0:
                return
            # Older timers and completed updates already have wall-clock dates.
            # Undated records start their retention period when first seen.
            cutoff = now - months * 30 * DAY
            self.db.execute("""
                UPDATE records SET value=json_set(value,'$.activity',coalesce(
                    json_extract(value,'$.last_watched')/1000.0,json_extract(value,'$.time'),?))
                WHERE category IN ('watch','pending','skipped','history','cycle')
                  AND json_type(value,'$.activity') IS NULL
                """, (now,))
            cycles, series_activity = {}, {}
            intents = {scope for (scope,) in self.db.execute("SELECT scope FROM records WHERE category='write-intent'")}
            for category, scope, raw in self.db.execute(
                "SELECT category,scope,value FROM records WHERE category IN ('watch','pending','skipped','history','cycle')"
            ):
                value = json.loads(raw)
                parts = scope.split("/")
                if len(parts) != (2 if category == "cycle" else 4):
                    continue
                series = "/".join(parts[:2])
                number = str(value.get("number",0)) if category == "cycle" else parts[3]
                activity = max(value.get("activity") or 0, (value.get("last_watched") or 0)/1000)
                cycles.setdefault((series,number),[]).append((category,scope,activity))
                series_activity[series] = max(series_activity.get(series,0),activity)
            for (series,_), records in cycles.items():
                if series in intents or any(activity >= cutoff for _,_,activity in records):
                    continue
                self.db.executemany("DELETE FROM records WHERE category=? AND scope=?", (
                    (category,scope) for category,scope,_ in records
                    if category != "cycle" or series_activity[series] < cutoff
                ))
            self.db.execute("DELETE FROM records WHERE category IN ('watch-finished','watch-completed','watch-eof') "
                            "AND json_extract(value,'$.time') < ?", (cutoff,))

    def completed_in_window(self, scope, player):
        return player.get("session") is not None and self.get("watch-completed",scope).get("sessions",{}).get(self.window)==player["session"]

    def clear_completed_watch(self, scope, entry, total=0):
        """Called in the same transaction as the confirmed list-entry update."""
        finished = self.get("watch-finished",scope)
        if (entry.get("status") != "COMPLETED" or not finished or
            entry.get("progress",0) < finished["total"] or (total and total!=finished["total"]) or
            (finished.get("rewatch") and entry.get("repeat",0) <= finished.get("repeat",0))):
            return False
        sessions = {}
        viewer,media=scope.split("/")
        if str(self.tracker().get("id"))==viewer:
            for window, raw in self.db.execute("SELECT scope,value FROM records WHERE category='player'"):
                player=json.loads(raw)
                if player.get("media")==int(media) and player.get("session") is not None:
                    sessions[window]=player["session"]
        self.put("watch-completed",scope,{"sessions":sessions,"time":time.time()})
        self.db.execute("DELETE FROM records WHERE (category IN ('watch','pending','skipped','history') AND scope LIKE ?) "
                        "OR (category IN ('cycle','watch-finished') AND scope=?)",(scope+"/%",scope))
        return True

    def finish_watched_episode(self):
        account=self.tracker()
        if not account.get("id"):
            return
        events=self.db.execute("SELECT scope,value FROM records WHERE category='watch-eof'").fetchall()
        if events:
            with self.transaction():
                for window,raw in events:
                    event=json.loads(raw)
                    if self.get("watch-eof",window)!=event:
                        continue
                    self.delete("watch-eof",window)
                    if event.get("account")!=account.get("generation"):
                        continue
                    media,total=event["media"],event["total"]
                    scope=f"{account['id']}/{media}"
                    cycle=self.get("cycle",scope)
                    watch=self.get("watch",f"{scope}/{total}/{cycle.get('number',0)}")
                    speed=max(event.get("speed",1),0.01)
                    minimum=min(event["threshold"]*60, event["duration"]*.8/speed)
                    if (watch.get("elapsed",0)<minimum or not watch.get("last_watched") or
                        (not event.get("resume",True) and (watch.get("session")!=event.get("session") or watch.get("owner")!=window)) or
                        watch.get("position",0)<event["duration"]-max(3,speed*2.5) or
                        not 0 <= event["time"]-watch["last_watched"]/1000 <= 12):
                        continue
                    marker=cycle.get("rewatch")
                    self.put("watch-finished",scope,dict(total=total,time=event["time"],
                        session=event.get("session"),window=window,
                        rewatch=bool(marker and cycle.get("phase") in ("ready","active")),
                        repeat=marker[1] if marker else 0))
        rows=self.db.execute("SELECT scope,value FROM records WHERE category='watch-finished' AND scope LIKE ?",
                             (f"{account['id']}/%",)).fetchall()
        for scope,raw in rows:
            finished=json.loads(raw)
            if finished.get("retry",0)>time.time() or self.get("write-intent",scope):
                continue
            with self.transaction():
                if self.get("watch-finished",scope)!=finished:
                    continue
                self.put("watch-finished",scope,dict(finished,retry=time.time()+DAY))
            try:
                entry=self.site(account).read_entry(self.credential(account),account["id"],int(scope.split("/")[1]))
            except AccountError:
                continue
            with serialized(self.directory), self.transaction():
                current=self.get("watch-finished",scope)
                if (self.tracker().get("generation")==account.get("generation") and
                    current.get("time")==finished["time"] and not self.get("write-intent",scope)):
                    self.clear_completed_watch(scope,entry)
            break

    def delete(self, category, scope):
        self.db.execute(
            "DELETE FROM records WHERE category=? AND scope=?", (category, scope)
        )

    @contextlib.contextmanager
    def transaction(self):
        self.db.execute("BEGIN IMMEDIATE")
        try:
            yield
        except BaseException:
            self.db.rollback()
            raise
        else:
            self.db.commit()

    def reply(self, **fields):
        with self.transaction():
            account = self.tracker()
            player = self.get("player", self.window)
            generation, session = account.get("generation"), player.get("session")
            if self.expected and self.expected != (generation, session):
                return
            response = self.get("response", self.window)
            if (response.get("generation"), response.get("context")) != (
                generation,
                session,
            ):
                response = {}

            if "message" in fields and (
                self.notice_page or fields["message"] != response.get("message")
            ):
                fields["notice"] = secrets.token_hex(8)
                fields["notice_page"] = self.notice_page
            response.update(fields)
            response["undo"] = self.last_change(account)
            response["context"] = self.get("player", self.window).get("session")
            response["generation"] = generation
            self.put("response", self.window, response)

    def list_lock(self):
        return serialized(self.directory)

    def context(self, job, media=False):
        account = self.tracker()
        if job.get("account") != account.get("generation"):
            raise AccountError("Account changed. Review the action again.")
        player = self.get("player", self.window)
        if job.get("session") != player.get("session", 0) or (
            media
            and (job.get("media") != player.get("media") or not player.get("allowed"))
        ):
            raise AccountError("Playback or privacy settings changed.")
        return account, player

    def tracker(self):
        """The account whose list is tracked. With both sites it is AniList, and MyAnimeList follows.

        profile_store::tracking_account in store.cpp makes the same choice. MyAnimeList's records are kept
        under "mal:<id>", which v2.10 treats as another user's."""
        anilist = self.get("account", "current")
        chosen = self.update_options()["list"]
        if chosen == "anilist" or (chosen != "myanimelist" and anilist.get("id")):
            return anilist
        current = self.get("mal-account", "current")
        if not current.get("generation"):
            return {} if chosen == "myanimelist" else anilist
        return dict(current, id=f"mal:{current.get('id') or current['name']}", site="myanimelist")

    def follows(self):
        """Whether MyAnimeList also gets what is recorded on the tracked AniList account."""
        return self.update_options()["list"] != "anilist" and self.tracker().get("site") != "myanimelist"

    def site(self, account):
        return self.mal_site if account.get("site") == "myanimelist" else ANILIST

    def mark_expired(self, generation):
        for category in ("account", "mal-account"):
            current = self.get(category, "current")
            if generation and current.get("generation") == generation and not current.get("expired"):
                self.put(category, "current", dict(current, expired=True))

    def credential(self, account):
        if account.get("site") == "myanimelist":
            with mal.account_errors():
                return self.mal_token(account)
        if account.get("expired"):
            raise SessionExpired("Session expired. Reconnect to AniList.")
        token = self.vault.read(account.get("generation", ""))
        if not token:
            raise AccountError("Reconnect to AniList in this window.")
        return token

    def cycle(self, account, player):
        series = "%s/%s" % (account["id"], player["media"])
        return "%s/%s/%d" % (
            series,
            player["episode"],
            self.get("cycle", series).get("number", 0),
        )

    def clear_proposals(self, scope):
        self.db.execute(
            "DELETE FROM records WHERE category='pending' AND scope LIKE ?",
            (scope + "/%",),
        )

    def remember_entry(
        self, account, player, entry, *, prepare_rewatch=False, keep_status=False
    ):
        scope = f"{account['id']}/{player['media']}"
        previous = self.get("entry", scope)
        if (
            entry.get("id") is not None
            and entry.get("id") == previous.get("id")
            and (entry.get("updatedAt") or 0) < (previous.get("updatedAt") or 0)
        ):
            raise AccountError(f"{self.site(account).name} progress changed. Refresh and review the edit.")
        cycle = self.get("cycle", scope)
        marker = [entry["id"], entry["repeat"]]
        phase = cycle.get("phase")
        same_rewatch = cycle.get("rewatch") == marker
        repeating = entry["status"] == "REPEATING"
        preparing = (
            prepare_rewatch
            and entry["status"] == "COMPLETED"
            and player["episode"] == "1"
            and player["tracking"].get("rewatch")
        )
        if repeating or preparing:
            if not same_rewatch or (preparing and phase == "active"):
                cycle["number"] = cycle.get("number", 0) + 1
                self.clear_proposals(scope)
                self.delete("watch-finished",scope)
            phase = "active" if repeating else "ready"
            if cycle.get("phase")!=phase or not same_rewatch:
                self.put("cycle", scope, dict(cycle, rewatch=marker, phase=phase, activity=time.time()))
        elif (
            not (
                same_rewatch
                and (
                    (phase == "ready" and entry["status"] == "COMPLETED")
                    or (phase == "active" and entry["status"] in ("PAUSED", "DROPPED"))
                )
            )
            and phase
        ):
            self.put("cycle", scope, {"number": cycle.get("number", 0)})

        if previous and any(
            previous.get(field) != entry.get(field)
            for field in ("id", "progress", "status", "repeat", "updatedAt")
        ):
            self.clear_proposals(scope)
        cached = dict(entry, checked=time.time())
        if keep_status or (
            entry["id"] == previous.get("id")
            and entry["status"] is not None
            and entry["status"] == previous.get("keep_tracking_status")
        ):
            cached["keep_tracking_status"] = entry["status"]
        self.put("entry", scope, cached)
        return cached

    def tracked_context(self, job, episode, key=None):
        account, player = self.context(job, True)
        if (
            not player.get("watch_episode")
            or player.get("episode") != str(episode)
            or episode < 1
            or (player["total"] and episode > player["total"])
            or (key is not None and self.cycle(account, player) != key)
        ):
            raise AccountError("Return to the matched episode and review the update.")
        return account, player

    @staticmethod
    def active_tracking(player, modes):
        return (
            player.get("watch_episode")
            and player.get("watch")
            and player.get("allowed")
            and player.get("active")
            and player["tracking"].get("mode") in modes
            and abs(time.time() * 1000 - player.get("wall", 0)) <= 3000
        )

    def watch_record_applies(self, player, watch):
        return player["tracking"].get("resume", True) or (
            watch.get("owner") == self.window
            and watch.get("session") == player["session"]
        )

    def reached_threshold(self, player, watch):
        return self.watch_record_applies(player, watch) and (
            watch.get("elapsed", 0) >= 60 * player["tracking"].get("threshold", 15)
        )

    def finish_write(self, scope, intent, result):
        with self.transaction():
            self.remember_entry(
                intent["account"], intent["player"], result, keep_status=intent["keep_status"]
            )
            self.put("history", intent["key"], {
                "progress": result["progress"], "time": time.time(),
                "window": intent["window"], "session": intent["player"]["session"],
            })
            self.clear_proposals(scope)
            self.delete("write-intent", scope)
            self.clear_completed_watch(scope, result, intent["player"].get("total", 0))

    def recover_write(self, account, scope, intent):
        base = intent["base"]
        entry = self.site(account).read_entry(self.credential(account), base["viewer"], base["media"])
        expected = intent["expected"]
        if entry["id"] and all(entry[field] == value for field, value in expected.items()):
            self.finish_write(scope, intent, entry)
            return entry
        with self.transaction():
            self.remember_entry(intent["account"], intent["player"], entry)
            pending = self.get("pending", intent["key"])
            if pending:
                self.put("pending", intent["key"], dict(pending, needs_review=True))
            self.delete("write-intent", scope)
        raise AccountError("Previous update could not be confirmed. Review the current list entry.")

    def write(self, job):
        with serialized(self.directory):
            account, p = self.subject(job)
            if p.get("picked"):
                # Counts as the episode it moves to, so tracking does not offer that one again.
                p["episode"] = str(job["target"])
            base = job["base"]
            if (
                base.get("viewer") != account["id"]
                or base.get("session") != p["session"]
                or base.get("media") != p["media"]
            ):
                raise AccountError("The draft no longer belongs to this entry.")
            proposal = job.get("tracked_proposal")
            automatic = job.get("automatic")
            if (automatic and not proposal) or (
                proposal
                and (
                    proposal["account"] != account["generation"]
                    or proposal["episode"] != job["target"]
                )
            ):
                raise AccountError("This proposal has expired.")

            def validate():
                with self.transaction():
                    if not proposal:
                        self.subject(job)
                        return
                    key = proposal["key"]
                    _, player = self.tracked_context(job, proposal["episode"], key)
                    if (
                        self.get("pending", key) != proposal
                        or self.get("skipped", key)
                        or self.get("history", key)
                        or (
                            proposal.get("start_rewatch")
                            and not player["tracking"].get("rewatch")
                        )
                        or (
                            proposal.get("repeat_count") is not None
                            and player["total"] != proposal["episode"]
                        )
                    ):
                        raise AccountError("This proposal has expired.")
                    if automatic and (
                        not self.active_tracking(player, ("auto",))
                        or not self.reached_threshold(player, self.get("watch", key))
                    ):
                        raise AccountError("Automatic tracking is no longer eligible.")

            validate()
            token = self.credential(account)
            scope = f"{account['id']}/{p['media']}"
            if unresolved := self.get("write-intent", scope):
                self.recover_write(account, scope, unresolved)
                raise AccountError("Previous update was confirmed. Refresh before making another change.")
            intent = dict(
                account=account, player={k: p[k] for k in ("media", "session", "episode", "tracking", "total")},
                title=(proposal or {}).get("title") or p.get("match_title") or p.get("title") or "",
                key=proposal["key"] if proposal else self.cycle(account, p),
                window=self.window,
                keep_status=bool(proposal and job.get("keep_status") and
                                 (job.get("status") or base["status"]) == base["status"]),
            )
            try:
                result, intent = self.save_steps(
                    token, scope, base, job["target"], p["total"], job.get("status"),
                    job.get("repeat_count"), intent, validate, proposal,
                )
            except EntryChanged as exc:
                with self.transaction():
                    self.subject(job)
                    self.remember_entry(account, p, exc.entry)
                    self.clear_completed_watch(scope,exc.entry,p["total"])
                self.show(p, entry=dict(exc.entry, session=p["session"]), proposal=None)
                raise
            except Unavailable:
                self.mal_ahead(base, job["target"], p["total"], job.get("status"), job.get("repeat_count"))
                raise
            self.finish_write(scope, intent, result)
            result, note = self.after_write(token, intent, base, result)
            self.show(
                p, entry=dict(result, session=p["session"]),
                proposal=None,
                read_state="ready",
                last_write=time.time(),
                message="Progress saved." + note,
            )
        if job.get("fields"):
            # The other edits of the same entry, now that its progress has moved forward.
            self.edit_entry(dict(job, base=result, follow_up=True))
        elif not automatic:
            self.reread(account, p, result, job)

    def owned_pending(self, account, key):
        prop = self.get("pending", key)
        if (
            not prop
            or not account.get("id")
            or not key.startswith(str(account["id"]) + "/")
            or prop.get("account") != account["generation"]
        ):
            raise AccountError("This proposal has expired.")
        return prop

    def check_pending(self, account, key):
        """Read AniList for a pending update so it can be applied without playing the episode."""
        prop = self.owned_pending(account, key)
        options = self.update_options()
        site = self.site(account)
        entry = site.read_entry(self.credential(account), account["id"], prop["media"])
        scope = f"{account['id']}/{prop['media']}"
        now = time.time()
        with serialized(self.directory), self.transaction():
            if self.get("pending", key) != prop:
                raise AccountError("This proposal has expired.")
            if self.get("write-intent", scope):
                raise AccountError("Another update for this anime is still being confirmed. Try again shortly.")
            base = prop.get("base") or {}
            plan = plan_update(entry, prop["episode"], prop.get("total", 0), prop.get("rewatch"),
                               self.get("cycle", scope).get("phase"),
                               self.get("entry", scope).get("keep_tracking_status"))
            offline = prop.get("offline") or "status" not in prop
            same = not offline and all(base.get(field) == entry[field] for field in ("id", "progress", "status", "repeat"))
            if not plan:
                if options["already_done"] == "remove":
                    self.put("history", key, {"progress": entry["progress"]})
                    self.delete("pending", key)
                    message = f"{site.name} already has episode {entry['progress']}. Removed the update."
                else:
                    self.put("pending", key, dict(prop, review=dict(state="done", progress=entry["progress"], checked=now)))
                    message = f"{site.name} already has episode {entry['progress']}."
            elif same:
                # Only unrelated fields such as the score changed, so the update itself still holds.
                self.put("pending", key, dict(prop, base=dict(entry), review=dict(state="ready", checked=now)))
                message = "Checked. Review and apply the update."
            else:
                # A changed rewatch count or a different entry needs playback to set up the viewing cycle again.
                rebuildable = (
                    "total" in prop and "rewatch" in prop
                    and base.get("id") in (None, entry["id"])
                    and base.get("repeat", entry["repeat"]) == entry["repeat"]
                    and not plan["start_rewatch"] and not prop.get("start_rewatch")
                )
                if rebuildable and (offline or options["changed"] == "rebuild"):
                    self.put("pending", key, dict(
                        prop, base=dict(entry), before=entry["progress"], status=plan["status"],
                        repeat_count=plan["repeat_count"], start_rewatch=False, offline=False,
                        revision=secrets.token_hex(8), needs_review=True,
                        review=dict(state="ready", rebuilt=not offline, checked=now)))
                    message = ("Checked. Review and apply the update." if offline else
                               f"{site.name} changed. The update was rebuilt from your current entry.")
                else:
                    self.put("pending", key, dict(prop, review=dict(
                        state="conflict", progress=entry["progress"], status=entry["status"], checked=now)))
                    message = f"{site.name} changed since this update was proposed. Play the episode or skip the update."
        self.reply(message=message)

    def apply_pending(self, account, job):
        """Apply a checked pending update from the list, one episode at a time when stepping is on."""
        key = job["proposal"]
        prop = self.owned_pending(account, key)
        review = prop.get("review") or {}
        if (
            job.get("revision") != prop.get("revision")
            or review.get("state") != "ready"
            or time.time() - review.get("checked", 0) > 600
            or prop.get("offline")
            or "status" not in prop
        ):
            raise AccountError("Select Review now to check this update against your list first.")
        newer = self.db.execute(
            "SELECT 1 FROM records WHERE category='pending' AND scope LIKE ? AND scope<>? "
            "AND json_extract(value,'$.account')=? AND json_extract(value,'$.episode')>?",
            (f"{account['id']}/{prop['media']}/%", key, account["generation"], prop["episode"]),
        ).fetchone()
        if newer:
            raise AccountError("Apply the newest update for this anime instead. It covers this episode.")
        keep_status = bool(job.get("keep_status"))
        if keep_status and (not prop["base"].get("id") or prop["status"] != "CURRENT"):
            raise AccountError("Choose the proposed status to apply this update.")
        scope = f"{account['id']}/{prop['media']}"

        def validate():
            with self.transaction():
                if (
                    self.tracker().get("generation") != account["generation"]
                    or self.get("pending", key) != prop
                    or self.get("skipped", key)
                    or self.get("history", key)
                ):
                    raise AccountError("This proposal has expired.")

        token = self.credential(account)
        with serialized(self.directory):
            validate()
            if unresolved := self.get("write-intent", scope):
                self.recover_write(account, scope, unresolved)
                raise AccountError("Previous update was confirmed. Refresh before making another change.")
            status = None if keep_status else prop["status"]
            intent = dict(
                account=account, key=key, window=self.window, title=prop.get("title") or "",
                player=dict(media=prop["media"], session=None, episode=str(prop["episode"]),
                            tracking={"rewatch": prop.get("rewatch", False)}, total=prop.get("total", 0)),
                keep_status=keep_status,
            )
            try:
                result, intent = self.save_steps(
                    token, scope, dict(prop["base"]), prop["episode"], prop.get("total", 0), status,
                    prop.get("repeat_count"), intent, validate, prop,
                )
            except EntryChanged as exc:
                with self.transaction():
                    if self.get("pending", key) == prop:
                        self.put("pending", key, dict(prop, review=dict(
                            state="conflict", progress=exc.entry["progress"], status=exc.entry["status"],
                            checked=time.time())))
                raise
            except Unavailable:
                self.mal_ahead(prop["base"], prop["episode"], prop.get("total", 0), status, prop.get("repeat_count"))
                raise
            self.finish_write(scope, intent, result)
            _, note = self.after_write(token, intent, prop["base"], result)
        self.reply(message="Progress saved." + note)

    def mal_ahead(self, base, target, total, status, repeat_count):
        """AniList could not take a confirmed update, so MyAnimeList gets it now and AniList on the next try."""
        status = self.mal_site.final_status(status, base, target, total) or base.get("status") or "CURRENT"
        self.mal_follow(dict(media=base["media"], status=status, progress=target,
                             repeat=base.get("repeat", 0) if repeat_count is None else repeat_count),
                        self.update_options()["dates"])

    def update_options(self):
        saved = self.get("anilist-updates", "global")
        return dict(
            step=saved.get("step", True) is not False,
            already_done="remove" if saved.get("already_done") == "remove" else "label",
            changed="conflict" if saved.get("changed") == "conflict" else "rebuild",
            dates=saved.get("dates") is True,
            score_prompt=saved.get("score_prompt") is True,
            # Unset means both sites as soon as MyAnimeList is connected, as v2.10 worked.
            list=saved.get("list") if saved.get("list") in ("anilist", "myanimelist", "both") else None,
            score_format=saved.get("score_format") if saved.get("score_format") in listsync.SCORE_FORMATS else None,
            disagree=saved.get("disagree") if saved.get("disagree") in ("anilist", "myanimelist") else "ask",
        )

    def score_format(self, account):
        """How scores are chosen and shown. AniList gets the raw score, so a wrong choice cannot change its meaning."""
        if account.get("site") == "myanimelist":
            return "POINT_10"
        return self.update_options()["score_format"] or account.get("score_format") or "POINT_10"

    def after_write(self, token, intent, base, result):
        """Fill in missing start and finish dates, and ask for a score on completion, when those are on.

        Returns the entry as AniList now has it and a note for the reply. Progress is already saved, so a
        failure here only adds a note."""
        options = self.update_options()
        site = self.site(intent["account"])
        about = dict(intent["player"], title=intent.get("title"))
        dates = intent.get("dates") or {}
        self.remember_change(intent["account"], about, base, result, dates.get("before"), dates.get("after"))
        note = self.mal_follow(result, options["dates"])
        if not (options["dates"] or options["score_prompt"]) or not result.get("id"):
            return result, note
        try:
            extras = site.read_extras(token, result)
            changes = plan_dates(result, extras, datetime.date.today()) if options["dates"] else {}
            if changes:
                site.save_extras(token, result, started=changes.get("startedAt"),
                                 completed=changes.get("completedAt"))
                # The change moves updatedAt, so keep the cached entry current for the next update.
                saved, result = result, site.read_entry(token, result["viewer"], result["media"])
                self.remember_change(intent["account"], about, saved, result, {
                    name: extras.get(name) or dict(listsync.NO_DATE) for name in changes}, changes, merge=True)
                with self.transaction():
                    self.remember_entry(intent["account"], intent["player"], result,
                                        keep_status=intent["keep_status"])
                note += " Set the " + " and ".join(
                    name for key, name in (("startedAt", "start"), ("completedAt", "finish")) if key in changes
                ) + " date."
            if options["score_prompt"] and result["status"] == "COMPLETED" and not extras.get("score"):
                note += f" Completed. Choose a score under {site.name}."
        except AccountError as exc:
            note += f" Dates and score were not checked. {exc}"
        return result, note

    def save_steps(self, token, scope, base, target, total, status, repeat_count, intent, validate, proposal):
        """Send progress one episode at a time when Step through episodes is on, and return the final entry."""
        targets = step_targets(base.get("progress"), target, status) if self.update_options()["step"] else [target]
        cycle = self.get("cycle", scope).get("number", 0)
        title = intent.get("title") or ""
        with self.transaction():
            self.delete("step-cancel", self.window)
            if len(targets) > 1:
                self.put("step-progress", self.window, dict(title=title, media=base["media"], first=targets[0],
                                                            step=targets[0], target=target, started=time.time()))
        try:
            return self.send_steps(token, scope, base, target, total, status, repeat_count, intent, validate,
                                   proposal, targets, cycle)
        finally:
            with self.transaction():
                self.delete("step-progress", self.window)
                self.delete("step-cancel", self.window)

    def wait_step(self, seconds):
        """Wait between steps, stopping early when Cancel is selected."""
        end = time.monotonic() + seconds
        while True:
            if self.get("step-cancel", self.window):
                raise AccountError("Stopped by Cancel.")
            left = end - time.monotonic()
            if left <= 0:
                return
            time.sleep(min(left, 0.25))

    def send_steps(self, token, scope, base, target, total, status, repeat_count, intent, validate,
                   proposal, targets, cycle):
        site, first = self.site(intent["account"]), base
        dates = {"before": {}, "after": {}}  # What AniList filled in by itself, so that undo takes it back too.
        for step in targets:
            final = step == target
            # Intermediate episodes keep the entry active. A final Completed status or rewatch count waits for the last one.
            step_status = status if final or status in ("CURRENT", "REPEATING") else None
            step_status = site.final_status(step_status, base, step, total)
            expected = dict(progress=step)
            if step_status is not None:
                expected["status"] = step_status
            if final and repeat_count is not None:
                expected["repeat"] = repeat_count
            step_intent = dict(intent, base=base, expected=expected,
                               key=intent["key"] if final else f"{scope}/{step}/{cycle}")

            def record_intent(step_intent=step_intent):
                with self.transaction():
                    self.put("write-intent", scope, step_intent)

            options = {"status": step_status}
            if final and repeat_count is not None:
                options["repeat_count"] = repeat_count
            try:
                if step != targets[0]:
                    # Two requests per episode stay well inside AniList's per-minute limit.
                    self.wait_step(self.step_pause)
                for attempt in range(3):
                    try:
                        result = site.save_progress(token, base, step, total, validate, before_send=record_intent, **options)
                        break
                    except RateLimited as exc:
                        # A refused request changed nothing, so wait as AniList asks and send it again.
                        if attempt == 2:
                            raise
                        wait = min(max(exc.retry_after or 60, 1), 60)
                        self.reply(message=f"{site.name} asked to slow down. Continuing in {wait} s.")
                        self.wait_step(wait)
                        if self.get("write-intent", scope):
                            # The limit may have hit the check after a sent update. Confirm it before sending again.
                            entry = site.read_entry(token, base["viewer"], base["media"])
                            with self.transaction():
                                self.delete("write-intent", scope)
                            if entry["id"] and all(entry[f] == v for f, v in expected.items()):
                                result = entry
                                break
            except AccountError as exc:
                if step == targets[0] or isinstance(exc, (EntryChanged, SessionExpired)):
                    raise
                # Earlier episodes are saved. Keep the update for the rest, based on the new progress.
                with self.transaction():
                    if proposal and self.get("pending", proposal["key"]) == proposal:
                        self.put("pending", proposal["key"], dict(
                            proposal, base=dict(base), before=base["progress"],
                            revision=secrets.token_hex(8), needs_review=True, review=None))
                self.remember_change(intent["account"], dict(intent["player"], title=intent.get("title")), first, base,
                                     dates["before"], dates["after"])
                # MyAnimeList gets what AniList has recorded so far.
                self.mal_follow(base, self.update_options()["dates"])
                raise AccountError(f"{site.name} is at episode {base['progress']}. {exc} "
                                   "Review the update again to send the rest.") from None
            filled = result.pop("dates", None) or {"before": {}, "after": {}}
            dates = dict(before=dict(filled["before"], **dates["before"]), after=dict(dates["after"], **filled["after"]))
            if final:
                return result, dict(step_intent, dates=dates)
            with self.transaction():
                self.delete("write-intent", scope)
                previous = self.get("entry", scope)
                cached = dict(result, checked=time.time())
                if previous.get("keep_tracking_status") is not None and previous["keep_tracking_status"] == result["status"]:
                    cached["keep_tracking_status"] = result["status"]
                self.put("entry", scope, cached)
                self.put("history", step_intent["key"], {"progress": step, "time": time.time(),
                                                         "window": self.window})
                self.delete("pending", step_intent["key"])
            base = dict(result, session=base.get("session"))
            with self.transaction():
                progress = self.get("step-progress", self.window)
                if progress:
                    self.put("step-progress", self.window, dict(progress, step=step + 1))
        raise AccountError("No progress to send.")

    def throttle(self, provider):
        with self.transaction():
            if self.lookup_valid:
                self.lookup_valid()
            now = time.time()
            when = max(now, self.get("rate", provider).get("next", 0))
            self.put(
                "rate",
                provider,
                {"next": when + (1.1 if provider == "musicbrainz" else 0.5)},
            )
        time.sleep(max(0, when - now))
        if self.lookup_valid:
            self.lookup_valid()

    def cached_fetch(self, key, field, request, valid, *, catalog=False):
        hours = self.settings.get("catalog_cache_hours", 24)
        if catalog and hours == 0:
            valid()
            return request()
        epoch = self.get("generation", "data")
        cache_epoch = self.get("generation", "cache")
        owner = secrets.token_hex(16)
        while True:
            valid()
            with self.transaction():
                if self.get("generation", "data") != epoch:
                    raise AccountError("Saved data changed. Search again.")
                cached = self.get("cache", key)
                expires = cached.get("expires", 0)
                if catalog and cached.get(field) and "fetched" in cached:
                    expires = min(expires,cached["fetched"]+hours*3600)
                if field in cached and expires > time.time():
                    return cached[field]
                if self.get("flight", key).get("expires", 0) <= time.time():
                    self.put(
                        "flight", key, {"owner": owner, "expires": time.time() + 90}
                    )
                    break
            time.sleep(0.2)
        try:
            valid()
            result = request()
            with self.transaction():
                valid()
                if (
                    epoch != self.get("generation", "data")
                    or cache_epoch != self.get("generation", "cache")
                    or self.get("flight", key).get("owner") != owner
                ):
                    raise AccountError("The search was superseded.")
                self.put(
                    "cache",
                    key,
                    {
                        field: result,
                        "expires": time.time() + ((hours * 3600 if catalog else 86400) if result else 300),
                        "fetched": time.time(),
                    },
                )
                if catalog:
                    self.db.execute(
                        "DELETE FROM records WHERE category='cache' AND scope IN ("
                        "SELECT scope FROM records WHERE category='cache' AND scope GLOB 'tv-catalog/*' "
                        "ORDER BY json_extract(value,'$.expires') DESC LIMIT -1 OFFSET 512)"
                    )
            return result
        finally:
            with self.transaction():
                if self.get("flight", key).get("owner") == owner:
                    self.delete("flight", key)

    def handle(self, job):
        op = job["op"]
        account, p = self.subject(job) if job.get("pick") else self.context(
            job, op in ("read", "write", "search", "select", "accept", "rearm", "score", "edit-entry", "remove-entry")
        )
        if op in ("export-settings", "import-settings"):
            try:
                if op == "export-settings":
                    message = f"Exported {export_settings(self.db, job['path'])} settings records."
                else:
                    with self.transaction():
                        message = import_summary(import_settings(self.db, job["path"]))
                    self.tracking_probe = None
            except (OSError, sqlite3.Error, ValueError, RecursionError) as exc:
                raise AccountError(f"Settings transfer failed. {exc}") from exc
            self.reply(message=message)
        elif op == "lastfm-connect":
            self.lastfm_connect(job)
        elif op == "mal-connect":
            self.mal_connect(job)
        elif op == "mal-disconnect":
            with serialized(self.directory):
                current = self.get("mal-account", "current")
                if current.get("generation"):
                    self.vault.forget("mal-" + current["generation"], current.get("persistent"))
                with self.transaction():
                    self.delete("mal-account", "current")
                    if job.get("forget_queue"):
                        self.db.execute("DELETE FROM records WHERE category='mal-queue'")
                    # Only MyAnimeList-only tracking keeps records under this user.
                    categories = ["pending", "write-intent", "list-undo"]
                    if job.get("forget_history"):
                        categories += ["watch", "history", "skipped", "entry", "cycle", "watch-finished", "watch-completed"]
                    for category in categories:
                        self.db.execute("DELETE FROM records WHERE category=? AND scope LIKE ?",
                                        (category, f"mal:{current.get('id') or current.get('name')}/%"))
            self.reply(message="Disconnected MyAnimeList.")
        elif op == "mal-send":
            current = self.get("mal-account", "current")
            if not current.get("generation"):
                raise AccountError("Connect MyAnimeList first.")
            try:
                self.mal_flush(current)
            except mal.MalError as exc:
                raise AccountError(f"Waiting MyAnimeList updates stay saved. {exc}") from None
            self.reply(message="Sent waiting MyAnimeList updates.")
        elif op == "lastfm-disconnect":
            with serialized(self.directory):
                current = self.get("lastfm-account", "current")
                if current.get("generation"):
                    self.vault.forget("lastfm-" + current["generation"], current.get("persistent"))
                with self.transaction():
                    self.delete("lastfm-account", "current")
                    if job.get("forget_queue"):
                        self.db.execute("DELETE FROM records WHERE category IN ('lastfm-queue','lastfm-history')")
                    elif current.get("name"):
                        # Entries from v2.9 and earlier carry no user. Name it now, so they are still
                        # sent if this user connects again.
                        self.db.execute("UPDATE records SET value=json_set(value,'$.user',?) WHERE category='lastfm-queue' "
                                        "AND json_extract(value,'$.user') IS NULL", (current["name"],))
            self.reply(message="Disconnected Last.fm.")
        elif op in ("lastfm-love", "lastfm-unlove"):
            current = self.get("lastfm-account", "current")
            state = self.get("listen", self.window)
            if not current.get("name") or not state.get("track"):
                raise AccountError("Play a track with an artist and title, and connect Last.fm first.")
            try:
                lastfm.love(self.lastfm_session(current), state["track"], op == "lastfm-love")
            except lastfm.LastfmError as exc:
                raise AccountError(f"Last.fm did not update the track. {exc}") from None
            with self.transaction():
                info = self.get("lastfm-track", self.window)
                self.put("lastfm-track", self.window, dict(info, session=p.get("session"), loved=op == "lastfm-love"))
            self.reply(message="Loved on Last.fm." if op == "lastfm-love" else "Removed the love on Last.fm.")
        elif op == "lastfm-send":
            current = self.get("lastfm-account", "current")
            if not current.get("name"):
                raise AccountError("Connect Last.fm first.")
            self.lastfm_retry = self.lastfm_backoff = 0
            try:
                self.lastfm_flush(current)
            except lastfm.LastfmError as exc:
                self.lastfm_failed(current, exc)
                raise AccountError(f"Queued scrobbles stay saved. {exc}") from None
            self.reply(message="Sent queued scrobbles.")
        elif op == "connect":
            broker = self.settings.get("broker", "")
            if not broker and not self.settings.get("personal"):
                if str(self.settings.get("client_id")) != "55822":
                    raise AccountError(
                        "Configure the exchange for your custom AniList client."
                    )
                broker = PUBLIC_EXCHANGE
            # The job carries the tracked account, which is MyAnimeList's when only that is connected.
            account = self.get("account", "current")
            def valid():
                if self.get("account", "current").get("generation") != account.get("generation"):
                    raise AccountError("Account changed. Start sign-in again.")
                if job.get("attempt") and (
                    self.get("signin-request", self.window).get("id") != job["attempt"] or
                    self.get("signin-cancel", self.window).get("id") == job["attempt"]
                ):
                    raise AccountError("Sign-in cancelled.")

            def review(token):
                valid()
                viewer = graphql("query{Viewer{id name avatar{medium} mediaListOptions{scoreFormat}}}", {}, token)["Viewer"]
                if not isinstance(viewer, dict) or type(viewer.get("id")) is not int or not isinstance(viewer.get("name"), str):
                    raise AccountError("AniList did not return an account profile.")
                return viewer

            def connect(token, viewer):
                with serialized(self.directory):
                    valid()
                    generation = secrets.token_hex(16)
                    persistent = self.vault.write(generation, token, remember=not job.get("session_only", False))
                    try:
                        with self.transaction():
                            valid()
                            self.put("account", "current", dict(
                                id=viewer["id"], name=viewer["name"], avatar=viewer.get("avatar"),
                                generation=generation, persistent=persistent, window=self.window,
                                score_format=(viewer.get("mediaListOptions") or {}).get("scoreFormat"),
                            ))
                            # Pending updates are stored under the AniList user ID. Keep the same
                            # user's updates when they sign in again; other users' stay hidden.
                            self.db.execute(
                                "UPDATE records SET value=json_set(value,'$.account',?) "
                                "WHERE category='pending' AND scope LIKE ?",
                                (generation, f"{viewer['id']}/%"),
                            )
                    except Exception:
                        self.vault.forget(generation, persistent)
                        raise
                    if account.get("generation"):
                        self.vault.forget(account["generation"], account.get("persistent"))
                self.reply(
                    entry=None, proposal=None, offline=False,
                    message="Connected." if persistent else "Connected for this session.",
                )
                return persistent

            try:
                self.reply(signin=job.get("attempt"), offline=False)
                authorize(
                    self.settings.get("client_id"), valid, vault=self.vault, broker=broker,
                    progress=lambda message: self.reply(message=message),
                    review=review, connect=connect,
                )
            finally:
                self.reply(signin=None)
        elif op in ("disconnect", "reset"):
            with serialized(self.directory):
                self.context(job)
                account = self.get("account", "current")
                if account.get("generation"):
                    self.vault.forget(account["generation"], account.get("persistent"))
                with self.transaction():
                    self.delete("account", "current")
                    self.db.execute(
                        "DELETE FROM records WHERE category IN ('job','response')"
                    )
                    if account.get("id"):
                        categories = ["pending", "write-intent", "list-undo"]
                        if job.get("forget_history"):
                            categories += [
                                "watch",
                                "history",
                                "skipped",
                                "entry",
                                "cycle",
                                "watch-finished",
                                "watch-completed",
                            ]
                        for category in categories:
                            self.db.execute(
                                "DELETE FROM records WHERE category=? AND scope LIKE ?",
                                (category, str(account["id"]) + "/%"),
                            )
                    if op == "reset":
                        lastfm_account = self.get("lastfm-account", "current")
                        if lastfm_account.get("generation"):
                            self.vault.forget("lastfm-" + lastfm_account["generation"], lastfm_account.get("persistent"))
                        mal_account = self.get("mal-account", "current")
                        if mal_account.get("generation"):
                            self.vault.forget("mal-" + mal_account["generation"], mal_account.get("persistent"))
                        self.db.execute("DELETE FROM records WHERE category!='player'")
                        self.put("generation", "cache", {"id": secrets.token_hex(16)})
                        self.put("generation", "data", {"id": secrets.token_hex(12)})
            self.reply(
                message="Restored configuration defaults."
                if op == "reset"
                else "Disconnected."
            )
        elif op == "list-read":
            self.list_read(job)
        elif op == "list-open":
            self.list_open(job)
        elif op == "list-step":
            self.list_step(job)
        elif op == "undo":
            self.undo(job)
        elif op == "read":
            if not account.get("id") or not p.get("media"):
                raise AccountError(
                    "Choose a matched anime and connect an account first."
                )
            scope = f"{account['id']}/{p['media']}"
            epoch = self.get("generation", "data")
            previous = self.get("entry", scope)
            cached = dict(previous, session=p["session"]) if previous else None
            self.show(p, read_state="loading", entry=cached, offline=False)
            try:
                with serialized(self.directory):
                    intent = self.get("write-intent", scope)
                    entry = (self.recover_write(account, scope, intent) if intent else
                             self.site(account).read_entry(self.credential(account), account["id"], p["media"]))
            except AccountError:
                self.show(p, read_state="offline", entry=cached, offline=True)
                raise
            with self.transaction():
                self.subject(job)
                if self.get("generation", "data") != epoch:
                    return
                self.remember_entry(account, p, entry)
                self.clear_completed_watch(scope, entry, p.get("total",0))
            notice = {} if job.get("quiet") else {"message": "Progress refreshed."}
            self.show(
                p,
                entry=dict(entry, session=p["session"]),
                offline=False,
                read_state="ready",
                last_read=time.time(),
                **notice,
            )
            self.read_list(account, p, entry, job)
        elif op == "score":
            entry = self.get("entry", f"{account.get('id')}/{p.get('media')}")
            if not entry.get("id"):
                raise AccountError("Add this anime to your list before scoring it.")
            self.edit_entry(dict(job, base=entry, fields={"score": job.get("score")}))
        elif op == "edit-entry":
            self.edit_entry(job)
        elif op == "remove-entry":
            self.remove_entry(job)
        elif op == "rearm":
            if (
                not p.get("tracking", {}).get("rewatch")
                or not account.get("id")
                or not p.get("media")
            ):
                raise AccountError("Enable rewatch tracking for a matched entry first.")
            with self.transaction():
                self.context(job, True)
                scope = str(account["id"]) + "/" + str(p["media"])
                cycle = self.get("cycle", scope)
                self.put("cycle", scope, dict(cycle, number=cycle.get("number", 0) + 1, activity=time.time()))
                self.clear_proposals(scope)
                self.delete("watch-finished",scope)
                self.delete("watch-completed",scope)
            self.previous = None
            self.tracking_probe = None
            self.reply(proposal=None, message="New viewing cycle started.")
        elif op == "write":
            self.write(job)
        elif op == "check-pending":
            self.check_pending(account, job["proposal"])
        elif op == "apply-pending":
            self.apply_pending(account, job)
        elif op in ("accept", "skip"):
            key = job["proposal"]
            prop = self.get("pending", key)
            if (
                not prop
                or not account.get("id")
                or not key.startswith(str(account["id"]) + "/")
                or prop["account"] != account["generation"]
                or ("revision" in job and job["revision"] != prop.get("revision", ""))
            ):
                raise AccountError("This proposal has expired.")
            if op == "accept":
                if prop.get("offline") or "status" not in prop:
                    raise AccountError(
                        "Return to the matched episode and refresh its progress to apply."
                    )
                self.tracked_context(job, prop["episode"], key)
                base = dict(prop["base"], session=p["session"])
                keep_status = job.get("keep_status", False)
                if keep_status and (not base["id"] or prop["status"] != "CURRENT"):
                    raise AccountError(
                        "Choose the proposed status to apply this update."
                    )
                self.write(
                    dict(
                        job,
                        base=base,
                        target=prop["episode"],
                        tracked_proposal=prop,
                        status=None if keep_status else prop["status"],
                        repeat_count=prop.get("repeat_count"),
                    )
                )
            else:
                with self.transaction():
                    self.context(job)
                    if self.get("pending", key) != prop:
                        raise AccountError("This proposal has expired.")
                    self.put("skipped", key, {"skip": True})
                    self.delete("pending", key)
                self.reply(proposal=None, message="Skipped.")
        elif op == "sweep-watch":
            self.sweep_watch(force=True)
        elif op == "reset-watch":
            with serialized(self.directory), self.transaction():
                self.context(job)
                self.db.execute(
                    "DELETE FROM records WHERE category IN ('watch','cycle','history','pending','skipped',"
                    "'entry','watch-finished','watch-completed','watch-eof','write-intent','watch-sweep','list-undo') "
                    "OR (category='job' AND json_extract(value,'$.op') IN ('read','write','accept','skip','rearm'))"
                )
                self.db.execute(
                    "UPDATE records SET value=json_remove(value,'$.entry','$.proposal','$.read_state','$.last_read','$.last_write') "
                    "WHERE category='response' AND (json_type(value,'$.entry') IS NOT NULL "
                    "OR json_type(value,'$.proposal') IS NOT NULL OR json_type(value,'$.read_state') IS NOT NULL "
                    "OR json_type(value,'$.last_read') IS NOT NULL OR json_type(value,'$.last_write') IS NOT NULL)"
                )
                self.put("generation", "data", {"id": secrets.token_hex(12)})
            self.previous = self.tracking_probe = None
            self.reply(message="Local watch data cleared.")
        elif op == "clear":
            category = job["category"]
            with serialized(self.directory), self.transaction():
                if category in (
                    "appearance",
                    "privacy",
                    "exclude",
                    "tracking",
                    "match",
                    "provider",
                    "sources",
                    "panel",
                    "panel-theme",
                    "folder-filter",
                    "recognition-options",
                    "tv-rule",
                    "watch-retention",
                    "save-scopes",
                    "anilist-updates",
                    "scrobbling",
                ):
                    removed = self.get(category, job["scope"])
                    if category == "match" and job.get("field"):
                        if job["field"] not in ("id", "not_anime", "offset", "episode"):
                            raise AccountError("Unknown match field.")
                        remaining = dict(removed)
                        remaining.pop(job["field"], None)
                        if job["field"]=="id":
                            remaining.pop("episode", None)
                        if remaining:
                            self.put(category, job["scope"], remaining)
                        else:
                            self.delete(category, job["scope"])
                    else:
                        self.delete(category, job["scope"])
                    restricted = (
                        removed.get("blocked")
                        or removed.get("block_lookup")
                        or removed.get("mode") in ("hidden", "generic")
                    )
                    if category in ("privacy", "exclude") and restricted:
                        # Keep open files hidden even when removing their folder exclusion.
                        for (raw,) in self.db.execute(
                            "SELECT value FROM records WHERE category='player'"
                        ):
                            path = json.loads(raw).get("scope_path")
                            scope = job["scope"]
                            applies = (
                                scope == "global"
                                or scope == "file:" + str(path)
                                or (
                                    scope.startswith("folder:")
                                    and path
                                    and path.startswith(scope[7:].rstrip("/") + "/")
                                )
                            )
                            if path and applies:
                                self.put(
                                    "privacy",
                                    "file:" + path,
                                    {"mode": "hidden", "block_lookup": True},
                                )
                elif category in (
                    "watch",
                    "pending",
                    "history",
                    "skipped",
                    "entry",
                ) and account.get("id"):
                    prefix = str(account["id"]) + "/"
                    scope = job.get("scope")
                    if scope and not scope.startswith(prefix):
                        raise AccountError("Account scope changed.")
                    where, target = (
                        ("scope=?", scope) if scope else ("scope LIKE ?", prefix + "%")
                    )
                    categories = (
                        ("watch", "pending", "skipped")
                        if category == "watch"
                        else (category,)
                    )
                    if category == "skipped":
                        self.db.execute(
                            f"UPDATE records SET value=json_remove(value,'$.retry') WHERE category='watch' "
                            f"AND scope IN (SELECT scope FROM records WHERE category='skipped' AND {where})",
                            (target,),
                        )
                    self.db.executemany(
                        f"DELETE FROM records WHERE category=? AND {where}",
                        ((name, target) for name in categories),
                    )
                elif category in ("lastfm-queue", "lastfm-history", "mal-queue"):
                    if job.get("scope"):
                        self.delete(category, job["scope"])
                    else:
                        self.db.execute("DELETE FROM records WHERE category=?", (category,))
                elif category == "cache":
                    self.put("generation", "cache", {"id": secrets.token_hex(16)})
                    if job.get("scope"):
                        self.delete("cache", job["scope"])
                    else:
                        self.db.execute("DELETE FROM records WHERE category='cache'")
                else:
                    raise AccountError("Nothing to clear for this account.")
                self.put("generation", "data", {"id": secrets.token_hex(12)})
            self.previous = None
            self.reply(message="Local records cleared.", proposal=None, results=[])
        elif op == "search":
            provider = job["provider"]
            query = job.get("query", "")
            identifier = job.get("identifier")
            if isinstance(identifier, float) and identifier.is_integer():
                identifier = int(identifier)
            request = job["request"]
            key = (
                provider
                + "/"
                + (f"id/{int(identifier)}" if identifier else hashlib.sha256(
                    (p["path"] if provider == "acoustid" else query).encode()
                ).hexdigest())
            )

            def valid():
                self.context(job, True)
                if self.get("search-request", self.window).get("id") != request:
                    raise AccountError("Search was superseded.")

            def fetch_results():
                if provider == "acoustid":
                    return fingerprint(p["path"], self.settings, self.throttle, valid)
                if identifier:
                    return candidate_by_id(provider, identifier, self.settings, self.throttle)
                return candidates(provider, query, self.settings, self.throttle)

            try:
                valid()
                hits = self.cached_fetch(key, "results", lambda: fetch_results()[:24], valid)
            except (AccountError, OSError, ValueError) as exc:
                valid()
                error = str(exc) if isinstance(exc, AccountError) else "The provider could not finish this search."
                self.reply(search=dict(id=request, state="failed", error=error, results=[]))
            else:
                valid()
                # A MyAnimeList page is only a way to find the AniList entry that recognition uses.
                self.reply(search=dict(id=request, state="ready", results=hits,
                                       provider="anilist" if provider == "myanimelist" else provider))
        elif op == "select":
            response = self.get("response", self.window)
            previous = response.get("search", {})
            if (
                response.get("context") != p["session"]
                or previous.get("id") != job.get("request")
                or previous.get("id") != self.get("search-request", self.window).get("id")
                or job["candidate"] not in previous.get("results", [])
            ):
                raise AccountError("Search again for this file.")
            scope = {
                "file": "file:" + p["path"],
                "folder": "folder:" + os.path.dirname(p["path"]).replace("\\", "/"),
                "global": "global",
                "tv-rule": "folder:" + os.path.dirname(p["path"]).replace("\\", "/"),
                "tv-dedicated": "folder:" + os.path.dirname(p["path"]).replace("\\", "/"),
            }[job["scope"]]
            provider = previous["provider"]
            selected = job["candidate"]
            is_tv = provider in ("tmdb-tv", "tvmaze")
            if provider == "anilist":
                with self.transaction():
                    self.context(job, True)
                    if self.get("search-request", self.window).get("id") != job["request"]:
                        raise AccountError("Search again for this file.")
                    correction = self.get("match", scope)
                    if correction.get("id") != selected["id"]:
                        correction.pop("episode", None)
                    self.put("match", scope, dict(correction, id=selected["id"], not_anime=False))
                self.reply(message="Match saved.")
                return
            title, year, episode, airdate = video_query(os.path.basename(p["path"]))
            if is_tv and job["scope"] in ("tv-rule", "tv-dedicated"):
                if not p.get("recognition_options", {}).get("tv_rules") or not title or not (episode or airdate):
                    raise AccountError("Enable TV folder rules and open a file named with its series and episode.")
                hit = details(provider, selected, self.settings, self.throttle, None)
                # Keep only the series identity and the alias explicitly approved for this folder.
                rule = dict(
                    provider=provider, hit=selected, year=hit.get("year") or year,
                    dedicated=job["scope"]=="tv-dedicated",
                    titles=sorted(name_forms(title) | name_forms(hit["name"])),
                )
                with self.transaction():
                    self.context(job, True)
                    if self.get("search-request", self.window).get("id") != job["request"]:
                        raise AccountError("Search again for this file.")
                    rules = self.get("tv-rule", scope)
                    if rule["dedicated"]:
                        rules = {key: dict(value, dedicated=False) for key, value in rules.items()}
                    rules[f"{provider}:{selected['id']}"] = rule
                    self.put("tv-rule", scope, rules)
                    self.put("refresh", self.window, {"id": secrets.token_hex(8)})
                self.reply(message="TV rule saved for matching files in this folder.")
                return
            if is_tv and job["scope"] != "file":
                raise AccountError("Save this TV episode for the current file.")
            hit = details(provider, selected, self.settings, self.throttle, episode, airdate)
            with self.transaction():
                self.context(job, True)
                if self.get("search-request", self.window).get("id") != job["request"]:
                    raise AccountError("Search again for this file.")
                self.put("provider", scope, hit)
                self.put("match", scope, {"not_anime": True})
            self.reply(message="Match saved.")
        else:
            raise AccountError("Unknown action.")

    def recognize_music(self, p, source, refresh, publish, valid, artwork_only=None):
        title = music_title(p.get("track_title") or p["title"])
        artist = p.get("artist", "")
        album = p.get("album", "")
        album_artist = p.get("album_artist") or next(iter(music_artists(artist)), "")
        date = p.get("release_date", "")
        duration = p.get("duration", 0)
        automatic = p["source"] == "auto"
        failed = False

        def cached(stage, terms, request):
            nonlocal failed
            key = (
                "music-v4:"
                + stage
                + "/"
                + hashlib.sha256(json.dumps([terms, refresh]).encode()).hexdigest()
            )
            try:
                return self.cached_fetch(key, "hit", request, valid)
            except (AccountError, OSError, ValueError):
                valid()
                failed = True
                return None

        def publish_cover(hit, sources):
            if sources and (cover := cached("cover", sources, lambda: music_art(sources))):
                publish(dict(hit, cover=cover))
                return True
            return False

        def tagged_name(name, *, is_album=False):
            return [match_name(part) for part in music_names(name, album=is_album)]

        hit = None
        if artwork_only:
            hit, include_album, override = artwork_only
            if override is None:
                # The same preferred release and album probes as the inline path.
                sources = music_art_sources(hit)
                if publish_cover(hit,sources):
                    return failed
                if include_album and album and album_artist:
                    release = cached(
                        "album", [tagged_name(album, is_album=True), album_artist.casefold(), date],
                        lambda: musicbrainz_album(album_artist, album, date, self.throttle),
                    )
                    if release and (alternate := music_art_sources(release)) != sources:
                        publish_cover(hit,alternate)
            else:
                publish_cover(hit,override)
            return failed
        if source == "musicbrainz" and re.fullmatch(
            r"[0-9a-fA-F-]{36}", p.get("recording", "")
        ):
            hit = dict(
                provider=source,
                kind="recording",
                id=p["recording"],
                name=title,
                artist=artist,
                album=album,
                release=p.get("release"),
                link="https://musicbrainz.org/recording/" + p["recording"],
            )
        elif source == "musicbrainz" and title and (artist or not automatic):
            hit = cached(
                "track",
                [
                    tagged_name(title),
                    artist.casefold(),
                    tagged_name(album, is_album=True),
                    round(duration),
                    date,
                ],
                lambda: musicbrainz_match(
                    candidates(
                        source,
                        title,
                        self.settings,
                        self.throttle,
                        artist=artist,
                        album=album,
                    ),
                    title,
                    artist,
                    album,
                    duration,
                    date,
                ),
            )

        if hit:
            publish(hit)
            if self.artwork_pool is not None:
                self.defer_artwork(p, refresh, hit, True)
                return failed
        sources = music_art_sources(hit or {})
        if hit and publish_cover(hit, sources):
            return False

        if source == "musicbrainz" and album and album_artist:
            release = cached(
                "album",
                [tagged_name(album, is_album=True), album_artist.casefold(), date],
                lambda: musicbrainz_album(album_artist, album, date, self.throttle),
            )
            if release:
                if not hit:
                    hit = dict(release, name=title, artist=artist, album=album)
                    publish(hit)
                alternative = music_art_sources(release)
                if self.artwork_pool is not None:
                    self.defer_artwork(p, refresh, hit, False, alternative)
                    return failed
                if alternative != sources and publish_cover(hit, alternative):
                    return False

        path = p.get("path", "")
        options = p.get("recognition_options", {})
        mode = options.get("fingerprint") or ("ask" if options.get("confirm_fingerprint") else "auto")
        if not hit and automatic and mode == "ask" and os.path.isfile(path):
            publish(None, fingerprint_available=True)
            return False
        # Off stops automatic fingerprinting. Choosing AcoustID as the source still fingerprints.
        if not hit and ((automatic and mode == "auto") or source == "acoustid") and os.path.isfile(path):
            stat = os.stat(path)
            hit = cached(
                "fingerprint",
                [path, stat.st_size, stat.st_mtime_ns, title, artist, album],
                lambda: fingerprint_match(
                    fingerprint(path, self.settings, self.throttle, valid),
                    title,
                    artist,
                    album,
                ),
            )
            if hit:
                publish(hit)
                if self.artwork_pool is not None:
                    self.defer_artwork(p, refresh, hit, False)
                    return failed
                sources = music_art_sources(hit)
                if publish_cover(hit, sources):
                    return False
        if not hit:
            publish(None, unavailable=failed)
        return failed

    def video_details(self, provider, row, episode, airdate, valid, refresh=None):
        def series(identifier):
            def fetch_series():
                self.throttle(provider)
                return tmdb_details("tv", identifier, self.settings)

            key = f"tv-catalog/tmdb-series/{identifier}"
            if refresh:
                key += "/" + refresh.get("id","")
            return self.cached_fetch(key, "series", fetch_series, valid, catalog=True)
        settings = dict(self.settings, tmdb_series=series) if provider == "tmdb-tv" else self.settings
        return details(provider, row, settings, self.throttle, episode, airdate)

    @staticmethod
    def recognition_context(sample):
        return tuple(
                sample.get(field)
                for field in (
                    "session",
                    "source",
                    "title",
                    "track_title",
                    "artist",
                    "album",
                    "album_artist",
                    "release_date",
                    "folder_title",
                    "folder_year",
                    "folder_episode",
                    "folder_has_episode",
                    "allowed",
                    "recognition_options",
                    "embedded_title",
                    "filename",
                    "tmdb",
                    "recording",
                    "release",
                    "channel",
                    "page",
                    "live",
                )
        )

    def recognize(self, p, artwork_only=None):
        try:
            return self.recognize_current(p, artwork_only)
        finally:
            self.lookup_valid = None

    def recognize_current(self, p, artwork_only):
        profile_source = p.get("source", "original")
        refresh = self.get("refresh", self.window)
        if refresh != getattr(self, "last_refresh", None):
            self.resolved = None
            self.lookup_retry = 0
            self.last_refresh = refresh
        context = self.recognition_context

        key = context(p)
        if not artwork_only and key == self.resolved:
            if not self.lookup_retry or time.monotonic() < self.lookup_retry:
                return
        else:
            self.music_attempts = 0
            self.video_attempts = 0
        self.resolved = key
        self.lookup_retry = 0
        if profile_source == "original" or not p.get("allowed"):
            return
        raw = p.get("title", "")
        # A loopback stream (Stremio) is an http URL with a real file name: match it as a file. Its path is a
        # stream hash, so clear it to keep the sidecar and .nfo lookups from reading the working directory.
        if p.get("local_stream") and p.get("remote") and p.get("video") and re.search(
            r"\.(mkv|mp4|avi|m4v|webm|mov|ts|wmv|mpg|mpeg|m2ts|flv)$", raw, re.I
        ):
            p = dict(p, remote=False, path="", filename=p.get("filename") or raw)
        source = profile_source
        artist = p.get("artist", "")
        album = p.get("album", "")
        generation = self.get("generation", "data")
        cache_generation = self.get("generation", "cache")

        def valid():
            if (
                refresh != self.get("refresh", self.window)
                or key != context(self.get("player", self.window))
                or generation != self.get("generation", "data")
                or cache_generation != self.get("generation", "cache")
            ):
                raise AccountError("Playback or privacy settings changed.")

        valid()
        self.lookup_valid = valid
        ambiguous = False

        def publish(hit, *, unavailable=False, fingerprint_available=False):
            with self.transaction():
                valid()
                self.put(
                    "auto",
                    self.window,
                    dict(
                        session=p["session"],
                        source=profile_source,
                        title=raw,
                        track_title=p.get("track_title", ""),
                        artist=artist,
                        album=album,
                        hit=hit or {},
                        unavailable=unavailable,
                        ambiguous=ambiguous and not hit and not unavailable,
                        fingerprint_available=fingerprint_available,
                        metadata_origin=p.get("metadata_origin", {}),
                    ),
                )

        verify_movie = source == "verify-movie"
        verify_tv = source == "verify-tv"
        video_profile = source in ("movie-tv", "movie", "tv")
        if video_profile and (not p["video"] or p.get("remote")):
            publish(None)
            return
        title, year, episode, airdate = raw, "", None, None
        if p["video"] and not p.get("remote"):
            found = self.local_evidence(p, raw, source, profile_source, verify_movie)
            if found is None:
                publish(None)
                return
            p, source, keep_profile, title, year, episode, airdate, filename, missing_tv_season = found
            video_profile = video_profile and keep_profile
            if missing_tv_season and not p.get("sidecar_selected"):
                publish(None)
                return
            if hit := self.tv_rule_hit(p, profile_source, filename[0], year, episode, airdate, refresh, valid):
                publish(hit)
                return
        if (
            source == "auto"
            and p["video"]
            and not p.get("remote")
            and not p.get("tmdb", "").isdigit()
        ):
            # A short clip with a bare title is weak evidence of a feature film.
            length = p.get("duration", 0)
            if generic_clip(p.get("filename", "")) or (
                0 < length < 35 * 60 and not (year or episode or airdate)
            ):
                publish(None)
                return
        mixed_title = (
            source in ("auto", "movie-tv")
            and p["video"]
            and not p.get("remote")
            and not (episode or airdate)
        )
        if video_profile:
            tv_profile = source == "tv" or (source == "movie-tv" and not mixed_title)
            source = "tvmaze" if tv_profile else "wikidata"
        if source == "auto":
            if p.get("remote"):
                if not p.get("page") and not p.get("channel"):
                    publish(None)
                    return
                source = "stream"
            elif not p["video"]:
                source = "musicbrainz"
            elif episode or airdate:
                source = "tvmaze"
            else:
                source = "wikidata"
        if verify_movie and not p.get("sidecar_selected"):
            source = "tmdb-movie"
        elif verify_tv and not p.get("sidecar_selected"):
            source = "tmdb-tv"
        if source in ("musicbrainz", "acoustid"):
            if not p["video"] and not p.get("remote"):
                failed = self.recognize_music(p, source, refresh, publish, valid, artwork_only)
                if artwork_only:
                    return failed
                if failed and self.music_attempts < len(MUSIC_RETRY_DELAYS):
                    self.lookup_retry = (
                        time.monotonic() + MUSIC_RETRY_DELAYS[self.music_attempts]
                    )
                    self.music_attempts += 1
            else:
                publish(None)
            return

        hit = None
        if source == "stream":
            hit = dict(
                provider=source,
                kind="stream",
                name=p.get("channel") or raw,
                stream_title=raw,
                live=p.get("live", False),
                link=p.get("page", ""),
            )
            if not hit["link"]:
                del hit["link"]
        elif (
            source in ("tmdb-movie", "tmdb-tv", "tvmaze", "wikidata")
            and p["video"]
            and not p.get("remote")
        ):
            if not verify_movie and not p.get("tmdb", "").isdigit() and (
                not title or re.search(r"[/\\?&#\x00-\x1f]|://", title)
            ):
                publish(None)
                return
            cache_key = (
                "v4:"
                + profile_source
                + ":"
                + source
                + "/"
                + hashlib.sha256(
                    json.dumps(
                        [
                            title,
                            artist,
                            album,
                            p.get("album_artist"),
                            p.get("tmdb"),
                            bool(p.get("sidecar_selected")),
                            year,
                            episode,
                            airdate,
                            bool(verify_tv and p.get("anime_runtime_conflict")),
                            refresh,
                        ]
                    ).encode()
                ).hexdigest()
            )

            try:
                def resolve_video():
                    nonlocal ambiguous
                    result, ambiguous = self.lookup_video(SimpleNamespace(
                        p=p, title=title, year=year, episode=episode, airdate=airdate, source=source,
                        profile_source=profile_source, refresh=refresh, artist=artist, album=album,
                        verify_movie=verify_movie, verify_tv=verify_tv, mixed_title=mixed_title,
                        video_profile=video_profile), valid)
                    return {"hit":result, "ambiguous":True} if ambiguous and not result else result

                hit = self.cached_fetch(cache_key, "hit", resolve_video, valid)
                if hit and hit.get("ambiguous") is True:
                    ambiguous = True
                    hit = None
            except (AccountError, OSError, ValueError, KeyError):
                valid()
                publish(None, unavailable=True)
                if self.video_attempts < len(VIDEO_RETRY_DELAYS):
                    self.lookup_retry = time.monotonic() + VIDEO_RETRY_DELAYS[self.video_attempts]
                    self.video_attempts += 1
                return
        publish(hit)

    def local_evidence(self, p, raw, source, profile_source, verify_movie):
        """Title, year and episode from the file name, the folder and any sidecar files.

        Returns None when the file must not be looked up: a bare episode number with no season.
        """
        video_profile = True
        title, year, episode, airdate = video_query(raw)
        filename = video_query(p.get("filename", ""))
        missing_tv_season = False
        if (
            filename[2]
            or filename[3]
            or not title
            or (filename[1] and (verify_movie or not year or year == filename[1]))
        ):
            title, year, episode, airdate = filename
        sidecar_allowed = p.get("recognition_options", {}).get("sidecar_metadata")
        if source == "auto" and p.get("folder_title") and (
            not title or same_name(title, filename[0])
        ):
            # A bare episode needs a season from the filename or folder to
            # query the TV catalog. AniList already handled absolute numbers.
            if p.get("folder_has_episode") and not p.get("folder_episode"):
                missing_tv_season = True
                if not sidecar_allowed:
                    return None
            # A movie folder needs a unique TMDB title. Never fall
            # through to TV with a bare feature label.
            if not p.get("folder_has_episode"):
                source = "tmdb-movie"
            title = p["folder_title"]
            year = p.get("folder_year", "")
            episode = p.get("folder_episode") or episode
            airdate = None
        options = p.get("recognition_options", {})
        path = p.get("path")
        if path and options.get("sidecar_metadata") and profile_source in ("auto", "movie-tv", "movie", "tv", "verify-tv", "verify-movie"):
            try:
                with Path(path).with_suffix(".mpv-rp.json").open("rb") as sidecar:
                    contents = sidecar.read(4097)
                metadata = json.loads(contents) if len(contents)<=4096 else {}
                if not isinstance(metadata, dict):
                    metadata = {}
                kind, identifier = metadata.get("kind"), metadata.get("tmdb")
                if kind in ("movie", "tv") and type(identifier) is int and 0 < identifier < 2**31 and (
                    profile_source in ("auto", "movie-tv", kind, f"verify-{kind}")
                ):
                    if kind == "tv" and all(type(metadata.get(k)) is int and 0 <= metadata[k] <= 999 for k in ("season", "episode")) and metadata["episode"] > 0:
                        episode = (str(metadata["season"]), str(metadata["episode"]))
                    p = dict(p, tmdb=str(identifier), sidecar_selected=True)
                    source = "tmdb-" + kind
                    video_profile = False
            except (OSError, ValueError):
                pass
        if path and options.get("sidecar_metadata") and profile_source in ("auto", "movie-tv", "movie", "tv", "verify-tv", "verify-movie")                     and not p.get("sidecar_selected"):
            # Library .nfo files: a TMDB ID selects the entry, other fields guide the search.
            nfo, origin = sidecars.find(path)
            if nfo:
                p = dict(p, metadata_origin=origin)
                kind = nfo.get("kind")
                if "season" in nfo:
                    episode = (str(nfo["season"]), str(nfo["episode"]))
                    missing_tv_season = False
                if nfo.get("tmdb") and profile_source in ("auto", "movie-tv", kind, f"verify-{kind}"):
                    p = dict(p, tmdb=str(nfo["tmdb"]), sidecar_selected=True)
                    source = "tmdb-" + kind
                    video_profile = False
                elif nfo.get("title"):
                    title, year = nfo["title"], nfo.get("year", year)
        return p, source, video_profile, title, year, episode, airdate, filename, missing_tv_season

    def tv_rule_hit(self, p, profile_source, filename_title, year, episode, airdate, refresh, valid):
        """The show a saved TV folder rule picks for this file, or None."""
        path = p.get("path")
        options = p.get("recognition_options", {})
        if (path and options.get("tv_rules") and profile_source in ("auto", "tv", "movie-tv", "verify-tv")
            and (episode or airdate) and not p.get("sidecar_selected")):
            embedded = video_query(p.get("embedded_title", ""))[0]
            titles = [name_forms(t) for t in (filename_title, embedded) if t]
            folder = "folder:" + os.path.dirname(path).replace("\\", "/")
            rules = [(rule["provider"], rule["hit"]) for rule in self.get("tv-rule", folder).values()
                     if tv_rule_matches(rule, titles, year, p.get("tmdb", ""), rule["provider"])]
            if len(rules) == 1:
                provider, selected = rules[0]
                try:
                    hit = self.cached_fetch(
                        # Refresh match starts a new cache entry, as video_details does.
                        f"tv-rule/{provider}/{selected['id']}/{episode or airdate}/{(refresh or {}).get('id', '')}", "hit",
                        lambda: self.video_details(provider, selected, episode, airdate, valid, refresh), valid,
                    )
                    if hit and hit.get("numbering"):
                        return hit
                except (AccountError, OSError, ValueError, KeyError):
                    valid()
        return None

    def lookup_video(self, q, valid):
        """Find the movie or show for a local video. Returns the hit and whether several titles matched."""
        p, title, year, episode, airdate = q.p, q.title, q.year, q.episode, q.airdate
        source, profile_source, refresh, artist, album = q.source, q.profile_source, q.refresh, q.artist, q.album
        verify_movie, verify_tv, mixed_title, video_profile = q.verify_movie, q.verify_tv, q.mixed_title, q.video_profile
        ambiguous = False

        def found():
            if (
                (not verify_movie or p.get("sidecar_selected"))
                and source.startswith("tmdb-")
                and p.get("tmdb", "").isdigit()
            ):
                chosen = dict(
                    id=int(p["tmdb"]),
                    kind=source.split("-")[1],
                    name=title,
                    title=title,
                )
                return self.video_details(source,chosen,episode,airdate,valid,refresh)

            def matching(provider):
                nonlocal ambiguous
                valid()
                query = title.replace(":", " ")
                if provider.startswith("tmdb-") and year:
                    query += f" ({year})"
                def search():
                    return candidates(provider,query,self.settings,self.throttle,artist=artist,album=album)
                if provider in ("tmdb-tv","tvmaze"):
                    digest = hashlib.sha256(json.dumps([provider,query,refresh]).encode()).hexdigest()
                    rows = self.cached_fetch(f"tv-catalog/search/{digest}","results",search,valid,catalog=True)
                else:
                    rows = search()
                exact = [
                    r
                    for r in rows
                    if same_name(r.get("match", r["name"]), title)
                ]
                if provider == "tvmaze" and not exact and episode:
                    # TVmaze sometimes returns a longer official title. Only
                    # accept it when the requested episode title agrees too.
                    names = re.split(
                        r"(?i)(?<!\w)(?:s\d{1,2}[ ._-]*e\d{1,3}|\d{1,2}x\d{2,3})(?!\d)",
                        p.get("filename", ""),
                        maxsplit=1,
                    )
                    episode_label = names[-1] if len(names) == 2 and match_name(names[-1]) else ""
                    if episode_label:
                        exact = [
                            dict(r, episode_label=episode_label)
                            for r in rows
                            if any(form(r["name"]).startswith(form(title) + " ") for form in NAME_FORMS)
                        ]
                if year and (
                    provider in ("wikidata", "tvmaze", "tmdb-movie")
                    or verify_movie
                    or verify_tv
                ):
                    exact = [
                        r for r in exact if year in r.get("years", [r.get("year")])
                    ]
                ambiguous = ambiguous or len({str(row.get("id")) for row in exact})>1
                return exact

            if verify_movie:
                if not title or not year or episode or airdate:
                    return None
                movies = matching("tmdb-movie")
                if len(movies) != 1:
                    return None
                valid()
                movie = details(
                    "tmdb-movie", movies[0], self.settings, self.throttle, None
                )
                genres = movie.get("genre", "").casefold().split(", ")
                if (
                    movie.get("year") == year
                    and same_name(movie["name"], title)
                    and genres != [""]
                    and "animation" not in genres
                ):
                    return movie
                return None

            def describe(provider, row):
                valid()
                show = self.video_details(provider, row, episode, airdate, valid,refresh)
                if episode and provider.startswith(("tmdb-tv", "tvmaze")) and not show.get("numbering"):
                    return None
                if label := row.get("episode_label"):
                    title_of = show.get("episode_title", "")
                    if not match_name(title_of) or not any(
                        form(label) == form(title_of) or form(label).startswith(form(title_of) + " ")
                        for form in NAME_FORMS
                    ):
                        return None
                return show

            def tv_match(provider, hits, eligible=lambda _: True):
                if len(hits) > 3 or (len(hits) != 1 and any(not row.get("episode_label") for row in hits)):
                    return None
                matches = []
                for row in hits:
                    try:
                        show = describe(provider, row)
                    except (AccountError, OSError, ValueError):
                        if not row.get("episode_label"):
                            raise
                        continue
                    if show and eligible(show):
                        matches.append(show)
                return matches[0] if len(matches) == 1 else None

            if verify_tv:
                if not title or not episode:
                    return None
                failure = None
                for provider in ("tmdb-tv", "tvmaze"):
                    def eligible(show):
                        if p.get("anime_runtime_conflict"):
                            return True
                        if provider == "tmdb-tv":
                            return bool(show.get("genre")) and "animation" not in show["genre"].casefold()
                        return show.get("show_type") in ("Scripted", "Reality", "Talk Show")

                    try:
                        if show := tv_match(provider, matching(provider), eligible):
                            return show
                    except (AccountError, OSError, ValueError) as error:
                        failure = error
                if failure:
                    raise failure
                return None

            failure = None

            def preferred_tmdb(fallback):
                nonlocal failure
                preferred = "tmdb-movie" if fallback == "wikidata" else "tmdb-tv"
                if not mixed_title and p.get("tmdb", "").isdigit():
                    tmdb_hits = [
                        dict(
                            id=int(p["tmdb"]),
                            kind=preferred.split("-")[1],
                            name=title,
                        )
                    ]
                else:
                    try:
                        tmdb_hits = matching(preferred)
                    except (AccountError, OSError, ValueError) as error:
                        failure = error
                        tmdb_hits = []
                if len(tmdb_hits) == 1:
                    valid()
                    try:
                        return describe(preferred, tmdb_hits[0])
                    except (AccountError, OSError, ValueError) as error:
                        failure = error
                return None

            if (
                (profile_source == "auto" or video_profile)
                and source in ("wikidata", "tvmaze")
                and (not airdate or profile_source == "movie")
            ):
                preferred = preferred_tmdb(source)
                if preferred:
                    return preferred

            provider = source
            try:
                exact = matching(provider)
            except (AccountError, OSError, ValueError) as error:
                if not mixed_title:
                    raise
                failure = error
                exact = []
            if not exact and (
                (profile_source == "auto" and provider == "wikidata") or mixed_title
            ):
                provider = "tvmaze"
                if mixed_title:
                    preferred = preferred_tmdb(provider)
                    if preferred:
                        return preferred
                exact = matching(provider)
            if provider == "tvmaze" and episode:
                if show := tv_match(provider, exact):
                    return show
            elif len(exact) == 1:
                if hit := describe(provider, exact[0]):
                    return hit
            if failure:
                raise failure
            return None

        return found(), ambiguous

    def sample(self, credit_only=False):
        epoch = self.get("generation", "data")
        p = self.get("player", self.window)
        a = self.tracker()
        self.expected = (a.get("generation"), p.get("session"))
        prev = self.previous
        key = (
            self.cycle(a, p)
            if a.get("id") and p.get("watch", True) and p.get("watch_episode") and p.get("active") and
            not self.completed_in_window(f"{a['id']}/{p['media']}",p)
            else None
        )
        self.previous = (p, a.get("generation"), key)
        if self.data_generation != epoch:
            self.data_generation = epoch
            if prev:
                return
        if not prev or not a.get("id") or not p.get("active") or key is None:
            return
        before, generation, previous_key = prev
        if (
            not before.get("active")
            or previous_key != key
            or generation != a["generation"]
            or any(
                before.get(k) != p.get(k)
                for k in ("session", "media", "episode", "seek", "speed", "tracking")
            )
        ):
            return
        dt = p["time"] - before["time"]
        pos = p["pos"] - before["pos"]
        if not (
            0 < dt <= 2.5
            and pos > 0
            and abs(pos - dt * p["speed"]) < max(0.4, dt * p["speed"] * 0.3)
        ):
            return
        if abs(time.time() * 1000 - p["wall"]) > 3000 or not re.fullmatch(
            r"[1-9]\d*", p["episode"]
        ):
            return
        with self.transaction():
            if (
                self.get("generation", "data") != epoch
                or self.tracker().get("generation") != a["generation"]
                or self.get("player", self.window) != p
                or self.cycle(a, p) != key
                or self.completed_in_window(f"{a['id']}/{p['media']}",p)
            ):
                self.previous = None
                return
            watch = self.get("watch", key)
            if (
                watch.get("owner") not in (None, self.window)
                and 0 <= p["time"] - watch.get("owner_time", 0) < 2.75
            ):
                return
            if watch.get("owner") not in (None, self.window):
                watch["end"] = p["time"]
            # Intersect intervals with the last credited endpoint across all windows.
            end = watch.get("end", 0)
            if end > p["time"]:
                end = p["time"]
            start = max(before["time"], end)
            credit = min(dt, max(0, p["time"] - start))
            if not self.watch_record_applies(p, watch):
                watch["elapsed"] = 0
                watch.pop("first_watched", None)
                watch.pop("last_watched", None)
                watch.pop("segments", None)
                watch.pop("coverage", None)
            elapsed = watch.get("elapsed", 0)
            if credit:
                if elapsed == 0:
                    watch["first_watched"] = p["wall"] - credit * 1000
                watch["last_watched"] = p["wall"]
            elapsed += credit
            if credit and p["tracking"].get("coverage"):
                first, last = p["pos"] - pos * credit / dt, p["pos"]
                segments = watch.get("segments", [])
                merged = []
                for left, right in sorted([*segments, [first, last]]):
                    if merged and left <= merged[-1][1] + 0.001:
                        merged[-1][1] = max(merged[-1][1], right)
                    else:
                        merged.append([left, right])
                # Avoid an unbounded record if a file has many discontinuities.
                if len(merged)<=4096:
                    watch["segments"] = merged
                    watch["coverage"] = sum(right - left for left, right in merged)
            self.put(
                "watch",
                key,
                dict(
                    watch,
                    elapsed=elapsed,
                    end=p["time"],
                    owner=self.window,
                    owner_time=p["time"],
                    session=p["session"],
                    activity=p["wall"]/1000 if credit else watch.get("activity",p["wall"]/1000),
                    position=p["pos"] if credit else watch.get("position",0),
                ),
            )
        if credit and not credit_only:
            self.propose(a, p)

    def propose(self, a, p):
        if (
            not a.get("id")
            or a.get("expired")
            or not self.active_tracking(p, ("ask", "auto"))
        ):
            return
        self.expected = (a["generation"], p["session"])
        epoch = self.get("generation", "data")
        episode = int(p["episode"])
        key = self.cycle(a, p)
        scope = f"{a['id']}/{p['media']}"
        if self.completed_in_window(scope,p):
            return
        if self.get("write-intent", scope):
            if time.monotonic() >= getattr(self, "recovery_retry", 0):
                self.recovery_retry = time.monotonic() + 15
                with serialized(self.directory):
                    current = self.tracker()
                    intent = self.get("write-intent", scope)
                    if current.get("generation")==a["generation"] and intent:
                        self.recover_write(current, scope, intent)
            return
        probe = (
            *self.expected,
            p["media"],
            episode,
            bool(p["tracking"].get("rewatch")),
        )
        now = time.time()
        needs_probe = not self.tracking_probe or (
            self.tracking_probe[0] != probe or self.tracking_probe[1] <= now
        )
        watch = self.get("watch", key)
        enough_time = self.reached_threshold(p, watch)
        done = self.get("history", key) or self.get("skipped", key)
        job = dict(account=a["generation"], session=p["session"], media=p["media"])
        prop = self.get("pending", key)
        review = (
            prop
            and not prop.get("offline")
            and "status" in prop
            and prop.get("account") == a["generation"]
        )
        ready = enough_time and not done and not review and watch.get("retry", 0) <= now
        if ready:
            with self.transaction():
                self.tracked_context(job, episode, key)
                if self.get("generation", "data") != epoch:
                    return
                watch = self.get("watch", key)
                if watch.get("retry", 0) > now:
                    ready = False
                else:
                    self.put("watch", key, dict(watch, retry=now + 60))
        if not needs_probe and not ready:
            if review and not done:
                self.reply(proposal=prop)
            return

        # Observe remote rewatch cycles when an episode starts, even if an
        # older viewing already has time or progress recorded for that episode.
        self.tracking_probe = (probe, now + 60)
        try:
            entry = self.site(a).read_entry(self.credential(a), a["id"], p["media"])
        except SessionExpired:
            raise
        except AccountError as exc:
            if ready and p["tracking"].get("mode") == "auto" and isinstance(exc, Unavailable):
                self.mal_alone(p, episode)
            if ready and p["tracking"].get("keep_pending"):
                with self.transaction():
                    self.tracked_context(job, episode, key)
                    if epoch == self.get("generation", "data"):
                        self.put(
                            "pending",
                            key,
                            dict(
                                key=key,
                                window=self.window,
                                media=p["media"],
                                title=p.get("match_title", ""),
                                episode=episode,
                                offline=True,
                                activity=now,
                                account=a["generation"],
                                base={"session": p["session"]},
                                total=p["total"] or 0,
                                rewatch=bool(p["tracking"].get("rewatch")),
                            ),
                        )
            if ready:
                raise
            return

        with self.transaction():
            _, current = self.tracked_context(job, episode, key)
            if epoch != self.get("generation", "data"):
                return
            cached_entry = self.remember_entry(a, current, entry, prepare_rewatch=True)
            if self.clear_completed_watch(scope,entry,current.get("total",0)):
                return
            self.tracking_probe = (probe, float("inf"))
            if self.cycle(a, current) != key or not ready:
                return
            if not self.active_tracking(
                current, ("ask", "auto")
            ) or not self.reached_threshold(current, self.get("watch", key)):
                return
            mode = current["tracking"]["mode"]
            existing = self.get("pending", key)
            if (
                (
                    existing
                    and not existing.get("offline")
                    and "status" in existing
                    and existing.get("account") == a["generation"]
                )
                or self.get("history", key)
                or self.get("skipped", key)
            ):
                return

            cycle = self.get("cycle", f"{a['id']}/{p['media']}")
            plan = plan_update(entry, episode, current["total"], current["tracking"].get("rewatch"),
                               cycle.get("phase"), cached_entry.get("keep_tracking_status"))
            if not plan:
                self.put("history", key, {"progress": entry["progress"]})
                self.delete("pending", key)
                return
            status, repeat_count = plan["status"], plan["repeat_count"]
            start_rewatch, can_advance = plan["start_rewatch"], plan["can_advance"]
            base = dict(entry, session=p["session"])
            prop = dict(
                revision=secrets.token_hex(8),
                title=p.get("match_title", ""),
                media=p["media"],
                window=self.window,
                key=key,
                episode=episode,
                before=entry["progress"],
                base=base,
                account=a["generation"],
                status=status,
                repeat_count=repeat_count,
                start_rewatch=start_rewatch,
                needs_review=mode == "ask" or not can_advance,
                activity=now,
                # Kept so the update can be checked again from Pending updates without playback.
                total=current["total"] or 0,
                rewatch=bool(current["tracking"].get("rewatch")),
            )
            self.put("pending", key, prop)

        if mode == "auto" and can_advance:
            try:
                self.write(
                    dict(
                        job,
                        base=base,
                        target=episode,
                        automatic=True,
                        tracked_proposal=prop,
                        status=status,
                        repeat_count=repeat_count,
                    )
                )
            except (AccountError, OSError, sqlite3.Error):
                with self.transaction():
                    if self.get("pending", key) == prop:
                        self.put("pending", key, dict(prop, needs_review=True))
                raise
        else:
            self.reply(proposal=prop)

    def credit_loop(self, stop):
        # A separate SQLite connection keeps the monotonic sampler independent
        # of browser approval, provider requests and AniList response times.
        counter = Worker(self.db_path, self.window, self.settings)
        try:
            while not stop.is_set():
                try:
                    epoch = counter.get("generation", "data")
                    if counter.data_generation != epoch or counter.get(
                        "cancel", self.window
                    ):
                        counter.previous = None
                        counter.data_generation = epoch
                    counter.sample(credit_only=True)
                    counter.listen()
                except (AccountError, sqlite3.Error, KeyError, ValueError):
                    counter.previous = None
                    counter.listen_previous = None
                stop.wait(0.25)
        finally:
            counter.db.close()

    # Last.fm -------------------------------------------------------------------

    def listened_track(self, p):
        """Artist, title and album to report: the recognized recording, else the file's tags."""
        auto = self.get("auto", self.window)
        hit = auto.get("hit") or {}
        if auto.get("session") == p.get("session") and hit.get("kind") == "recording" and hit.get("name"):
            mbid = hit.get("recording") or (hit.get("id") if hit.get("provider") in ("musicbrainz", "acoustid") else "")
            track = dict(artist=hit.get("artist") or p.get("artist", ""), track=hit["name"],
                         album=hit.get("album") or p.get("album", ""),
                         mbid=mbid if re.fullmatch(r"[0-9a-f-]{36}", str(mbid or "")) else "")
        else:
            track = dict(artist=p.get("artist", ""), track=p.get("track_title") or p.get("title", ""),
                         album=p.get("album", ""), mbid="")
        if not track["artist"] or not track["track"]:
            return None
        if p.get("duration"):
            track["duration"] = round(p["duration"])
        return track

    def listen(self):
        p = self.get("player", self.window)
        previous = self.listen_previous
        if previous and previous.get("time") == p.get("time"):
            return
        self.listen_previous = p
        account = self.get("lastfm-account", "current")
        if not account.get("name") or not p.get("scrobble"):
            return
        track = self.listened_track(p)
        if not track:
            return
        with self.transaction():
            state = self.get("listen", self.window)
            # A new file or new stream metadata starts a new listen. A recognition result for the
            # same tags only corrects the names, keeps the time and resends Now Playing.
            identity = [p["session"], p.get("artist", ""), p.get("track_title") or p.get("title", "")]
            if state.get("identity") != identity:
                state = dict(identity=identity, track=track, credited=0.0, start=p["wall"] / 1000,
                             now_playing=False, scrobbled=False, info=False)
            names = (track["artist"], track["track"], track.get("album"))
            if names != (state["track"]["artist"], state["track"]["track"], state["track"].get("album")) and not state["scrobbled"]:
                state.update(now_playing=False, info=False)
            state["track"] = dict(track, duration=track.get("duration") or state["track"].get("duration"))
            if (previous and previous.get("session") == p["session"] and previous.get("active") and p.get("active")
                    and not state["scrobbled"]):
                dt = p["time"] - previous["time"]
                if 0 < dt <= 2.5:
                    state["credited"] += dt
                point = lastfm.scrobble_point(p.get("duration"), (p.get("scrobbling") or {}).get("threshold"))
                state["point"] = point
                if point and state["credited"] >= point:
                    state["scrobbled"] = True
                    entry = dict(state["track"], timestamp=int(state["start"]), account=account["generation"],
                                 user=account["name"])
                    self.put("lastfm-queue", f"{account['generation']}/{int(state['start'])}/{self.window}", entry)
                    self.lastfm_history(entry, "queued")
            self.put("listen", self.window, state)

    def lastfm_history(self, track, status):
        history = self.get("lastfm-history", "global").get("tracks", [])
        key = (track["artist"], track["track"], track["timestamp"])
        history = [h for h in history if (h["artist"], h["track"], h["timestamp"]) != key]
        history.insert(0, dict(artist=track["artist"], track=track["track"], timestamp=track["timestamp"], status=status))
        self.put("lastfm-history", "global", {"tracks": history[:20]})

    def lastfm_session(self, account):
        if account.get("expired"):
            raise AccountError("Reconnect Last.fm to scrobble again.")
        key = self.vault.read("lastfm-" + account.get("generation", ""))
        if not key:
            raise AccountError("Reconnect Last.fm in this window.")
        return key

    def lastfm_failed(self, account, exc):
        if exc.code in lastfm.INVALID_SESSION:
            with self.transaction():
                current = self.get("lastfm-account", "current")
                if current.get("generation") == account.get("generation"):
                    self.put("lastfm-account", "current", dict(current, expired=True))
        self.lastfm_backoff = min(900, max(30, self.lastfm_backoff * 2))
        self.lastfm_retry = time.monotonic() + self.lastfm_backoff
        self.put("lastfm-status", "global", {"error": str(exc), "time": time.time()})

    def lastfm_tick(self, p):
        """Send Now Playing, track details and queued scrobbles from the operations thread."""
        account = self.get("lastfm-account", "current")
        if not account.get("name") or account.get("expired") or time.monotonic() < self.lastfm_retry:
            return
        state = self.get("listen", self.window)
        live = state and p.get("scrobble") and state.get("identity", [None])[0] == p.get("session")
        try:
            if live and p.get("active") and not state.get("now_playing"):
                if (p.get("scrobbling") or {}).get("now_playing", True):
                    lastfm.now_playing(self.lastfm_session(account), state["track"])
                with self.transaction():
                    current = self.get("listen", self.window)
                    if current.get("identity") == state["identity"]:
                        self.put("listen", self.window, dict(current, now_playing=True))
            if live and p.get("lastfm_info") and not state.get("info"):
                try:
                    info = lastfm.track_info(account["name"], state["track"])
                except lastfm.LastfmError as exc:
                    # A track Last.fm doesn't know has no play count. That must not hold up scrobbling.
                    if exc.retry or exc.code in lastfm.INVALID_SESSION:
                        raise
                    info = {}
                with self.transaction():
                    self.put("lastfm-track", self.window, dict(info, session=p["session"]))
                    current = self.get("listen", self.window)
                    if current.get("identity") == state["identity"]:
                        self.put("listen", self.window, dict(current, info=True))
            if time.monotonic() >= getattr(self, "lastfm_next_flush", 0):
                self.lastfm_next_flush = time.monotonic() + 5
                self.lastfm_flush(account)
            self.lastfm_backoff = 0
        except lastfm.LastfmError as exc:
            self.lastfm_failed(account, exc)

    def lastfm_flush(self, account):
        rows = self.db.execute(
            "SELECT scope,value FROM records WHERE category='lastfm-queue' AND scope LIKE ? ORDER BY scope LIMIT 50",
            (account["generation"] + "/%",),
        ).fetchall()
        if not rows:
            return
        session = self.lastfm_session(account)
        with serialized(self.directory):
            # The lock keeps other windows out while this one sends. Rows they already sent are gone.
            claimed = [(scope, json.loads(value)) for scope, value in rows if self.get("lastfm-queue", scope)]
            if not claimed:
                return
            # Delete only after Last.fm answers, so quitting mid-send keeps the plays. Last.fm ignores
            # a repeat with the same timestamp, so sending one twice is harmless.
            try:
                accepted, ignored = lastfm.scrobble(session, [entry for _, entry in claimed])
            except lastfm.LastfmError as exc:
                if not (exc.retry or exc.code in lastfm.INVALID_SESSION):
                    with self.transaction():
                        for scope, entry in claimed:
                            self.delete("lastfm-queue", scope)
                            self.lastfm_history(entry, "rejected")
                raise
            with self.transaction():
                for scope, _ in claimed:
                    self.delete("lastfm-queue", scope)
                for _, entry in claimed:
                    self.lastfm_history(entry, "sent" if not ignored else "sent or ignored")
                self.put("lastfm-status", "global", {"sent": time.time(), "accepted": accepted, "ignored": ignored})

    def adopt_lastfm_queue(self, name, generation, previous_name):
        """Move scrobbles queued under an earlier sign-in of the same Last.fm user to this sign-in.

        Entries queued by v2.9 and earlier carry no user, so they belong to the account being replaced.
        """
        rows = self.db.execute("SELECT scope,value FROM records WHERE category='lastfm-queue'").fetchall()
        for scope, value in rows:
            entry = json.loads(value)
            owner = entry.get("user") or previous_name
            if scope.startswith(generation + "/") or owner.casefold() != name.casefold():
                continue
            self.delete("lastfm-queue", scope)
            self.put("lastfm-queue", generation + scope[scope.find("/"):], dict(entry, account=generation, user=name))

    def mal_token(self, current):
        """A current MyAnimeList access token, refreshed and saved again well before it expires."""
        key = "mal-" + current.get("generation", "")
        saved = self.vault.read(key, shared=True)
        if current.get("expired") or not saved:
            raise mal.MalExpired("Connect MyAnimeList again in this window.")
        tokens = json.loads(saved)
        if not mal.refresh_due(tokens):
            return tokens["access"]
        # Refreshing ends the older refresh token, so only one window may do it at a time.
        with serialized(self.directory, "mal-token.lock"):
            tokens = json.loads(self.vault.read(key, shared=True) or saved)
            if mal.refresh_due(tokens):
                try:
                    tokens = mal.refresh(tokens)
                except mal.MalExpired:
                    raise
                except mal.MalError:
                    # The current token still works for a while, so an outage of the sign-in service can wait.
                    if tokens["expires"] <= time.time():
                        raise
                else:
                    self.vault.write(key, json.dumps(tokens), remember=bool(current.get("persistent")))
        return tokens["access"]

    def mal_id(self, media):
        """The MyAnimeList id of an AniList anime, from playback, the cache, or AniList itself."""
        if media < 0:
            return -media  # Not on AniList. See ListTools.anilist_media.
        player = self.get("player", self.window)
        found = player.get("mal") if player.get("media") == media else None
        if not found:
            found = self.get("mal-id", str(media)).get("id")
        if not found:
            data = graphql("query($id:Int){Media(id:$id){idMal}}", {"id": media}, None)
            found = (data.get("Media") or {}).get("idMal")
        if type(found) is not int or found <= 0:
            return None
        with self.transaction():
            self.put("mal-id", str(media), {"id": found, "activity": time.time()})
        return found

    def mal_queue(self, current, entry, **values):
        """Keep a MyAnimeList update until it is sent. It joins what already waits for the same anime.

        v2.10 reads mal, media, status, progress, dates, time and account, so those are always there."""
        found = self.mal_id(entry["media"])
        if not found:
            return False
        with self.transaction():
            waiting = self.get("mal-queue", str(found))
            if waiting.get("account") != current["generation"]:
                waiting = {}
            edit = dict(waiting.get("edit") or {})
            if values.get("follow"):
                # Progress recorded later replaces an older edit of the same fields.
                for name in ("status", "progress", "repeat"):
                    edit.pop(name, None)
            edit.update(values.pop("edit", None) or {})
            follow = values.pop("follow", False) or bool(waiting) and waiting.get("follow", True)
            self.put("mal-queue", str(found), dict(
                mal=found, media=entry["media"], status=entry["status"], progress=entry["progress"],
                repeat=entry.get("repeat") or 0, dates=values.get("dates", waiting.get("dates", False)),
                time=time.time(), account=current["generation"], follow=follow, **({"edit": edit} if edit else {})))
        return True

    def mal_send(self, entry, **values):
        """Queue an update for MyAnimeList and try to send it. Returns a note for the reply."""
        current = self.get("mal-account", "current")
        if not current.get("generation") or not entry.get("media") or not self.follows():
            return ""
        try:
            if not self.mal_queue(current, entry, **values):
                return " MyAnimeList has no entry for this anime."
            return self.mal_flush(current)
        except (mal.MalError, AccountError) as exc:
            return f" MyAnimeList update waits to be sent. {exc}"

    def mal_follow(self, entry, dates):
        """Queue the AniList entry's progress and status for MyAnimeList, then try to send it."""
        return self.mal_send(entry, dates=dates, follow=True) if entry.get("status") else ""

    def mal_flush(self, current):
        rows = self.db.execute("SELECT scope,value FROM records WHERE category='mal-queue' ORDER BY scope").fetchall()
        waiting = [(scope, json.loads(value)) for scope, value in rows]
        waiting = [(scope, item) for scope, item in waiting if item.get("account") == current["generation"]]
        if not waiting:
            return ""
        note, refused = "", None
        try:
            token = self.mal_token(current)
            for scope, item in waiting:
                edit = item.get("edit") or {}
                try:
                    remote, total = mal.read_anime(token, item["mal"])
                    fields = mal.plan(item["status"], item["progress"], remote,
                                      datetime.date.fromtimestamp(item["time"]), item.get("dates"), total,
                                      item.get("repeat")) if item.get("follow", True) else None
                    # What was chosen by hand is sent as it is, even when it lowers progress.
                    fields = dict(fields or {}, **listsync.mal_form(edit, total))
                    if fields:
                        mal.update(token, item["mal"], fields)
                        had = mal.current_form(remote)
                        with self.transaction():
                            self.remember_follow(item["media"], {name: had.get(name) for name in fields}, fields,
                                                 added=not remote, since=item["time"])
                    if edit.get("notes"):
                        remote, _ = mal.read_anime(token, item["mal"])
                        if len(remote.get("comments") or "") < len(edit["notes"].strip()):
                            note = " MyAnimeList shortened the notes."
                except mal.MalMissing:
                    pass  # Removed from MyAnimeList's catalog, so it can never be sent.
                except mal.MalExpired:
                    raise
                except mal.MalError as exc:
                    if exc.retry:
                        raise
                    # MyAnimeList refused this one. Keep it with the reason and send the others.
                    refused = exc
                    with self.transaction():
                        if self.get("mal-queue", scope) == item:
                            self.put("mal-queue", scope, dict(item, error=str(exc)))
                    continue
                with self.transaction():
                    if self.get("mal-queue", scope) == item:
                        self.delete("mal-queue", scope)
            if refused:
                raise refused
            self.mal_retry = 0
            return note
        except mal.MalExpired:
            with self.transaction():
                self.mark_expired(current["generation"])
            raise
        except mal.MalError as exc:
            self.mal_retry = min(getattr(self, "mal_retry", 0) + 1, 6)
            self.mal_next = time.monotonic() + max(60 * 2 ** self.mal_retry, exc.retry_after or 0)
            raise

    def mal_tick(self):
        """Keep the sign-in alive and retry waiting updates, backing off while MyAnimeList is unreachable."""
        if time.monotonic() < getattr(self, "mal_next", 0):
            return
        self.mal_next = time.monotonic() + 60
        current = self.get("mal-account", "current")
        if not current.get("generation") or current.get("expired"):
            return
        try:
            self.mal_token(current)
        except mal.MalExpired:
            if self.vault.read("mal-" + current["generation"], shared=True):
                with self.transaction():
                    self.mark_expired(current["generation"])
            return
        except mal.MalError:
            return
        if self.update_options()["list"] == "anilist":
            return
        try:
            self.mal_flush(current)
        except mal.MalError:
            pass

    def mal_alone(self, player, episode):
        """Record an episode on MyAnimeList while AniList cannot be reached. AniList gets it when it is back."""
        current = self.get("mal-account", "current")
        if not current.get("generation") or current.get("expired") or not self.follows():
            return
        try:
            token = self.credential(dict(current, site="myanimelist"))
            entry = self.mal_site.read_entry(token, "mal", player["media"])
        except AccountError:
            return
        plan = plan_update(entry, episode, player.get("total") or 0, False, None, None)
        if plan and plan["can_advance"]:
            status = self.mal_site.final_status(plan["status"], entry, episode, player.get("total") or 0)
            self.mal_follow(dict(entry, progress=episode, status=status or entry["status"],
                                 repeat=plan["repeat_count"] or entry["repeat"]), self.update_options()["dates"])

    # List entry editor ----------------------------------------------------------

    def edit_fields(self, account, fields, total):
        """Check an edit from the panel and turn it into the names listsync and account use."""
        own = account.get("site") == "myanimelist"
        checked = {}
        for name, value in fields.items():
            if name == "score":
                try:
                    checked["raw"] = listsync.to_raw(self.score_format(account), value)
                except ValueError as exc:
                    raise AccountError(str(exc)) from None
                continue
            if name == "status":
                valid = value in listsync.STATUS
            elif name == "progress":
                valid = type(value) is int and 0 <= value <= (total or 100000)
            elif name == "repeat":
                valid = type(value) is int and 0 <= value <= 1000
            elif name in ("startedAt", "completedAt"):
                try:
                    value = listsync.typed_date(value) if value else None
                except (ValueError, AttributeError) as exc:
                    raise AccountError(str(exc)) from None
                valid = True
            elif name in ("private", "hiddenFromStatusLists", "favourite"):
                if own:
                    raise AccountError("Only AniList has this field.")
                valid = type(value) is bool
            elif name in ("priority", "tags"):
                if not own and not (self.follows() and self.get("mal-account", "current").get("generation")):
                    raise AccountError("Only MyAnimeList has this field.")
                valid = value in (0, 1, 2) and type(value) is int if name == "priority" else \
                    isinstance(value, str) and len(value) <= 1000
            elif name == "notes":
                valid = isinstance(value, str) and len(value) <= 10000
            else:
                valid = False
            if not valid:
                raise AccountError("Check the edit. One of the values does not fit this field.")
            checked[name] = value
        return checked

    def entry_context(self, job):
        """The account, player and reviewed entry of an editor job."""
        account, p = self.subject(job)
        base = job.get("base") or {}
        if not account.get("id") or base.get("viewer") != account["id"] or base.get("media") != p["media"]:
            raise AccountError("The edit no longer belongs to this entry.")
        scope = f"{account['id']}/{p['media']}"
        if unresolved := self.get("write-intent", scope):
            self.recover_write(account, scope, unresolved)
            raise AccountError("Previous update was confirmed. Refresh before making another change.")
        return account, p, base, scope

    def edit_entry(self, job):
        """Send an edit of the list entry to the tracked list, and to MyAnimeList when it follows."""
        with serialized(self.directory):
            account, p, base, _ = self.entry_context(job)
            site, valid = self.site(account), lambda: self.subject(job)
            fields = self.edit_fields(account, job["fields"], p.get("total") or 0)
            if not fields:
                raise AccountError("Nothing to change.")
            mine = fields if site is self.mal_site else {
                name: value for name, value in fields.items() if name not in ("priority", "tags")}
            shared = {name: value for name, value in fields.items()
                      if name not in ("private", "hiddenFromStatusLists", "favourite")}
            failed, entry, before, details = None, dict(base), None, None
            if mine:
                try:
                    before = site.read_details(self.credential(account), base)
                    entry, details = site.save_entry(self.credential(account), base, mine, valid)
                except EntryChanged as exc:
                    with self.transaction():
                        self.remember_entry(account, p, exc.entry)
                    self.show(p, entry=dict(exc.entry, session=p["session"]))
                    raise
                except Unavailable as exc:
                    # One site being down does not hold back the other.
                    failed = exc
                    entry = dict(base, **{k: v for k, v in mine.items() if k in ("status", "progress", "repeat")})
            if not failed:
                self.remember_change(account, p, base, entry, before, details, fields, merge=bool(job.get("follow_up")))
            note = ""
            if shared and site is ANILIST and entry.get("status"):
                if (failed and not job.get("follow_up") and self.follows()
                        and self.get("mal-account", "current").get("generation")):
                    self.remember_change(account, p, base, base, names=shared, retry=True)
                note = self.mal_send(entry, edit=shared)
            if failed:
                raise AccountError(f"{site.name} was not updated. {failed} Apply the edit again to retry.{note}")
            if details:
                self.accept_entry(account, p, entry, details)
            self.reply(message="List entry saved." + note)
        self.reread(account, p, entry, job)

    def accept_entry(self, account, p, entry, details):
        with self.transaction():
            self.remember_entry(account, p, entry)
            self.clear_completed_watch(f"{account['id']}/{p['media']}", entry, p.get("total") or 0)
            self.remember_format(account, details)
        self.show(p, entry=dict(entry, session=p["session"]), details=self.shown_details(entry, details),
                   read_state="ready", last_write=time.time(), other=None, differences=None)

    def remember_format(self, account, details):
        current = self.get("account", "current")
        if (account.get("site") != "myanimelist" and details.get("score_format")
                and current.get("generation") == account.get("generation")
                and current.get("score_format") != details["score_format"]):
            self.put("account", "current", dict(current, score_format=details["score_format"]))

    def shown_details(self, entry, details):
        """Details as the panel shows them: dates as text, and the score in the format that is in use."""
        account = self.tracker()
        chosen = self.score_format(account)
        score = details["score"] if details.get("score_format") == chosen else listsync.from_raw(chosen, details["raw"])
        return dict(details, media=entry["media"], score=score, startedAt=listsync.mal_date(details["startedAt"]),
                    completedAt=listsync.mal_date(details["completedAt"]))

    def remove_entry(self, job):
        with serialized(self.directory):
            account, p, base, scope = self.entry_context(job)
            site = self.site(account)
            current = self.get("mal-account", "current")
            also = site is ANILIST and self.follows() and current.get("generation") and job.get("both")
            token = self.credential(account)
            before = site.read_details(token, base) if base.get("id") else {}
            site.delete_entry(token, base, lambda: self.subject(job))
            with self.transaction():
                self.delete("entry", scope)
                self.clear_proposals(scope)
                self.delete("watch-finished", scope)
            empty = dict(id=None, viewer=base["viewer"], media=base["media"], progress=0, status=None, repeat=0, updatedAt=None)
            self.remember_change(account, p, base, empty, before, {})
            message = f"Removed from {site.name}."
            found = self.mal_id(p["media"])
            if found and also:
                with self.transaction():
                    self.delete("mal-queue", str(found))
                try:
                    with mal.account_errors():
                        token = self.mal_token(current)
                        remote, _ = mal.read_anime(token, found)
                        mal.remove(token, found)
                    if remote:
                        with self.transaction():
                            self.remember_follow(p["media"], {
                                name: value for name, value in mal.current_form(remote).items() if value not in ("", 0, None)}, {})
                    message = "Removed from AniList and MyAnimeList."
                except AccountError as exc:
                    message += f" MyAnimeList still has it. {exc}"
            self.show(p, message=message, details=None, other=None, differences=None)
        self.handle(dict(job, op="read", quiet=True))

    def read_other(self, account, p, entry, details):
        """With both lists, read MyAnimeList's entry too and report where the lists disagree."""
        current = self.get("mal-account", "current")
        if not self.follows() or not current.get("generation"):
            return dict(other=None, differences=None)
        if current.get("expired"):
            return dict(other={"error": "MyAnimeList needs reconnecting."}, differences=None)
        try:
            token = self.credential(dict(current, site="myanimelist"))
            mal_id, remote = self.mal_site.anime(token, p["media"])
        except AccountError as exc:
            return dict(other={"error": str(exc)}, differences=None)
        other = listsync.entry_from_mal(remote, "mal", p["media"], mal_id)
        info = listsync.details_from_mal(remote)
        total = self.mal_site.totals[p["media"]]
        differences = listsync.differences(dict(entry, raw=details["raw"]), dict(other, raw=info["raw"]),
                                           p.get("total") or 0, total)
        waiting = self.get("mal-queue", str(mal_id))
        if waiting and waiting.get("account") == current["generation"]:
            differences = {}  # The update that settles it is still on its way.
        return dict(other=dict(other, **{key: info[key] for key in ("score", "raw", "priority", "tags")}, total=total),
                    differences=differences or None)

    def settle(self, job, account, p, entry, details, found, use, automatic=False):
        """Make one list match the other. Returns whether anything was sent, and a note.

        An automatic choice never lowers progress. That is left for the viewer to decide."""
        other, differences = found["other"], found["differences"] or {}
        keep, change = (0, 1) if use == "anilist" else (1, 0)
        source, target = (entry, other) if use == "anilist" else (other, entry)
        if not source.get("id"):
            raise AccountError("That list does not have this anime.")
        fields = {name: pair[keep] for name, pair in differences.items()}
        if not target.get("id"):
            fields = {name: source[name] for name in ("status", "progress", "repeat")}
            raw = details["raw"] if use == "anilist" else other["raw"]
            if raw:
                fields["raw"] = raw
        elif automatic:
            if "progress" in differences and differences["progress"][keep] < differences["progress"][change]:
                fields.pop("progress")
                fields.pop("status", None)
        if not fields:
            return False, ""
        self.subject(job)
        if use == "anilist":
            self.remember_change(account, p, entry, entry, names=fields, merge=automatic)
            return True, self.mal_send(entry, edit=fields)
        if p.get("total") and "progress" in fields:
            fields["progress"] = listsync.episodes(fields["progress"], p["total"], fields.get("status") == "COMPLETED")
        with serialized(self.directory):
            saved, info = ANILIST.save_entry(self.credential(account), entry, fields, lambda: self.subject(job))
            self.remember_change(account, p, entry, saved, details, info, merge=automatic)
        self.accept_entry(account, p, saved, info)
        return True, ""

    def reread(self, account, p, entry, job):
        """Show both lists as they are after an update that is already saved."""
        with contextlib.suppress(AccountError):
            self.read_list(account, p, entry, job)

    def read_list(self, account, p, entry, job):
        """After an entry is read: its other fields, and MyAnimeList's side when both lists are kept."""
        try:
            details = self.site(account).read_details(self.credential(account), entry)
        except SessionExpired:
            raise
        except AccountError:
            return
        with self.transaction():
            self.subject(job)
            self.remember_format(account, details)
        found = self.read_other(account, p, entry, details)
        use = job.get("use") or self.update_options()["disagree"]
        if job.get("use") or (found["differences"] and use != "ask"):
            sent, note = self.settle(job, account, p, entry, details, found, use, automatic=not job.get("use"))
            if sent:
                self.reply(message="The lists now match." if not note else "AniList is unchanged." + note)
                entry = self.site(account).read_entry(self.credential(account), account["id"], p["media"])
                details = self.site(account).read_details(self.credential(account), entry)
                with self.transaction():
                    self.subject(job)
                    self.remember_entry(account, p, entry)
                self.show(p, entry=dict(entry, session=p["session"]))
                found = self.read_other(account, p, entry, details)
        self.show(p, details=self.shown_details(entry, details), **found)

    def mal_connect(self, job):
        started = time.time()

        def valid():
            if self.get("mal-cancel", self.window).get("time", 0) >= started:
                raise AccountError("MyAnimeList sign-in cancelled.")

        import webbrowser
        self.reply(mal_signin=True, message="Approve mpv-rich-presence on MyAnimeList in your browser.")
        try:
            try:
                saved = mal.sign_in(valid, webbrowser.open)
                details = mal.profile(saved["access"])
            except mal.MalError as exc:
                raise AccountError(str(exc)) from None
            with serialized(self.directory):
                previous = self.get("mal-account", "current")
                generation = secrets.token_hex(16)
                persistent = self.vault.write("mal-" + generation, json.dumps(saved),
                                              remember=not job.get("session_only"))
                with self.transaction():
                    self.put("mal-account", "current", dict(details, generation=generation, persistent=persistent))
                    # Updates queued for the same user are still theirs to send.
                    if previous.get("name") == details["name"]:
                        self.db.execute("UPDATE records SET value=json_set(value,'$.account',?) "
                                        "WHERE category='mal-queue'", (generation,))
                    self.db.execute("UPDATE records SET value=json_set(value,'$.account',?) "
                                    "WHERE category='pending' AND scope LIKE ?",
                                    (generation, f"mal:{details.get('id') or details['name']}/%"))
                if previous.get("generation"):
                    self.vault.forget("mal-" + previous["generation"], previous.get("persistent"))
            self.mal_next = 0
            self.reply(message=f"Connected MyAnimeList as {details['name']}." if persistent else
                       f"Connected MyAnimeList as {details['name']} for this session.")
        finally:
            self.reply(mal_signin=None)

    def lastfm_connect(self, job):
        started = time.time()

        def cancelled():
            return self.get("lastfm-cancel", self.window).get("time", 0) >= started

        token = lastfm.request_token()
        url = lastfm.approval_url(token)
        self.reply(lastfm_signin=url, message="Approve mpv-rich-presence on Last.fm in your browser.")
        try:
            import webbrowser
            webbrowser.open(url)
            deadline = time.monotonic() + 300
            while True:
                if cancelled():
                    raise AccountError("Last.fm sign-in cancelled.")
                if time.monotonic() > deadline:
                    raise AccountError("Last.fm sign-in timed out. Connect again.")
                try:
                    session = lastfm.session_for(token)
                    break
                except lastfm.LastfmError as exc:
                    if exc.code != 14:  # 14: the viewer has not approved the token yet
                        raise AccountError(f"Last.fm sign-in failed. {exc}") from None
                time.sleep(3)
            try:
                details = lastfm.profile(session["name"])
            except lastfm.LastfmError:
                details = {"name": session["name"], "url": f"https://www.last.fm/user/{session['name']}", "avatar": ""}
            with serialized(self.directory):
                previous = self.get("lastfm-account", "current")
                generation = secrets.token_hex(16)
                persistent = self.vault.write("lastfm-" + generation, session["key"], remember=not job.get("session_only"))
                with self.transaction():
                    self.put("lastfm-account", "current", dict(details, generation=generation, persistent=persistent))
                    self.adopt_lastfm_queue(details["name"], generation, previous.get("name", ""))
                if previous.get("generation"):
                    self.vault.forget("lastfm-" + previous["generation"], previous.get("persistent"))
            self.lastfm_backoff, self.lastfm_retry = 0, 0
            self.reply(message=f"Connected Last.fm as {details['name']}." if persistent else
                       f"Connected Last.fm as {details['name']} for this session.")
        finally:
            self.reply(lastfm_signin=None)

    def defer_artwork(self,p,refresh,hit,include_album,sources=None):
        def render():
            worker = Worker(self.db_path,self.window,self.settings)
            try:
                for delay in (0,*MUSIC_RETRY_DELAYS):
                    until=time.monotonic()+delay
                    while True:
                        if (self.lookup_stop.is_set() or refresh!=worker.get("refresh",self.window) or
                            epoch!=worker.get("generation","cache") or
                            worker.recognition_context(p)!=worker.recognition_context(worker.get("player",self.window))):
                            return
                        remaining=until-time.monotonic()
                        if remaining<=0:
                            break
                        self.lookup_stop.wait(min(.25,remaining))
                    if not worker.recognize(p,artwork_only=(hit,include_album,sources)):
                        return
            except (AccountError,OSError,ValueError,sqlite3.Error):
                pass
            finally:
                worker.db.close()
        with self.artwork_lock:
            if self.artwork_context != (self.recognition_context(p), refresh):
                return
            if self.artwork_future:
                self.artwork_future.cancel()
            epoch=self.artwork_epoch
            self.artwork_future=self.artwork_pool.submit(render)

    def flush_service_status(self):
        """Share the latest hosted-service outcomes with the panel when they change."""
        version, states = service_status.snapshot()
        if version == getattr(self, "service_status_version", 0):
            return
        self.service_status_version = version
        with self.transaction():
            saved = self.get("service-status", "global")
            for name, entry in states.items():
                if entry.get("time", 0) >= saved.get(name, {}).get("time", 0):
                    saved[name] = entry
            self.put("service-status", "global", saved)

    def run(self):
        stop = threading.Event()
        self.lookup_stop=stop
        self.lookup_pool = ThreadPoolExecutor(max_workers=2,thread_name_prefix="lookup")
        self.artwork_pool = ThreadPoolExecutor(max_workers=2,thread_name_prefix="artwork")
        self.artwork_lock=threading.Lock()
        self.artwork_future=None
        self.artwork_context=None
        self.artwork_epoch=None
        sampler = threading.Thread(target=self.credit_loop, args=(stop,), daemon=True)
        sampler.start()
        try:
            self.operations()
        finally:
            stop.set()
            sampler.join()
            self.lookup_pool.shutdown(wait=False,cancel_futures=True)
            self.artwork_pool.shutdown(wait=False,cancel_futures=True)
            self.db.close()

    def operations(self):
        lookups = []
        lookup_context = None
        retry_at = 0
        attempts = (0,0)
        while True:
            row = None
            job = None
            self.expected = None
            self.notice_page = ""
            try:
                epoch = self.get("generation", "data")
                if self.data_generation != epoch:
                    self.previous = None
                    self.tracking_probe = None
                    self.data_generation = epoch
                cache_epoch = self.get("generation", "cache")
                if self.cache_generation != cache_epoch:
                    self.resolved = None
                    self.lookup_retry = 0
                    self.cache_generation = cache_epoch
                cancellation = self.get("cancel", self.window)
                if cancellation:
                    with self.transaction():
                        self.db.execute(
                            "DELETE FROM records WHERE category='pending' AND json_extract(value,'$.window')=? AND json_extract(value,'$.base.session')=?",
                            (self.window, cancellation.get("session")),
                        )
                        self.db.execute(
                            "DELETE FROM records WHERE category='job' AND json_extract(value,'$.window')=? AND json_extract(value,'$.session')=?",
                            (self.window, cancellation.get("session")),
                        )
                        self.delete("cancel", self.window)
                    self.previous = None

                row = self.db.execute(
                    "SELECT scope,value FROM records WHERE category='job' AND json_extract(value,'$.window')=? ORDER BY rowid LIMIT 1",
                    (self.window,),
                ).fetchone()
                if row:
                    with self.transaction():
                        if self.get("job", row[0]):
                            self.delete("job", row[0])
                        else:
                            row = None
                if row:
                    job = json.loads(row[1])
                    self.notice_page = job.get("notice_page", "")
                    if job["op"] not in ("connect", "disconnect", "reset", "mal-connect", "mal-disconnect"):
                        self.expected = (job.get("account"), job.get("session"))
                    self.handle(job)
                else:
                    self.sweep_watch()
                    self.flush_service_status()
                    p = self.get("player", self.window)
                    if self.lookup_pool is None:
                        self.recognize(p)
                    else:
                        context = (self.recognition_context(p),self.get("refresh",self.window),cache_epoch)
                        if context!=lookup_context:
                            lookup_context,retry_at,attempts=context,0,(0,0)
                            with self.artwork_lock:
                                self.artwork_context=context[:2]
                                self.artwork_epoch=context[2]
                                if self.artwork_future:
                                    self.artwork_future.cancel()
                        for running in lookups[:]:
                            key, future = running
                            if future.done():
                                lookups.remove(running)
                                if key==context and not future.cancelled():
                                    retry_at,attempts=future.result()
                        if p.get("allowed") and p.get("source","original")!="original" and retry_at is not None and (
                            time.monotonic()>=retry_at and len(lookups)<2 and all(key!=context for key,_ in lookups)
                        ):
                            future=self.lookup_pool.submit(self.background_lookup,p,attempts,context[1:])
                            lookups.append((context,future))
                            retry_at=None
                    a = self.tracker()
                    self.propose(a, p)
                    self.lastfm_tick(p)
                    self.mal_tick()
                    if time.monotonic() >= getattr(self,"next_completion_check",0):
                        self.next_completion_check=time.monotonic()+5
                        self.finish_watched_episode()
            except AccountError as exc:
                if isinstance(exc, SessionExpired) and self.expected:
                    with self.transaction():
                        self.mark_expired(self.expected[0])
                if job:
                    if job.get("quiet") or job.get("account") != self.tracker().get("generation"):
                        continue
                self.reply(message=str(exc), offline=True)
            except Exception as exc:
                if not job or not job.get("quiet"):
                    self.reply(message=failure_message(job, exc))
            time.sleep(0.25)

    def background_lookup(self,p,attempts,epochs):
        worker=Worker(self.db_path,self.window,self.settings)
        worker.artwork_pool=self.artwork_pool
        worker.defer_artwork=self.defer_artwork
        try:
            if (worker.get("refresh",self.window),worker.get("generation","cache"))!=epochs:
                return None,attempts
            worker.last_refresh=worker.get("refresh",self.window)
            worker.resolved=worker.recognition_context(p)
            worker.music_attempts,worker.video_attempts=attempts
            worker.lookup_retry=time.monotonic()
            worker.recognize(p)
            return worker.lookup_retry or None,(worker.music_attempts,worker.video_attempts)
        except (AccountError,OSError,ValueError,KeyError,sqlite3.Error):
            return None,attempts
        finally:
            worker.db.close()


def watch_owner(pid):
    # The worker may be blocked in a browser or network request when mpv is
    # killed. The OS closes both SQLite connections when the watchdog exits.
    if os.name == "nt":
        import ctypes
        from ctypes import wintypes

        kernel = ctypes.WinDLL("kernel32", use_last_error=True)
        kernel.OpenProcess.argtypes = (wintypes.DWORD, wintypes.BOOL, wintypes.DWORD)
        kernel.OpenProcess.restype = wintypes.HANDLE
        kernel.WaitForSingleObject.argtypes = (wintypes.HANDLE, wintypes.DWORD)
        kernel.WaitForSingleObject.restype = wintypes.DWORD
        kernel.CloseHandle.argtypes = (wintypes.HANDLE,)
        handle = kernel.OpenProcess(0x00100000, False, pid)  # SYNCHRONIZE
        if not handle:
            error = ctypes.get_last_error()
            if error == 87:  # ERROR_INVALID_PARAMETER: the process already exited
                sys.exit(0)
            raise ctypes.WinError(error)

        def wait():
            kernel.WaitForSingleObject(handle, 0xFFFFFFFF)  # INFINITE
            kernel.CloseHandle(handle)
            os._exit(0)
    else:

        def wait():
            while os.getppid() == pid:
                time.sleep(0.25)
            os._exit(0)

    threading.Thread(target=wait, daemon=True).start()


if __name__ == "__main__":
    if len(sys.argv) > 5:
        watch_owner(int(sys.argv[5]))
    settings = json.loads(sys.argv[3]) if len(sys.argv) > 3 else json.load(sys.stdin)
    config = (
        Path(sys.argv[4])
        if len(sys.argv) > 4
        else (Path(sys.argv[1]).parent.parent / "script-opts" / "rich-presence.conf")
    )
    if config.is_file():
        for line in config.read_text(encoding="utf-8-sig").splitlines():
            key, sep, value = line.partition("=")
            if sep and key.strip() in ("tmdb_key", "acoustid_key"):
                settings[key.strip()] = value.strip().strip('"')
    Worker(sys.argv[1], sys.argv[2], settings).run()
