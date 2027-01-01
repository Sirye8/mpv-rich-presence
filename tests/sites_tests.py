# SPDX-License-Identifier: AGPL-3.0-or-later
"""Tracking and editing on AniList, on MyAnimeList, and on both, against stand-ins that keep a list."""
import contextlib
import html
from functools import partial
import json
from pathlib import Path
import sys
import tempfile
import time
import unittest
from unittest.mock import patch

sys.path.insert(0, str(Path(__file__).resolve().parents[1] / "script-modules/mpv-rich-presence"))
import account
from account import AccountError, EntryChanged, RateLimited, SessionExpired, SharedLimit, Unavailable
import backend
import listsync
import mal

MEDIA, MAL_ID = 195604, 52991
TODAY = {"year": 2026, "month": 12, "day": 24}


class FakeAniList:
    """One list entry behind AniList's GraphQL calls."""

    def __init__(self):
        self.row = dict(id=9, progress=3, status="CURRENT", repeat=0, updatedAt=1, raw=0, notes="", private=False,
                        hiddenFromStatusLists=False, startedAt=listsync.NO_DATE, completedAt=listsync.NO_DATE)
        self.favourite, self.format, self.sent = False, "POINT_100", []
        self.offline = self.refuse_writes = self.cut_off = False

    def __call__(self, query, args, token):
        if self.offline or (self.refuse_writes and query.startswith("mutation")):
            raise Unavailable("AniList is offline or timed out.")
        if "MediaListCollection" in query:
            rows = [dict(mediaId=media, status="PLANNING", progress=0, score=0, updatedAt=media,
                         media={"episodes": 12, "title": {"userPreferred": f"Show {media}", "english": f"English {media}"}})
                    for media in range(1, 46)]
            mine = [dict(mediaId=MEDIA, status=self.row["status"], progress=self.row["progress"], score=self.row["raw"],
                         updatedAt=999, media={"episodes": 12, "title": {"userPreferred": "Frieren"}})] if self.row else []
            # A custom list repeats an entry, and a long list comes in chunks.
            return {"MediaListCollection": {"hasNextChunk": args["chunk"] == 1, "lists": [
                {"entries": rows}, {"entries": rows[:1]}] if args["chunk"] == 1 else [{"entries": mine}]}}
        if "Page(" in query:
            fields = ("id", "progress", "status", "repeat", "updatedAt", "startedAt", "completedAt")
            return {"Page": {"mediaList": [dict({k: self.row[k] for k in fields}, userId=1, mediaId=MEDIA)] if self.row else []}}
        if "Viewer{" in query:
            row = self.row and dict(self.row, score=listsync.from_raw(self.format, self.row["raw"]))
            return {"Viewer": {"id": 1, "mediaListOptions": {"scoreFormat": self.format}},
                    "Media": {"isFavourite": self.favourite}, "MediaList": row}
        if query.startswith("query") and "isFavourite" in query:
            return {"Media": {"isFavourite": self.favourite}}
        if query.startswith("query"):
            return {"MediaList": dict(self.row, score=self.row["raw"])}
        self.sent.append(args)
        if "ToggleFavourite" in query:
            self.favourite = not self.favourite
            return {"ToggleFavourite": {}}
        if "DeleteMediaListEntry" in query:
            self.row = None
            return {"DeleteMediaListEntry": {"deleted": True}}
        if not self.row:
            self.row = dict(FakeAniList().row, id=10, progress=0)
        self.row.update({k: v for k, v in args.items() if k in self.row and k != "id"})
        self.row["raw"] = args.get("scoreRaw", self.row["raw"])
        self.row["updatedAt"] += 1
        # AniList adds a finish date by itself.
        if args.get("status") == "COMPLETED" and "completedAt" not in args and self.row["completedAt"] == listsync.NO_DATE:
            self.row["completedAt"] = TODAY
        if self.cut_off:
            self.cut_off = False
            raise RateLimited(60)
        return {"SaveMediaListEntry": dict(
            self.row, userId=1, mediaId=MEDIA, score=listsync.from_raw(self.format, self.row["raw"]),
            user={"mediaListOptions": {"scoreFormat": self.format}}, media={"isFavourite": self.favourite})}


class FakeMal:
    """One list entry behind MyAnimeList's REST calls."""

    def __init__(self):
        self.row = dict(status="watching", score=0, num_episodes_watched=3, is_rewatching=False,
                        updated_at="2026-12-23T10:00:00+00:00", num_times_rewatched=0, comments="", tags=[], priority=0)
        self.total, self.sent, self.error, self.clock, self.limit = 12, [], None, 0, 10**6

    def __call__(self, method, url, token=None, form=None, opener=None):
        if self.error:
            raise self.error
        if method == "GET" and "/animelist?" in url:
            return {"data": [{"node": {"id": MAL_ID, "title": "Frieren", "num_episodes": self.total,
                                       "alternative_titles": {"en": "Beyond Journey's End"}},
                              "list_status": dict(self.row)}] if self.row else [], "paging": {}}
        if method == "GET":
            # MyAnimeList encodes text in its answers, but not in what it is sent.
            row = self.row and dict(self.row, comments=html.escape(self.row["comments"]),
                                    tags=[html.escape(tag) for tag in self.row["tags"]])
            return dict({"id": MAL_ID, "num_episodes": self.total}, **({"my_list_status": row} if row else {}))
        if method == "DELETE":
            self.sent.append("removed")
            self.row = None
            return None
        self.sent.append(dict(form))
        self.row = self.row or dict(FakeMal().row, status="plan_to_watch", num_episodes_watched=0)
        for key, value in form.items():
            key = "num_episodes_watched" if key == "num_watched_episodes" else key
            self.row[key] = (value == "true" if key == "is_rewatching" else value.split(", ") if key == "tags"
                             else value[:self.limit] if key == "comments" else value)
        self.clock += 1
        self.row["updated_at"] = f"2026-12-23T10:00:{self.clock:02d}+00:00"
        return dict(self.row)


