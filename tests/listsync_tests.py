# SPDX-License-Identifier: AGPL-3.0-or-later
"""Every field AniList and MyAnimeList keep, converted in both directions."""
from pathlib import Path
import sys
import unittest

sys.path.insert(0, str(Path(__file__).resolve().parents[1] / "script-modules/mpv-rich-presence"))
import listsync


class ScoreTests(unittest.TestCase):
    def test_anilist_scores_round_half_up_for_myanimelist(self):
        for raw, expected in ((0, 0), (None, 0), (1, 1), (4, 1), (5, 1), (14, 1), (15, 2), (60, 6), (84, 8),
                              (85, 9), (94, 9), (95, 10), (100, 10)):
            self.assertEqual(listsync.mal_score(raw), expected, raw)

    def test_a_myanimelist_score_survives_the_round_trip(self):
        for score in range(11):
            self.assertEqual(listsync.mal_score(listsync.raw_score(score)), score)

    def test_each_format_becomes_a_raw_score(self):
        for score_format, value, raw in (
            ("POINT_100", 85, 85), ("POINT_10_DECIMAL", 8.5, 85), ("POINT_10_DECIMAL", 7.3, 73), ("POINT_10", 8, 80),
            ("POINT_5", 3, 60), ("POINT_5", 5, 100), ("POINT_3", 1, 35), ("POINT_3", 2, 60), ("POINT_3", 3, 85),
            ("POINT_100", 0, 0), ("POINT_3", 0, 0)):
            self.assertEqual(listsync.to_raw(score_format, value), raw, (score_format, value))

    def test_every_choice_shows_as_it_was_picked(self):
        for score_format, choices in (("POINT_100", range(101)), ("POINT_10", range(11)), ("POINT_5", range(6)),
                                      ("POINT_3", range(4)), ("POINT_10_DECIMAL", [n / 10 for n in range(101)])):
            for value in choices:
                self.assertEqual(listsync.from_raw(score_format, listsync.to_raw(score_format, value)), value)

    def test_values_outside_a_format_are_refused(self):
        for score_format, value in (
            ("POINT_100", 101), ("POINT_100", -1), ("POINT_100", 8.5), ("POINT_10", 11), ("POINT_5", 6),
            ("POINT_3", 4), ("POINT_10_DECIMAL", 10.1), ("POINT_10_DECIMAL", 7.25), ("POINT_10", True),
            ("POINT_10_DECIMAL", float("nan")), ("POINT_10_DECIMAL", float("inf")), ("POINT_100", "85"),
            ("POINT_7", 1)):
            with self.assertRaises(ValueError, msg=(score_format, value)):
                listsync.to_raw(score_format, value)


class StatusTests(unittest.TestCase):
    def test_every_status_goes_both_ways(self):
        for anilist, status, rewatching in (
            ("CURRENT", "watching", False), ("PLANNING", "plan_to_watch", False), ("COMPLETED", "completed", False),
            ("REPEATING", "completed", True), ("PAUSED", "on_hold", False), ("DROPPED", "dropped", False)):
            self.assertEqual(listsync.mal_status(anilist), (status, rewatching))
            self.assertEqual(listsync.anilist_status(status, rewatching), anilist)

    def test_an_unknown_status_is_not_guessed(self):
        with self.assertRaises(ValueError):
            listsync.mal_status("WATCHING")
        self.assertIsNone(listsync.anilist_status("something_new", False))


class DateTests(unittest.TestCase):
    def test_full_and_partial_dates_keep_what_is_known(self):
        for fuzzy, text in (({"year": 2026, "month": 12, "day": 3}, "2026-12-03"),
                            ({"year": 2026, "month": 2, "day": None}, "2026-02"),
                            ({"year": 2026, "month": None, "day": None}, "2026")):
            self.assertEqual(listsync.mal_date(fuzzy), text)
            self.assertEqual(listsync.fuzzy_date(text), fuzzy)

    def test_no_date_stays_empty(self):
        empty = {"year": None, "month": None, "day": None}
        for text in (None, "", "soon"):
            self.assertEqual(listsync.fuzzy_date(text), empty)
        for fuzzy in (None, {}, empty, {"year": None, "month": 5, "day": 1}):
            self.assertEqual(listsync.mal_date(fuzzy), "")

    def test_a_day_without_a_month_keeps_the_year(self):
        self.assertEqual(listsync.mal_date({"year": 2026, "month": None, "day": 4}), "2026")

    def test_typed_dates_are_checked(self):
        self.assertEqual(listsync.typed_date("2024-02-29"), {"year": 2024, "month": 2, "day": 29})
        self.assertEqual(listsync.typed_date(" 2024 "), {"year": 2024, "month": None, "day": None})
        for text in ("2023-02-29", "2024-13", "24-01-01", "2024/01/01", "0000", "tomorrow"):
            with self.assertRaises(ValueError, msg=text):
                listsync.typed_date(text)


