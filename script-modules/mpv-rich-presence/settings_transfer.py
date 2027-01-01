# SPDX-License-Identifier: AGPL-3.0-or-later
"""Move panel settings between installs with the v2.0.0 database schema."""

import argparse
import json
import os
from pathlib import Path
import re
import sqlite3

FORMAT = "mpv-rich-presence-settings"
FORMAT_VERSION = 1
MAX_BYTES = 8 * 1024 * 1024
SOURCES = frozenset("auto anime movie-tv movie tv original local tmdb-movie tmdb-tv tvmaze wikidata musicbrainz acoustid stream".split())
POSITIONS = frozenset(f"{side}-{edge}" for side in ("top", "bottom") for edge in ("left", "center", "right"))
BUTTON_SITES = frozenset(
    "off provider custom anilist myanimelist tmdb imdb tvmaze wikidata musicbrainz lastfm stream search-youtube search-google"
    " anilist-profile lastfm-profile myanimelist-profile".split())
# Profile buttons, with the first release that knows each.
PROFILE_SITES = {"anilist-profile": (2, 7), "lastfm-profile": (2, 7), "myanimelist-profile": (2, 11)}
LAYOUTS = frozenset(f"{name}_layout" for name in "anime audio video movie tv recording stream".split())
APPEARANCE = {
    "preset": {"original", "clean", "detailed", "private"},
    "language": {"original", "english", "romaji", "native"},
    "numbering": {"relative", "original", "both"},
    "timer": {"progress", "remaining", "session", "off"},
    "compact": {"name", "details", "state"},
    **dict.fromkeys("group episode art badge tooltip button details state spoilers custom stream_channel stream_title stream_link".split(), bool),
    **dict.fromkeys("headline details_template state_template large_url details_url state_url".split(), str),
    **dict.fromkeys("large_text_template small_text_template large_image_url".split(), str),
    "large_image": {"cover", "still", "mpv", "custom", "off"},
    "small_image": {"status", "provider", "off"},
    "while_paused": {"keep", "generic", "hide"},
    "pause_timeout": lambda value: type(value) is int and 0 <= value <= 1440,
    "buttons": lambda value: isinstance(value, list) and len(value) <= 2 and all(
        isinstance(button, dict) and set(button) == {"label", "url"}
        and all(isinstance(part, str) for part in button.values()) for button in value
    ),
    "button_slots": lambda value: isinstance(value, list) and len(value) <= 2 and all(
        isinstance(slot, dict) and "site" in slot and set(slot) <= {"site", "fallback", "label", "url"}
        and all(isinstance(part, str) and len(part) <= 512 for part in slot.values())
        and slot["site"] in BUTTON_SITES and slot.get("fallback", "off") in BUTTON_SITES - {"custom"} for slot in value
    ),
}
# Values added to a setting that older releases already had.
NEW_VALUES = {("panel-theme", "preset", "contrast"): (2, 6), ("panel-theme", "preset", "frosted"): (3, 0),
              ("panel-theme", "preset", "light"): (3, 0), ("panel-theme", "method", "frosted"): (3, 0)}
# Settings added after v2.0.0, with the first release that reads them.
INTRODUCED = {**{("scrobbling", key): (2, 4) for key in ("enabled", "now_playing", "while_hidden", "videos", "threshold")},
              ("save-scopes", "Last.fm"): (2, 4)}
INTRODUCED |= {("appearance", key): (2, 6) for key in ("stream_channel", "stream_title", "stream_link")}
INTRODUCED |= {("recognition-options", "fingerprint"): (2, 6)}
INTRODUCED |= {("anilist-updates", key): (2, 7) for key in ("step", "already_done", "changed")}
INTRODUCED |= {("anilist-updates", key): (2, 10) for key in ("dates", "score_prompt")}
INTRODUCED |= {("anilist-updates", key): (2, 11) for key in ("list", "disagree", "score_format", "view")}
INTRODUCED |= {("anilist-updates", "retry_busy"): (3, 2)}
# Whole records added after v2.0.0.
NEW_CATEGORIES = dict.fromkeys(("panel-options", "recognition-prompt", "personal-videos", "choice"), (3, 0))
INTRODUCED |= {("appearance", key): (2, 3) for key in
              "button_slots large_image small_image large_image_url large_text_template small_text_template while_paused pause_timeout".split()}