class SiteCase(unittest.TestCase):
    anilist_account, mal_account, settings = True, True, {}

    def setUp(self):
        directory = tempfile.TemporaryDirectory()
        self.addCleanup(directory.cleanup)
        self.worker = backend.Worker(Path(directory.name) / "db", "window", {})
        self.addCleanup(self.worker.db.close)
        self.worker.db.execute("CREATE TABLE records(category TEXT,scope TEXT,value TEXT,PRIMARY KEY(category,scope))")
        self.worker.vault.keyring = None
        self.worker.step_pause = 0
        self.anilist, self.mal = FakeAniList(), FakeMal()
        if self.anilist_account:
            self.worker.put("account", "current", {"id": 1, "name": "Viewer", "generation": "a1"})
            self.worker.vault.write("a1", "token")
        if self.mal_account:
            self.worker.put("mal-account", "current", {"id": 7, "name": "Viewer", "generation": "m1", "persistent": False})
            self.worker.vault.write("mal-m1", json.dumps(
                {"access": "x", "refresh": "r", "expires": time.time() + 9e6, "lifetime": 9e6}))
        self.worker.put("anilist-updates", "global", dict(self.settings))
        self.player = dict(session=1, media=MEDIA, mal=MAL_ID, episode="4", total=12, watch_episode=True, watch=True,
                           allowed=True, active=True, tracking={"mode": "ask", "threshold": 15})
        names = ("read_entry", "save_progress", "read_extras", "save_extras", "read_details", "save_entry", "delete_entry",
                 "read_library")
        for mock in (*(patch("backend." + name, partial(getattr(account, name), call=self.anilist)) for name in names),
                     patch("mal.call", self.mal)):
            mock.start()
            self.addCleanup(mock.stop)

    def watch(self, episode=4, **player):
        self.player.update(player, episode=str(episode), wall=time.time() * 1000)
        self.worker.put("player", "window", self.player)
        tracker = self.worker.tracker()
        key = self.worker.cycle(tracker, self.player)
        self.worker.put("watch", key, {"elapsed": 900})
        self.worker.tracking_probe = None
        self.worker.propose(tracker, self.player)
        # A first look can start a rewatch cycle, which counts its own time.
        if (later := self.worker.cycle(tracker, self.player)) != key:
            key = later
            self.worker.put("watch", key, {"elapsed": 900})
            self.worker.tracking_probe = None
            self.worker.propose(tracker, self.player)
        return self.worker.get("pending", key)

    def job(self, op, **values):
        self.worker.put("player", "window", dict(self.player, wall=time.time() * 1000))
        self.worker.handle(dict(op=op, account=self.worker.tracker().get("generation"), session=1, media=MEDIA, **values))
        return self.worker.get("response", "window")

    def accept(self, proposal):
        return self.job("accept", proposal=proposal["key"], revision=proposal["revision"])

    def edit(self, **fields):
        return self.job("edit-entry", base=self.job("read")["entry"], fields=fields)


class TrackerTests(SiteCase):
    def test_the_tracked_list_follows_the_setting_and_the_sign_ins(self):
        for chosen, signed_in, expected, follows in (
            (None, ("a", "m"), 1, True), (None, ("a",), 1, True), (None, ("m",), "mal:7", False), (None, (), None, True),
            ("both", ("a", "m"), 1, True), ("both", ("m",), "mal:7", False),
            ("anilist", ("a", "m"), 1, False), ("anilist", ("m",), None, False),
            ("myanimelist", ("a", "m"), "mal:7", False), ("myanimelist", ("a",), None, None)):
            self.worker.put("anilist-updates", "global", {"list": chosen} if chosen else {})
            for name, category, value in (("a", "account", {"id": 1, "generation": "a1"}),
                                          ("m", "mal-account", {"id": 7, "name": "V", "generation": "m1"})):
                self.worker.put(category, "current", value) if name in signed_in else self.worker.delete(category, "current")
            self.assertEqual(self.worker.tracker().get("id"), expected, (chosen, signed_in))
            if follows is not None:
                self.assertEqual(self.worker.follows(), follows, (chosen, signed_in))

    def test_an_expired_sign_in_marks_the_right_account(self):
        self.worker.mark_expired("m1")
        self.assertTrue(self.worker.get("mal-account", "current")["expired"])
        self.assertNotIn("expired", self.worker.get("account", "current"))

    def test_a_token_refreshed_by_another_window_is_used(self):
        old = json.dumps({"access": "old", "refresh": "r", "expires": time.time() + 5, "lifetime": 3600})
        new = json.dumps({"access": "new", "refresh": "r2", "expires": time.time() + 3600, "lifetime": 3600})
        with patch.object(self.worker.vault, "read", side_effect=[old, new]), \
                patch("mal.tokens", side_effect=AssertionError("refreshed twice")):
            self.assertEqual(self.worker.mal_token(self.worker.get("mal-account", "current")), "new")

    def test_a_refresh_outage_keeps_the_working_token(self):
        saved = {"access": "old", "refresh": "r", "expires": time.time() + 60, "lifetime": 3600}
        self.worker.vault.write("mal-m1", json.dumps(saved))
        with patch("mal.tokens", side_effect=mal.MalError("offline", retry=True)):
            self.assertEqual(self.worker.mal_token(self.worker.get("mal-account", "current")), "old")
            self.worker.vault.write("mal-m1", json.dumps(dict(saved, expires=time.time() - 1)))
            with self.assertRaises(mal.MalError):
                self.worker.mal_token(self.worker.get("mal-account", "current"))