class EpisodeTests(unittest.TestCase):
    def test_progress_stays_within_each_sites_count(self):
        self.assertEqual(listsync.episodes(5, 12), 5)
        self.assertEqual(listsync.episodes(13, 12), 12)
        self.assertEqual(listsync.episodes(13, 0), 13)
        self.assertEqual(listsync.episodes(13, None), 13)

    def test_a_completed_season_is_complete_on_a_site_that_counts_more(self):
        self.assertEqual(listsync.episodes(12, 13, completed=True), 13)
        self.assertEqual(listsync.episodes(13, 12, completed=True), 12)
        self.assertEqual(listsync.episodes(12, 0, completed=True), 12)


class EntryTests(unittest.TestCase):
    remote = {"status": "completed", "score": 9, "num_episodes_watched": 3, "is_rewatching": True,
              "updated_at": "2026-12-23T10:00:00+00:00", "num_times_rewatched": 2, "start_date": "2025-01",
              "finish_date": "2025-04-02", "comments": "Great", "priority": 1, "tags": ["a", "b"]}

    def test_a_myanimelist_entry_reads_like_an_anilist_one(self):
        entry = listsync.entry_from_mal(self.remote, "mal:9", 8, 80)
        self.assertEqual({key: entry[key] for key in ("id", "viewer", "media", "progress", "status", "repeat")},
                         {"id": 80, "viewer": "mal:9", "media": 8, "progress": 3, "status": "REPEATING", "repeat": 2})
        self.assertEqual(entry["updatedAt"], 1798020000)

    def test_an_anime_that_is_not_listed_has_no_id(self):
        self.assertEqual(listsync.entry_from_mal({}, "mal:9", 8, 80), {
            "id": None, "viewer": "mal:9", "media": 8, "progress": 0, "status": None, "repeat": 0, "updatedAt": None})

    def test_details_go_both_ways(self):
        details = listsync.details_from_mal(self.remote)
        self.assertEqual(details, {
            "score": 9, "raw": 90, "startedAt": {"year": 2025, "month": 1, "day": None},
            "completedAt": {"year": 2025, "month": 4, "day": 2}, "notes": "Great", "priority": 1, "tags": "a, b"})
        form = listsync.mal_form({"status": "REPEATING", "progress": 3, "repeat": 2, "raw": 90, "notes": "Great",
                                  "startedAt": details["startedAt"], "completedAt": details["completedAt"],
                                  "priority": 1, "tags": "a, b", "private": True, "hiddenFromStatusLists": True,
                                  "favourite": True}, 12)
        self.assertEqual(form, {
            "status": "completed", "is_rewatching": "true", "num_watched_episodes": 3, "num_times_rewatched": 2,
            "score": 9, "comments": "Great", "start_date": "2025-01", "finish_date": "2025-04-02", "priority": 1,
            "tags": "a, b"})

    def test_clearing_a_field_sends_an_empty_value(self):
        self.assertEqual(listsync.mal_form({"raw": 0, "notes": "", "completedAt": None}),
                         {"score": 0, "comments": "", "finish_date": ""})

    def test_only_given_fields_are_sent(self):
        self.assertEqual(listsync.mal_form({"raw": 85}), {"score": 9})
        self.assertEqual(listsync.mal_form({"status": "PAUSED"}), {"status": "on_hold", "is_rewatching": "false"})


class DifferenceTests(unittest.TestCase):
    def entry(self, **fields):
        return dict({"id": 1, "progress": 5, "status": "CURRENT", "repeat": 0, "raw": 85}, **fields)

    def test_equal_lists_have_no_difference(self):
        self.assertEqual(listsync.differences(self.entry(), self.entry(raw=90)), {})

    def test_progress_status_and_score_are_compared(self):
        self.assertEqual(listsync.differences(self.entry(), self.entry(progress=7, status="PAUSED", raw=60)), {
            "progress": (5, 7), "status": ("CURRENT", "PAUSED"), "raw": (85, 60)})

    def test_an_entry_missing_from_one_list_is_not_a_disagreement(self):
        self.assertEqual(listsync.differences(self.entry(), self.entry(id=None, progress=0, status=None)), {})

    def test_a_missing_score_is_not_a_disagreement(self):
        self.assertEqual(listsync.differences(self.entry(raw=0), self.entry(raw=90)), {})

    def test_a_season_counted_differently_agrees_once_completed(self):
        self.assertEqual(listsync.differences(self.entry(progress=12, status="COMPLETED"),
                                              self.entry(progress=13, status="COMPLETED"), 12, 13), {})


if __name__ == "__main__":
    unittest.main()