def integer(low, high):
    return lambda value: type(value) is int and low <= value <= high


def strings(value):
    return isinstance(value, list) and all(isinstance(item, str) and "\0" not in item for item in value)


FIELDS = {
    "appearance": APPEARANCE,
    "exclude": {"blocked": bool},
    "scrobbling": {**dict.fromkeys(("enabled", "now_playing", "while_hidden", "videos"), bool),
                   "threshold": lambda value: type(value) is int and (value == 0 or 10 <= value <= 100)},
    "privacy": {"mode": {"full", "hidden", "generic"}, "block_lookup": bool},
    "sources": {"source": SOURCES},
    "tracking": {
        "mode": {"off", "manual", "ask", "auto"}, "threshold": integer(1, 1440),
        "ask_timing": {"threshold", "end", "leave"}, "ask_position": POSITIONS,
        "ask_leave_position": POSITIONS | {"center"},
        "ask_timeout": lambda value: type(value) is int and (value == 0 or 5 <= value <= 300),
        **dict.fromkeys("without_sharing resume rewatch keep_pending coverage".split(), bool),
    },
    "panel": {"position": POSITIONS, "yield_idle_pin": bool},
    "panel-theme": {
        "preset": {"frosted", "glass", "midnight", "graphite", "light", "contrast", "custom"},
        **dict.fromkeys(("background", "accent"), lambda value: isinstance(value, str) and bool(re.fullmatch("[0-9a-fA-F]{6}", value))),
        "opacity": integer(40, 100), "strength": integer(2, 32), "blur": bool, "contrast": bool,
        "method": {"frosted", "classic", "gaussian", "box"},
    },
    "panel-options": {
        "density": {"comfortable", "compact"}, "card_size": {"small", "medium", "large"}, "motion": {"springy", "calm", "off"}, "speed": {"relaxed", "normal", "fast"},
        "accent": {"cover", "card", "windows", "theme", "custom"}, "scheme": {"theme", "windows"}, "prompts": {"pill", "corners"},
        "pill_place": POSITIONS, "sharing_mode": {"full", "generic"}, "tracking_mode": {"manual", "ask", "auto"},
        "width": integer(280, 1200), "height": integer(200, 2400), "zoom": integer(60, 200),
        **dict.fromkeys(("x", "y", "pill_x", "pill_y"), integer(0, 1000)),
        "accent_color": lambda value: isinstance(value, str) and bool(re.fullmatch("[0-9a-fA-F]{6}", value)),
        **dict.fromkeys(("home_order", "home_hidden"),
                        lambda value: strings(value) and len(value) <= 40 and all(len(item) <= 64 for item in value)),
        "home_sizes": lambda value: isinstance(value, dict) and len(value) <= 40 and all(
            len(part) <= 64 and size in ("small", "medium", "large") for part, size in value.items()),
        **dict.fromkeys("magnetic lift resume remember lock_place lock_size lock_layout lock_all follow_aura update_check update_auto light_video".split(), bool),
    },
    "folder-filter": {"mode": {"disabled", "whitelist", "blacklist"}, "folders": strings},
    "recognition-options": {**dict.fromkeys(("tv_rules", "sidecar_metadata", "confirm_fingerprint"), bool),
                            "fingerprint": {"auto", "ask", "off"}},
    "recognition-prompt": {"enabled": bool, "hold": bool, "level": {"doubt", "balanced", "often"}, "about": {"all", "videos", "music"},
                           "start": {"full", "small"}, "view": {"list", "grid"}, "titles": integer(0, 8), "seconds": integer(0, 600), "position": POSITIONS},
    "personal-videos": {"mode": {"ignore", "ask", "media"},
                        "folders": lambda value: strings(value) and len(value) <= 256 and all(len(item) <= 4096 for item in value)},
    "match": {"id": integer(1, 2**31-1), "offset": integer(-9999, 9999),
              "episode": integer(1, 9999), "not_anime": bool},
    "watch-retention": {"months": integer(0, 120)},
    "anilist-updates": {"step": bool, "dates": bool, "score_prompt": bool, "retry_busy": bool,
                        "already_done": {"label", "remove"}, "changed": {"rebuild", "conflict"},
                        "list": {"anilist", "myanimelist", "both"}, "view": {"rows", "covers"}, "disagree": {"ask", "anilist", "myanimelist"},
                        "score_format": {"account", "POINT_100", "POINT_10_DECIMAL", "POINT_10", "POINT_5", "POINT_3"}},
    "save-scopes": {page: {"global", "folder", "file"} for page in
                    ("Appearance", "Recognition & folders", "Privacy & windows", "AniList", "Last.fm")},
}
GLOBAL_ONLY = {"panel", "panel-theme", "panel-options", "folder-filter", "recognition-options", "watch-retention", "save-scopes",
               "anilist-updates", "recognition-prompt", "personal-videos"}