class MyAnimeListOnlyTests(SiteCase):
    anilist_account = False

    def test_ask_saves_progress_without_anilist(self):
        proposal = self.watch(4)
        self.assertEqual(proposal["key"], f"mal:7/{MEDIA}/4/0")
        answer = self.accept(proposal)
        self.assertEqual(self.mal.sent, [{"num_watched_episodes": 4}])
        self.assertEqual(answer["entry"]["progress"], 4)
        self.assertIn("Progress saved", answer["message"])
        self.assertEqual(self.anilist.sent, [])
        self.assertFalse(self.worker.get("pending", proposal["key"]))

    def test_automatic_tracking_and_steps(self):
        self.player["tracking"] = {"mode": "auto", "threshold": 15}
        self.watch(4)
        self.assertEqual(self.mal.row["num_episodes_watched"], 4)
        self.accept(self.watch(7))
        self.assertEqual([form["num_watched_episodes"] for form in self.mal.sent], [4, 5, 6, 7])

    def test_a_new_anime_is_added_as_watching(self):
        self.mal.row = None
        self.accept(self.watch(1))
        self.assertEqual((self.mal.row["status"], self.mal.row["num_episodes_watched"]), ("watching", 1))

    def test_the_last_episode_completes_the_entry_with_a_date(self):
        self.worker.put("anilist-updates", "global", {"dates": True, "score_prompt": True})
        self.mal.row["num_episodes_watched"] = 11
        answer = self.accept(self.watch(12))
        self.assertEqual(self.mal.row["status"], "completed")
        self.assertTrue(self.mal.row["finish_date"])
        self.assertIn("Choose a score under MyAnimeList", answer["message"])
        self.job("score", score=9)
        self.assertEqual(self.mal.row["score"], 9)

    def test_a_rewatch_starts_counts_and_ends(self):
        self.player["tracking"]["rewatch"] = True
        self.mal.row.update(status="completed", num_episodes_watched=12)
        self.accept(self.watch(1))
        self.assertEqual((self.mal.row["status"], self.mal.row["is_rewatching"], self.mal.row["num_episodes_watched"]),
                         ("completed", True, 1))
        self.mal.row["num_episodes_watched"] = 11
        self.accept(self.watch(12))
        self.assertEqual((self.mal.row["is_rewatching"], self.mal.row["num_times_rewatched"]), (False, 1))

    def test_an_offline_proposal_can_be_reviewed_later(self):
        self.player["tracking"]["keep_pending"] = True
        self.mal.error = mal.MalError("MyAnimeList is offline or timed out.", retry=True)
        with self.assertRaises(Unavailable):
            self.watch(4)
        self.mal.error = None
        key = f"mal:7/{MEDIA}/4/0"
        self.assertTrue(self.worker.get("pending", key)["offline"])
        self.job("check-pending", proposal=key)
        self.job("apply-pending", proposal=key, revision=self.worker.get("pending", key)["revision"])
        self.assertEqual(self.mal.row["num_episodes_watched"], 4)

    def test_an_expired_sign_in_keeps_the_proposal(self):
        proposal = self.watch(4)
        self.mal.error = mal.MalExpired("expired")
        with self.assertRaisesRegex(SessionExpired, "Reconnect MyAnimeList"):
            self.accept(proposal)
        self.assertTrue(self.worker.get("pending", proposal["key"]))

    def test_an_anime_missing_from_myanimelist_says_so(self):
        self.player["mal"] = 0
        with patch("backend.graphql", return_value={"Media": {"idMal": None}}), \
                self.assertRaisesRegex(AccountError, "not on MyAnimeList"):
            self.watch(4)

    def test_a_season_with_fewer_episodes_there_still_settles(self):
        self.mal.total = 11
        self.mal.row["num_episodes_watched"] = 11
        self.accept(self.watch(12))
        self.assertEqual((self.mal.row["num_episodes_watched"], self.mal.row["status"]), (11, "completed"))

    def test_disconnecting_clears_only_this_users_updates(self):
        self.watch(4)
        self.worker.put("pending", "1/2/3/0", {"account": "a1"})
        self.job("mal-disconnect", forget_queue=True)
        self.assertFalse(self.worker.get("pending", f"mal:7/{MEDIA}/4/0"))
        self.assertTrue(self.worker.get("pending", "1/2/3/0"))

    def test_the_editor_covers_every_field(self):
        answer = self.edit(status="PAUSED", progress=2, score=7, repeat=2, startedAt="2026-01", completedAt="",
                           notes="Good", priority=2, tags="a, b")
        self.assertEqual(self.mal.sent, [{"status": "on_hold", "is_rewatching": "false", "num_watched_episodes": 2,
                                          "score": 7, "num_times_rewatched": 2, "comments": "Good", "priority": 2,
                                          "tags": "a, b", "start_date": "2026-01", "finish_date": ""}])
        self.assertEqual((answer["details"]["score"], answer["details"]["startedAt"], answer["details"]["tags"]),
                         (7, "2026-01", "a, b"))
        for field in ("private", "hiddenFromStatusLists", "favourite"):
            with self.assertRaisesRegex(AccountError, "Only AniList"):
                self.edit(**{field: True})
        self.job("remove-entry", base=self.job("read")["entry"])
        self.assertIsNone(self.mal.row)


