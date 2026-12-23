# SPDX-License-Identifier: AGPL-3.0-or-later
"""How AniList and MyAnimeList list entries translate into each other. No requests are made here."""
import datetime
import re

# AniList status to MyAnimeList status and its rewatching switch.
STATUS = {"CURRENT": ("watching", False), "PLANNING": ("plan_to_watch", False), "COMPLETED": ("completed", False),
          "REPEATING": ("completed", True), "PAUSED": ("on_hold", False), "DROPPED": ("dropped", False)}
FROM_MAL = {pair[0]: status for status, pair in STATUS.items() if not pair[1]}
# Highest score and the AniList raw value of one point, for the formats that divide evenly.
FORMATS = {"POINT_100": (100, 1), "POINT_10_DECIMAL": (10, 10), "POINT_10": (10, 10), "POINT_5": (5, 20)}
# AniList stores its three smileys as these raw scores.
SMILEYS = (0, 35, 60, 85)
SCORE_FORMATS = (*FORMATS, "POINT_3")
NO_DATE = {"year": None, "month": None, "day": None}


def to_raw(score_format, value):
    """A score in an AniList format as its raw score out of 100. Raises ValueError when it does not fit."""
    decimal = score_format == "POINT_10_DECIMAL"
    if type(value) is not int and not (decimal and type(value) is float):
        raise ValueError("Enter a number.")
    if score_format == "POINT_3":
        if not 0 <= value <= 3:
            raise ValueError("Choose a score from 1 to 3.")
        return SMILEYS[value]
    if score_format not in FORMATS:
        raise ValueError("Unknown score format.")
    highest, point = FORMATS[score_format]
    if not 0 <= value <= highest:
        raise ValueError(f"Enter a score from 0 to {highest}.")
    raw = round(value * point)
    if abs(value * point - raw) > 1e-6:
        raise ValueError("Enter a score with one decimal at most.")
    return raw


def from_raw(score_format, raw):
    """A raw score in one of AniList's formats, for showing it in a format the account does not use."""
    if score_format == "POINT_3":
        return 0 if not raw else 1 if raw <= 35 else 2 if raw <= 60 else 3
    highest, point = FORMATS[score_format]
    if score_format == "POINT_10_DECIMAL":
        return raw / point
    return max(1, (raw + point // 2) // point) if raw else 0


def mal_score(raw):
    """AniList's raw score as MyAnimeList's 1 to 10, rounded half up. A real score never becomes 0."""
    return max(1, (raw + 5) // 10) if raw else 0


def raw_score(score):
    return (score or 0) * 10


def mal_status(status):
    if status not in STATUS:
        raise ValueError("Unknown list status.")
    return STATUS[status]


def anilist_status(status, rewatching):
    return "REPEATING" if rewatching and status == "completed" else FROM_MAL.get(status)


def mal_date(fuzzy):
    """An AniList date as MyAnimeList text, keeping a year or a year and month on its own."""
    fuzzy = fuzzy or {}
    if not fuzzy.get("year"):
        return ""
    text = f"{fuzzy['year']:04d}"
    if fuzzy.get("month"):
        text += f"-{fuzzy['month']:02d}"
        if fuzzy.get("day"):
            text += f"-{fuzzy['day']:02d}"
    return text


def fuzzy_date(text):
    match = re.fullmatch(r"(\d{4})(?:-(\d\d)(?:-(\d\d))?)?", text or "")
    if not match:
        return dict(NO_DATE)
    return dict(zip(("year", "month", "day"), (int(part) if part else None for part in match.groups())))


def typed_date(text):
    """A date typed as YYYY, YYYY-MM or YYYY-MM-DD. Raises ValueError when there is no such date."""
    fuzzy = fuzzy_date(text.strip())
    try:
        datetime.date(fuzzy["year"] or 0, fuzzy["month"] if fuzzy["month"] is not None else 1,
                      fuzzy["day"] if fuzzy["day"] is not None else 1)
    except ValueError:
        raise ValueError("Enter a date as YYYY-MM-DD, YYYY-MM or YYYY.") from None
    return fuzzy


def episodes(progress, total, completed=False):
    """Progress within a site's own episode count. Completed means all of that site's episodes."""
    if not total:
        return progress
    return total if completed else min(progress, total)


def entry_from_mal(remote, viewer, media, mal_id):
    """MyAnimeList's list status as the entry that account.read_entry returns for AniList."""
    if not remote:
        return dict(id=None, viewer=viewer, media=media, progress=0, status=None, repeat=0, updatedAt=None)
    try:
        updated = int(datetime.datetime.fromisoformat(remote["updated_at"].replace("Z", "+00:00")).timestamp())
    except (KeyError, AttributeError, ValueError):
        updated = None
    return dict(id=mal_id, viewer=viewer, media=media, progress=remote.get("num_episodes_watched") or 0,
                status=anilist_status(remote.get("status"), remote.get("is_rewatching")),
                repeat=remote.get("num_times_rewatched") or 0, updatedAt=updated)


def details_from_mal(remote):
    """The parts of a MyAnimeList entry that progress checks leave out, under AniList's names."""
    return dict(score=remote.get("score") or 0, raw=raw_score(remote.get("score")),
                startedAt=fuzzy_date(remote.get("start_date")), completedAt=fuzzy_date(remote.get("finish_date")),
                notes=remote.get("comments") or "", priority=remote.get("priority") or 0,
                tags=", ".join(remote.get("tags") or []))


def mal_form(fields, total=None):
    """Form values that make a MyAnimeList entry match these fields. Fields only AniList has are left out."""
    form = {}
    if "status" in fields:
        form["status"], rewatching = mal_status(fields["status"])
        form["is_rewatching"] = "true" if rewatching else "false"
    if "progress" in fields:
        form["num_watched_episodes"] = episodes(fields["progress"], total, fields.get("status") == "COMPLETED")
    if "raw" in fields:
        form["score"] = mal_score(fields["raw"])
    for name, key in (("repeat", "num_times_rewatched"), ("notes", "comments"), ("priority", "priority"), ("tags", "tags")):
        if name in fields:
            form[key] = fields[name]
    for name, key in (("startedAt", "start_date"), ("completedAt", "finish_date")):
        if name in fields:
            form[key] = mal_date(fields[name])
    return form


def differences(anilist, other, total=0, other_total=0):
    """Where two lists disagree: {field: (AniList value, MyAnimeList value)}.

    An anime on only one list, or scored on only one, is missing something rather than disagreeing."""
    if not anilist.get("id") or not other.get("id"):
        return {}
    found = {}
    completed = anilist["status"] == other["status"] == "COMPLETED"
    if anilist["progress"] != other["progress"] and not (
            completed and total and other_total and anilist["progress"] >= total and other["progress"] >= other_total):
        found["progress"] = (anilist["progress"], other["progress"])
    if anilist["status"] != other["status"]:
        found["status"] = (anilist["status"], other["status"])
    if anilist.get("raw") and other.get("raw") and mal_score(anilist["raw"]) != mal_score(other["raw"]):
        found["raw"] = (anilist["raw"], other["raw"])
    return found