# Image links are fetched by the panel and sent to Discord, so only https is accepted.
https_image = lambda value: isinstance(value, str) and (not value or re.fullmatch(r"https://[^\s\"'<>\\]+", value) is not None)
PIN_FIELDS = {
    **dict.fromkeys(("cover", "still"), https_image),
    **dict.fromkeys("provider kind name title match year numbering genre link imdb artist album notation episode_title stream_title recording group_title release_date show_type".split(), str),
    "id": lambda value: type(value) in (int, str), "live": bool,
    **dict.fromkeys(("release", "release_group"), lambda value: value is None or isinstance(value, str)),
    "duration_ms": lambda value: value is None or (type(value) is int and 0 <= value < 2**31),
    "score": lambda value: type(value) in (int, float) and 0 <= value <= 1,
    "years": strings, "artist_names": strings,
    "release_candidates": list, "artwork": list, "covers": list,
}
# What was picked in the prompt. A pick only needs its service and number; the rest is shown in the list of choices.
CHOICE_FIELDS = {**PIN_FIELDS, "label": str, "saved": lambda value: type(value) is int and value >= 0, "groups": list,
                 "year": lambda value: type(value) in (int, str)}
TV_FIELDS = {"provider": {"tmdb-tv", "tvmaze"}, "hit": dict, "year": str, "dedicated": bool, "titles": strings}
CATEGORIES = frozenset(FIELDS) | {"provider", "tv-rule", "choice"}
PRIVATE_CATEGORIES = frozenset("account watch cycle history pending skipped entry cache rate job player auto response pin write-intent flight generation watch-completed watch-sweep watch-finished watch-eof cancel refresh search-request signin-request signin-cancel listen lastfm-account lastfm-queue lastfm-history lastfm-status lastfm-track lastfm-cancel service-status step-progress step-cancel rate-limit mal-account mal-queue mal-id mal-cancel list-undo".split())


def data_path(path):
    path = Path(os.path.expandvars(path)).expanduser()
    if not path.is_absolute() or path.suffix.lower() != ".json":
        raise ValueError("Enter an absolute path to a .json file.")
    return path


def scope_valid(category, scope):
    if not isinstance(scope, str) or len(scope)>8192 or "\0" in scope:
        return False
    if category in GLOBAL_ONLY:
        return scope == "global"
    if category == "tv-rule":
        return scope.startswith("folder:") and len(scope)>7
    if category == "choice":
        return any(scope.startswith(prefix) and len(scope)>len(prefix) for prefix in ("file:", "series:", "title:", "song:"))
    return scope == "global" or any(scope.startswith(prefix) and len(scope)>len(prefix)
                                   for prefix in ("file:", "folder:"))


def supports(rule, value):
    if isinstance(rule, (set, frozenset)):
        return isinstance(value, str) and value in rule
    return isinstance(value, rule) if isinstance(rule, type) else rule(value)