class BothTests(SiteCase):
    def test_one_decision_updates_both_lists(self):
        self.accept(self.watch(4))
        self.assertEqual((self.anilist.row["progress"], self.mal.row["num_episodes_watched"]), (4, 4))

    def test_anilist_failing_does_not_hold_back_myanimelist(self):
        proposal = self.watch(4)
        self.anilist.refuse_writes = True
        with self.assertRaises(AccountError):
            self.accept(proposal)
        self.assertEqual((self.anilist.row["progress"], self.mal.row["num_episodes_watched"]), (3, 4))
        self.anilist.refuse_writes = False
        # The first read settles the update whose answer never came.
        with self.assertRaisesRegex(AccountError, "could not be confirmed"):
            self.job("read")
        self.job("read")
        self.accept(self.watch(4))
        self.assertEqual(self.anilist.row["progress"], 4)

    def test_automatic_tracking_goes_on_while_anilist_is_unreachable(self):
        self.player["tracking"]["mode"] = "auto"
        self.anilist.offline = True
        with self.assertRaises(Unavailable):
            self.watch(4)
        self.assertEqual(self.mal.row["num_episodes_watched"], 4)
        self.anilist.offline = False
        self.watch(4)
        self.assertEqual(self.anilist.row["progress"], 4)

    def test_ask_never_sends_anything_by_itself(self):
        self.anilist.offline = True
        with self.assertRaises(Unavailable):
            self.watch(4)
        self.assertEqual(self.mal.sent, [])

    def test_an_edit_reaches_both_lists_converted(self):
        answer = self.edit(score=85, status="COMPLETED", progress=12, notes="Good", private=True, favourite=True, priority=1)
        self.assertEqual({k: self.anilist.row[k] for k in ("raw", "status", "progress", "notes", "private")},
                         {"raw": 85, "status": "COMPLETED", "progress": 12, "notes": "Good", "private": True})
        self.assertTrue(self.anilist.favourite)
        self.assertEqual(self.mal.sent, [{"score": 9, "status": "completed", "is_rewatching": "false",
                                          "num_watched_episodes": 12, "comments": "Good", "priority": 1}])
        self.assertEqual(answer["message"], "List entry saved.")
        # Setting it again must not toggle the favourite back.
        self.edit(favourite=True)
        self.assertTrue(self.anilist.favourite)

    def test_a_field_only_myanimelist_has_leaves_anilist_alone(self):
        self.edit(priority=2)
        self.assertEqual((self.anilist.sent, self.mal.sent), ([], [{"priority": 2}]))

    def test_an_edit_can_lower_progress_on_both(self):
        self.edit(progress=1)
        self.assertEqual((self.anilist.row["progress"], self.mal.row["num_episodes_watched"]), (1, 1))

    def test_an_edit_waits_for_myanimelist_and_joins_later_progress(self):
        self.mal.error = mal.MalError("MyAnimeList is offline or timed out.", retry=True)
        self.assertIn("waits to be sent", self.edit(score=60)["message"])
        self.accept(self.watch(4))
        waiting = self.worker.get("mal-queue", str(MAL_ID))
        self.assertEqual((waiting["edit"], waiting["progress"], waiting["status"]), ({"raw": 60}, 4, "CURRENT"))
        self.mal.error = None
        self.worker.mal_next = 0
        self.worker.mal_tick()
        self.assertEqual(self.mal.sent, [{"num_watched_episodes": 4, "score": 6}])
        self.assertFalse(self.worker.get("mal-queue", str(MAL_ID)))

    def test_an_edit_goes_to_myanimelist_when_anilist_is_down(self):
        base = self.job("read")["entry"]
        self.anilist.refuse_writes = True
        with self.assertRaisesRegex(AccountError, "AniList was not updated"):
            self.job("edit-entry", base=base, fields={"score": 90})
        self.assertEqual((self.anilist.row["raw"], self.mal.row["score"]), (0, 9))

    def test_an_edit_stops_when_the_entry_changed(self):
        base = self.job("read")["entry"]
        self.anilist.row.update(progress=8, updatedAt=50)
        with self.assertRaises(EntryChanged):
            self.job("edit-entry", base=base, fields={"score": 90})
        self.assertEqual((self.anilist.sent, self.mal.sent), ([], []))

    def test_adding_an_anime_needs_a_status(self):
        self.anilist.row = self.mal.row = None
        with self.assertRaisesRegex(AccountError, "Choose a status"):
            self.edit(score=80)
        self.edit(status="PLANNING")
        self.assertEqual((self.anilist.row["status"], self.mal.row["status"]), ("PLANNING", "plan_to_watch"))

    def test_progress_and_other_edits_go_together(self):
        self.job("write", base=self.job("read")["entry"], target=5, status="CURRENT", fields={"score": 85})
        self.assertEqual((self.anilist.row["progress"], self.anilist.row["raw"]), (5, 85))
        answer = self.worker.get("response", "window")
        self.assertEqual((answer["other"]["progress"], answer["other"]["score"], answer["details"]["score"]), (5, 9, 85))

    def test_saved_list_records_can_be_cleared(self):
        self.worker.put("mal-queue", "1", {"account": "m1"})
        self.worker.put("anilist-updates", "global", {"list": "both"})
        self.job("clear", category="mal-queue", scope="1")
        self.job("clear", category="anilist-updates", scope="global")
        self.assertFalse(self.worker.get("mal-queue", "1") or self.worker.get("anilist-updates", "global"))

    def test_shortened_notes_are_reported(self):
        self.mal.limit = 5
        self.assertIn("shortened the notes", self.edit(notes="A longer note")["message"])

    def test_bad_values_are_refused_before_anything_is_sent(self):
        for fields in ({"score": 101}, {"score": 8.5}, {"progress": 13}, {"progress": -1}, {"repeat": True},
                       {"startedAt": "2026-02-30"}, {"startedAt": 5}, {"status": "WATCHING"}, {"private": 1},
                       {"priority": 3}, {"unknown": 1}, {}):
            with self.assertRaises(AccountError, msg=fields):
                self.edit(**fields)
        self.assertEqual((self.anilist.sent, self.mal.sent), ([], []))

    def test_removing_can_cover_one_list_or_both(self):
        base = self.job("read")["entry"]
        self.job("remove-entry", base=base)
        self.assertIsNone(self.anilist.row)
        self.assertTrue(self.mal.row)
        self.anilist.row = FakeAniList().row
        answer = self.job("remove-entry", base=self.job("read")["entry"], both=True)
        self.assertIsNone(self.mal.row)
        self.assertIn("AniList and MyAnimeList", answer["message"])

    def test_an_entry_left_on_myanimelist_can_be_removed(self):
        self.anilist.row = None
        self.job("remove-entry", base=self.job("read")["entry"], both=True)
        self.assertEqual((self.mal.row, self.anilist.sent), (None, []))

    def test_a_refused_update_does_not_block_the_others(self):
        current = self.worker.get("mal-account", "current")
        for ident in ("1", "2"):
            self.worker.put("mal-queue", ident, dict(mal=int(ident), media=int(ident), status="CURRENT", progress=5,
                                                     dates=False, time=time.time(), account="m1"))
        call = self.mal.__call__

        def refuse(method, url, *args, **options):
            if "/anime/1/" in url:
                raise mal.MalError("MyAnimeList request failed (HTTP 400).")
            return call(method, url, *args, **options)

        with patch("mal.call", refuse), self.assertRaises(mal.MalError):
            self.worker.mal_flush(current)
        self.assertIn("400", self.worker.get("mal-queue", "1")["error"])
        self.assertFalse(self.worker.get("mal-queue", "2"))