def split_fields(category, value, legacy):
    """Return usable fields and everything else for a later export."""
    active, unused = {}, {}
    rules = PIN_FIELDS if category == "provider" else CHOICE_FIELDS if category == "choice" else FIELDS.get(category, {})
    if legacy and NEW_CATEGORIES.get(category, (0, 0)) > legacy:
        return {}, dict(value)
    for key, item in value.items():
        if category == "appearance" and key in LAYOUTS and isinstance(item, dict):
            valid, extra = split_fields("appearance", {k:v for k,v in item.items() if k not in LAYOUTS}, legacy)
            extra.update((k,v) for k,v in item.items() if k in LAYOUTS)
            if valid:
                active[key] = valid
            if extra:
                unused[key] = extra
        elif category == "tv-rule" and isinstance(item, dict):
            rule = {k:v for k,v in item.items() if k in TV_FIELDS and supports(TV_FIELDS[k],v)}
            hit, extra = split_fields("provider", rule.get("hit", {}), legacy)
            if (rule.keys() >= {"provider", "titles", "hit"} and hit.keys() >= {"id", "name"}
                and key == f"{rule['provider']}:{hit['id']}"):
                active[key] = dict(rule, hit=hit)
                extra_rule = {k:v for k,v in item.items() if k not in rule}
                if extra:
                    extra_rule["hit"] = extra
                if extra_rule:
                    unused[key] = extra_rule
            else:
                unused[key] = item
        elif key in rules and (item is not None or category=="provider") and supports(rules[key], item) and not (
            (legacy and INTRODUCED.get((category, key), (0, 0)) > legacy)
            or (legacy and isinstance(item, str) and NEW_VALUES.get((category, key, item), (0, 0)) > legacy)
            or (legacy and key == "button_slots" and any(
                PROFILE_SITES.get(slot.get(part), (0, 0)) > legacy for slot in item for part in ("site", "fallback")))
            or (legacy == (2, 0) and (category in ("watch-retention", "save-scopes") or
                (category == "panel-theme" and (key == "method" or (key == "strength" and item > 12)))))
        ):
            active[key] = item
        else:
            unused[key] = item
    return active, unused


def overlay(old, new):
    result = dict(old)
    for key, value in new.items():
        result[key] = overlay(result[key], value) if isinstance(result.get(key), dict) and isinstance(value, dict) else value
    return result


def _safe_provider(value):
    for key in ("cover", "link"):
        if value.get(key) and not re.fullmatch(r"https?://[^\s\\\"@]+",value[key]):
            return False
    return True


def export_settings(db, path):
    path = data_path(path)
    records = {}
    categories = sorted(CATEGORIES | {"settings-transfer"})
    placeholders = ",".join("?" for _ in categories)
    for category, scope, raw in db.execute(
        f"SELECT category,scope,value FROM records WHERE category IN ({placeholders}) ORDER BY category,scope",categories
    ):
        if category in CATEGORIES:
            records.setdefault((category, scope), {})["current"] = json.loads(raw)
        elif category == "settings-transfer":
            extra = json.loads(raw)
            key = (extra["category"], extra["scope"])
            records.setdefault(key, {})["extra"] = extra["value"]
    rows = [{"category": category, "scope": scope, "value": overlay(parts.get("extra", {}), parts.get("current", {}))}
            for (category, scope), parts in sorted(records.items())]
    # Releases before v3.0 refuse a file with records they do not know the scope of, so choices are listed apart.
    parts = {"records": [row for row in rows if row["category"] != "choice"], "choices": [row for row in rows if row["category"] == "choice"]}
    payload = (json.dumps({"format": FORMAT, "version": FORMAT_VERSION, **{name: part for name, part in parts.items() if part or name == "records"}},
                          ensure_ascii=False, indent=2, allow_nan=False) + "\n").encode("utf-8")
    if len(payload) > MAX_BYTES:
        raise ValueError("The settings export exceeds 8 MB.")
    try:
        with path.open("xb") as file:
            try:
                file.write(payload)
                file.flush()
            except OSError:
                file.close()
                path.unlink(missing_ok=True)
                raise
    except FileExistsError as exc:
        raise ValueError("That file already exists. Choose a new export path.") from exc
    return len(rows)