class AniListOnlyTests(SiteCase):
    settings = {"list": "anilist"}

    def test_myanimelist_is_left_alone(self):
        self.accept(self.watch(4))
        self.edit(score=90)
        self.assertEqual(self.mal.sent, [])
        self.assertFalse(self.worker.get("mal-queue", str(MAL_ID)))
        with self.assertRaisesRegex(AccountError, "Only MyAnimeList"):
            self.edit(priority=1)

    def test_a_chosen_format_wins_over_the_accounts(self):
        self.worker.put("anilist-updates", "global", {"list": "anilist", "score_format": "POINT_5"})
        self.assertEqual(self.edit(score=3)["details"]["score"], 3)
        self.assertEqual(self.anilist.row["raw"], 60)
        self.assertEqual(self.worker.get("account", "current")["score_format"], "POINT_100")


class DisagreementTests(SiteCase):
    def lists(self, anilist, other):
        self.anilist.row.update(anilist)
        self.mal.row.update(other)

    def use(self, setting):
        self.worker.put("anilist-updates", "global", {"disagree": setting})

    def test_equal_lists_report_nothing(self):
        answer = self.job("read")
        self.assertIsNone(answer["differences"])
        self.assertEqual(answer["other"]["progress"], 3)

    def test_nothing_is_settled_after_the_account_changed(self):
        self.lists({"progress": 3}, {"num_episodes_watched": 5})
        read = self.worker.read_other

        def switch(*args):
            found = read(*args)
            self.worker.put("account", "current", {"id": 2, "name": "Other", "generation": "a2"})
            return found
        with patch.object(self.worker, "read_other", switch):
            with contextlib.suppress(account.AccountError):
                self.job("read", use="myanimelist")
        self.assertEqual((self.anilist.sent, self.mal.sent), ([], []))

    def test_ask_shows_both_and_sends_nothing(self):
        self.lists({"progress": 5, "raw": 85}, {"num_episodes_watched": 7, "score": 6})
        answer = self.job("read")
        self.assertEqual(answer["differences"], {"progress": [5, 7], "raw": [85, 60]})
        self.assertEqual((self.anilist.sent, self.mal.sent), ([], []))

    def test_a_choice_can_lower_progress(self):
        self.lists({"progress": 5}, {"num_episodes_watched": 7})
        answer = self.job("read", use="anilist")
        self.assertEqual(self.mal.row["num_episodes_watched"], 5)
        self.assertIsNone(answer["differences"])

    def test_myanimelist_can_be_copied_to_anilist(self):
        self.lists({"progress": 5, "raw": 85}, {"num_episodes_watched": 7, "score": 6, "status": "on_hold"})
        answer = self.job("read", use="myanimelist")
        self.assertEqual((self.anilist.row["progress"], self.anilist.row["raw"], self.anilist.row["status"]),
                         (7, 60, "PAUSED"))
        self.assertIsNone(answer["differences"])
        self.assertEqual(self.mal.sent, [])

    def test_a_winning_list_settles_it_without_lowering_progress(self):
        self.use("anilist")
        self.lists({"progress": 7, "raw": 85}, {"num_episodes_watched": 5, "score": 6})
        self.job("read")
        self.assertEqual((self.mal.row["num_episodes_watched"], self.mal.row["score"]), (7, 9))
        self.lists({"progress": 4}, {"num_episodes_watched": 12, "status": "completed"})
        answer = self.job("read")
        self.assertEqual(self.mal.row["num_episodes_watched"], 12)
        self.assertEqual(self.mal.row["status"], "completed")
        self.assertEqual(set(answer["differences"]), {"progress", "status"})
        self.use("myanimelist")
        self.job("read")
        self.assertEqual((self.anilist.row["progress"], self.anilist.row["status"]), (12, "COMPLETED"))

    def test_an_anime_on_one_list_can_be_added_to_the_other(self):
        self.anilist.row["raw"] = 85
        self.mal.row = None
        answer = self.job("read")
        self.assertIsNone(answer["differences"])
        self.assertIsNone(answer["other"]["id"])
        self.assertEqual(self.mal.sent, [])
        self.job("read", use="anilist")
        self.assertEqual((self.mal.row["num_episodes_watched"], self.mal.row["score"]), (3, 9))
        self.anilist.row = None
        self.job("read", use="myanimelist")
        self.assertEqual((self.anilist.row["progress"], self.anilist.row["status"], self.anilist.row["raw"]),
                         (3, "CURRENT", 90))

    def test_myanimelist_being_down_only_hides_its_side(self):
        self.mal.error = mal.MalError("MyAnimeList is offline or timed out.", retry=True)
        answer = self.job("read")
        self.assertEqual(answer["entry"]["progress"], 3)
        self.assertIn("offline", answer["other"]["error"])


class SharedWaitTests(SiteCase):
    def test_each_site_keeps_its_own_wait(self):
        path = self.worker.db_path
        SharedLimit(path, "MyAnimeList").hold(60)
        self.assertGreater(SharedLimit(path, "MyAnimeList").wait(), 50)
        self.assertLessEqual(SharedLimit(path).wait(), 0)



class LibraryTests(SiteCase):
    settings = {"dates": False}

    def test_the_list_is_paged_filtered_and_read_once(self):
        page = self.job("list-read")["library"]
        self.assertEqual((page["total"], page["pages"], len(page["items"])), (46, 2, 40))
        self.assertEqual((page["items"][0]["title"], page["counts"]), ("Frieren", {"PLANNING": 45, "CURRENT": 1}))
        with patch("backend.read_library", side_effect=AssertionError("read again")):
            self.assertEqual(len(self.job("list-read", page=9)["library"]["items"]), 6)
            self.assertEqual(self.job("list-read", status="CURRENT")["library"]["count"], 1)
            found = self.job("list-read", query="english 45")["library"]
        self.assertEqual([item["title"] for item in found["items"]], ["Show 45"])

    def open(self):
        self.player.update(media=5, mal=None)  # Something else is playing.
        self.worker.put("mal-id", str(MEDIA), {"id": MAL_ID})
        self.job("list-read")
        return self.job("list-open", key=MEDIA)["picked"]

    def test_an_anime_that_is_not_playing_can_be_edited(self):
        picked = self.open()
        self.assertEqual((picked["title"], picked["entry"]["progress"], picked["other"]["progress"]), ("Frieren", 3, 3))
        response = self.job("edit-entry", pick=MEDIA, base=picked["entry"], fields={"score": 90, "progress": 2})
        self.assertEqual((self.anilist.row["raw"], self.anilist.row["progress"], self.mal.row["score"]), (90, 2, 9))
        self.assertEqual(response["picked"]["entry"]["progress"], 2)
        self.assertNotIn("entry", response)
        listed = self.job("list-read", query="Frieren")["library"]["items"][0]
        self.assertEqual((listed["progress"], listed["score"]), (2, 90))

    def test_moving_forward_steps_and_counts_the_episode(self):
        picked = self.open()
        self.job("write", pick=MEDIA, base=picked["entry"], target=5, status=None)
        self.assertEqual([sent["progress"] for sent in self.anilist.sent], [4, 5])
        self.assertTrue(self.worker.get("history", f"1/{MEDIA}/5/0"))

    def test_one_step_records_the_next_episode(self):
        self.open()
        self.job("list-step", key=MEDIA, progress=3)
        self.assertEqual((self.anilist.row["progress"], self.mal.row["num_episodes_watched"]), (4, 4))
        with self.assertRaisesRegex(AccountError, "changed to episode 4"):
            self.job("list-step", key=MEDIA, progress=3)  # A second click on a row that is not updated yet.
        self.assertEqual(self.anilist.row["progress"], 4)

    def test_one_step_resumes_and_completes(self):
        self.anilist.row.update(status="PAUSED", progress=10)
        self.open()
        self.job("list-step", key=MEDIA, progress=10)
        self.assertEqual((self.anilist.row["status"], self.anilist.row["progress"]), ("CURRENT", 11))
        self.job("list-step", key=MEDIA, progress=11)
        self.assertEqual((self.anilist.row["status"], self.anilist.row["progress"]), ("COMPLETED", 12))
        with self.assertRaisesRegex(AccountError, "already recorded"):
            self.job("list-step", key=MEDIA, progress=12)

    def test_opening_an_anime_offline_says_so(self):
        self.open()
        self.worker.library = None  # The helper restarted.
        with patch("backend.read_library", side_effect=AccountError("offline")), self.assertRaises(AccountError):
            self.job("list-open", key=MEDIA)
        self.assertEqual(self.worker.get("response", "window")["picked"], {"key": MEDIA, "read_state": "offline"})

    def test_an_edit_needs_the_anime_that_was_opened(self):
        picked = self.open()
        with self.assertRaisesRegex(AccountError, "My list"):
            self.job("edit-entry", pick=77, base=dict(picked["entry"], media=77), fields={"score": 90})
        self.assertFalse(self.anilist.sent)

    def test_the_list_belongs_to_the_account_that_read_it(self):
        self.job("list-read")
        self.worker.put("account", "current", {"id": 2, "name": "Other", "generation": "a2"})
        with self.assertRaisesRegex(AccountError, "Reconnect"):  # Read again for the new account, never reused.
            self.job("list-open", key=MEDIA)