def import_settings(db, path, *, legacy=False, target=None):
    """Import into the current release, or into ``target`` (major, minor) when set. ``legacy`` means v2.0.0."""
    legacy = (2, 0) if legacy else target
    with data_path(path).open("rb") as file:
        payload = file.read(MAX_BYTES + 1)
    if len(payload) > MAX_BYTES:
        raise ValueError("The settings file exceeds 8 MB.")
    data = json.loads(payload.decode("utf-8-sig"))
    if (not isinstance(data, dict) or data.get("format") != FORMAT or type(data.get("version")) is not int
        or data["version"] != FORMAT_VERSION
        or not isinstance(data.get("records"), list) or not isinstance(data.get("choices", []), list)):
        raise ValueError("This file is not a supported Rich Presence settings export.")
    keys, rows, ignored = set(), [], []
    for row in data["records"] + data.get("choices", []):
        if not isinstance(row, dict):
            raise ValueError("The export contains an invalid settings record.")
        category, scope, value = (row.get(key) for key in ("category", "scope", "value"))
        if (not isinstance(category, str) or not re.fullmatch(r"[a-z][a-z0-9-]{0,63}", category)
            or category in PRIVATE_CATEGORIES or category == "settings-transfer"
            or not scope_valid(category, scope) or not isinstance(value, dict) or (category,scope) in keys):
            raise ValueError("The export contains duplicate or invalid settings records.")
        keys.add((category,scope))
        active, unused = split_fields(category, value, legacy)
        if category == "provider" and not _safe_provider(active):
            raise ValueError("The export contains an invalid provider link.")
        if category == "tv-rule" and any(not _safe_provider(rule["hit"]) for rule in active.values()):
            raise ValueError("The export contains an invalid TV rule link.")
        if active:
            rows.append((category,scope,active))
        if unused:
            ignored.extend(f"{category}.{key}" for key in unused)
        db.execute("DELETE FROM records WHERE category='settings-transfer' AND scope=?", (json.dumps([category,scope]),))
        if unused:
            db.execute("INSERT INTO records VALUES ('settings-transfer',?,?)",
                       (json.dumps([category,scope]), json.dumps(dict(category=category,scope=scope,value=unused), allow_nan=False)))
    for category, scope, value in rows:
        db.execute("INSERT INTO records VALUES (?,?,?) ON CONFLICT(category,scope) DO UPDATE SET value=excluded.value",
                   (category,scope,json.dumps(value, allow_nan=False)))
    return len(rows), sorted(set(ignored))


def summary(result):
    count, ignored = result
    message = f"Imported {count} settings records."
    if ignored:
        message += " Preserved for a newer version: " + ", ".join(ignored[:12])
        message += f" and {len(ignored)-12} more." if len(ignored)>12 else "."
    return message


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("operation", choices=("export", "import"))
    parser.add_argument("database", type=Path)
    parser.add_argument("file")
    parser.add_argument("--target", default="2.0.0",
                        help="installed version for import, defaults to 2.0.0")
    args = parser.parse_args()
    version = re.fullmatch(r"v?(\d+)\.(\d+)(?:\.(\d+))?", args.target)
    if not version or int(version[1]) < 2:
        parser.error("Specify a target version of 2.0.0 or later.")
    try:
        if not args.database.is_file():
            raise ValueError("Open and close mpv once to initialize its settings database.")
        with sqlite3.connect(args.database, timeout=4) as db:
            if args.operation == "export":
                print(f"Exported {export_settings(db,args.file)} settings records.")
            else:
                db.execute("BEGIN IMMEDIATE")
                print(summary(import_settings(db,args.file,target=(int(version[1]), int(version[2])))))
    except (OSError, sqlite3.Error, ValueError, RecursionError) as exc:
        parser.exit(1, f"{exc}\n")


if __name__ == "__main__":
    main()