class MyAnimeListLibraryTests(SiteCase):
    anilist_account = False

    def test_an_entry_is_found_by_its_myanimelist_id(self):
        for answer, media in (({"Media": {"id": MEDIA}}, MEDIA), (AccountError("404"), -MAL_ID)):
            self.worker.delete("mal-id", str(MEDIA))
            self.player.update(media=5, mal=None)
            self.assertEqual(self.job("list-read", query="journey")["library"]["items"][0]["key"], MAL_ID)
            with patch("library.graphql", side_effect=[answer]):
                picked = self.job("list-open", key=MAL_ID)["picked"]
            self.assertEqual((picked["media"], picked["entry"]["progress"]), (media, self.mal.row["num_episodes_watched"]))
            self.job("edit-entry", pick=media, base=picked["entry"], fields={"score": 7})
            self.assertEqual(self.mal.row["score"], 7)


class UndoTests(SiteCase):
    def undo(self):
        self.worker.library = None
        return self.job("undo", change=self.worker.get("response", "window")["undo"]["id"])

    def lists(self):
        return tuple({k: v for k, v in row.items() if v and k not in ("id", "updatedAt", "updated_at")} if row else None
                     for row in (self.anilist.row, self.mal.row))

    def setUp(self):
        super().setUp()
        self.anilist.row.update(raw=70, notes="Old", private=True, startedAt={"year": 2026, "month": 1, "day": 2})
        self.mal.row.update(score=8, comments="Mine", tags=["a", "b"], start_date="2026-01-03", finish_date="")

    def test_an_edit_goes_back_to_what_each_list_had(self):
        before = self.lists()
        self.edit(score=95, notes="New", progress=6, startedAt="2026-05", tags="c", favourite=True)
        self.assertNotEqual(self.lists(), before)
        response = self.undo()
        self.assertEqual(self.lists(), before)
        self.assertFalse(self.anilist.favourite)
        self.assertIsNone(response["undo"])
        self.assertEqual(response["entry"]["progress"], 3)

    def test_a_recorded_episode_can_be_undone_and_is_not_offered_again(self):
        self.worker.put("anilist-updates", "global", {"dates": True})
        self.anilist.row["startedAt"] = listsync.NO_DATE
        before = self.lists()
        self.accept(self.watch())
        self.assertEqual(self.anilist.row["progress"], 4)
        self.undo()
        self.assertEqual(self.lists(), before)
        self.assertFalse(self.watch())

    def test_a_follow_up_does_not_swallow_a_change_made_elsewhere(self):
        self.edit(progress=5)
        self.anilist.row.update(progress=9, updatedAt=50)
        self.mal.row["num_episodes_watched"] = 11
        self.worker.put("anilist-updates", "global", {"disagree": "myanimelist"})
        self.job("read")
        self.assertEqual(self.anilist.row["progress"], 11)
        with self.assertRaisesRegex(AccountError, "changed again"):
            self.undo()
        self.assertEqual(self.anilist.row["progress"], 11)

    def test_a_removed_entry_comes_back_on_both(self):
        before = self.lists()
        self.job("remove-entry", base=self.job("read")["entry"], both=True)
        self.assertEqual(self.lists(), (None, None))
        self.undo()
        self.assertEqual(self.lists(), before)

    def test_an_added_entry_is_taken_off_again(self):
        self.anilist.row = self.mal.row = None
        self.job("edit-entry", base=self.job("read")["entry"], fields={"status": "PLANNING"})
        self.assertTrue(self.anilist.row and self.mal.row)
        self.undo()
        self.assertEqual(self.lists(), (None, None))

    def test_dates_that_anilist_fills_in_are_undone_too(self):
        self.anilist.row.update(progress=11)
        entry = self.job("read")["entry"]
        self.job("list-step", base=entry, progress=11)
        self.assertEqual((self.anilist.row["status"], self.anilist.row["completedAt"]), ("COMPLETED", TODAY))
        self.undo()
        self.assertEqual((self.anilist.row["status"], self.anilist.row["progress"], self.anilist.row["completedAt"]),
                         ("CURRENT", 11, listsync.NO_DATE))

    def test_an_undo_that_was_cut_off_can_be_finished(self):
        before = self.anilist.row["raw"], self.mal.row["score"], self.mal.row["comments"]
        self.edit(score=80, notes="Good")
        self.anilist.cut_off = True
        with self.assertRaises(RateLimited):
            self.undo()
        self.assertEqual((self.anilist.row["raw"], self.mal.row["score"]), (before[0], 8))
        self.undo()
        self.assertEqual((self.anilist.row["raw"], self.mal.row["score"], self.mal.row["comments"]), before)

    def test_a_busy_anilist_is_tried_again_only_when_that_is_on(self):
        self.anilist.cut_off = True
        with self.assertRaisesRegex(AccountError, "AniList was not updated"):
            self.edit(score=80)
        self.job("read")
        self.worker.put("anilist-updates", "global", {"retry_busy": True})
        # The edit arrived, but not the answer. The second try finds it and doesn't take it for somebody else's.
        self.anilist.cut_off = True
        with unittest.mock.patch("backend.time.sleep") as waited:
            self.edit(score=70, progress=5)
        waited.assert_called_once_with(60)
        self.assertEqual((self.anilist.row["raw"], self.anilist.row["progress"]), (70, 5))
        # Three refusals are enough.
        entry = self.job("read")["entry"]
        with unittest.mock.patch("backend.time.sleep") as waited, \
                unittest.mock.patch.object(backend.ANILIST, "save_entry", side_effect=RateLimited(7)):
            with self.assertRaisesRegex(AccountError, "AniList was not updated"):
                self.job("edit-entry", base=entry, fields={"score": 60})
        self.assertEqual([call.args[0] for call in waited.call_args_list], [7, 7])

    def half_saved(self, **fields):
        """An edit that MyAnimeList takes while AniList is down."""
        self.anilist.refuse_writes = True
        with self.assertRaisesRegex(AccountError, "AniList was not updated"):
            self.edit(**fields)
        self.anilist.refuse_writes = False

    def test_an_edit_anilist_missed_is_undone_without_the_change_before_it(self):
        self.edit(score=80)
        before = self.lists()
        self.half_saved(notes="New")
        self.assertEqual(self.mal.row["comments"], "New")
        self.job("read")
        self.undo()
        self.assertEqual(self.lists(), before)

    def test_an_edit_that_anilist_took_on_the_second_try_is_undone_on_both(self):
        before = self.lists()
        self.half_saved(notes="New", score=90)
        self.edit(notes="New", score=90)
        self.assertEqual((self.anilist.row["notes"], self.mal.row["comments"]), ("New", "New"))
        self.undo()
        self.assertEqual(self.lists(), before)

    def test_a_missed_rating_stays_with_the_edit_it_follows(self):
        before = self.lists()
        self.edit(progress=5)
        self.anilist.refuse_writes = True
        with self.assertRaisesRegex(AccountError, "AniList was not updated"):
            self.job("edit-entry", base=self.job("read")["entry"], fields={"score": 90}, follow_up=True)
        self.anilist.refuse_writes = False
        self.job("read")
        self.undo()
        self.assertEqual(self.lists(), before)

    def test_special_characters_in_notes_and_tags_survive_an_undo(self):
        text = 'é 日本 & 100% "ok" &amp;'
        self.edit(notes=text, tags="a & b")
        self.edit(notes="", tags="")
        self.undo()
        self.assertEqual((self.mal.row["comments"], self.mal.row["tags"]), (text, ["a & b"]))

    def test_a_later_change_elsewhere_is_left_alone(self):
        self.edit(score=95)
        self.anilist.row.update(progress=9, updatedAt=50)
        with self.assertRaisesRegex(AccountError, "changed again"):
            self.undo()
        self.assertEqual((self.anilist.row["progress"], self.anilist.row["raw"], self.mal.row["score"]), (9, 95, 10))
        self.assertFalse(self.worker.get("list-undo", "1/last"))

    def test_only_myanimelist_changing_elsewhere_is_left_alone(self):
        self.edit(score=95)
        self.mal.row["score"] = 3
        self.assertIn("left as it is", self.undo()["message"])
        self.assertEqual((self.anilist.row["raw"], self.mal.row["score"]), (70, 3))

    def test_an_update_still_waiting_is_never_sent(self):
        self.mal.error = mal.MalError("offline", retry=True)
        self.edit(score=95)
        self.assertTrue(self.worker.get("mal-queue", str(MAL_ID)))
        self.undo()
        self.assertFalse(self.worker.get("mal-queue", str(MAL_ID)))
        self.assertEqual((self.anilist.row["raw"], self.mal.row["score"]), (70, 8))

    def test_myanimelist_failing_can_be_retried(self):
        before = self.lists()
        self.edit(score=95)
        self.mal.error = mal.MalError("offline", retry=True)
        with self.assertRaisesRegex(AccountError, "not undone yet"):
            self.undo()
        self.mal.error = None
        self.job("read")
        self.undo()
        self.assertEqual(self.lists(), before)

    def test_disconnecting_forgets_the_change(self):
        self.edit(score=95)
        with patch.object(self.worker.vault, "forget"):
            self.job("disconnect")
        self.assertFalse(self.worker.get("list-undo", "1/last"))


if __name__ == "__main__":
    unittest.main()
