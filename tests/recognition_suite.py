# SPDX-License-Identifier: AGPL-3.0-or-later
"""Replay Automatic recognition against controlled provider data."""
import argparse
from collections import Counter
import csv
import json
from pathlib import Path
import subprocess
import sys


def anime(ident, title, episodes, *, aliases=(), sequel=None, **fields):
    edges = [] if sequel is None else [
        {"relationType": "SEQUEL", "node": {"id": sequel, "type": "ANIME", "format": "TV"}}
    ]
    return dict(id=ident, title={"romaji": title}, synonyms=list(aliases), episodes=episodes,
                format=(kind := fields.pop("format", "TV")), duration=fields.pop("duration", 90 if kind == "MOVIE" else 24),
                startDate={"year": fields.pop("year", None)}, relations={"edges": edges}, **fields)


def case(name, expected=None, *, page=(), entries=(), video=True, duration=1440, hits=None, **fields):
    return dict(filename=name, expected=expected, default_page=list(page), pages={},
                by_id={str(row["id"]): row for row in entries}, video=video,
                duration=duration, hits=hits or {}, **fields)


def fixture_cases():
    clover = anime(97940, "Black Clover", 170, sequel=195604)
    clover2 = anime(195604, "Black Clover 2nd Season", None)
    cases = []
    same_title = [anime(90001, "Identical Fixture", 12), anime(90002, "Identical Fixture", 12)]
    for rows in (same_title, list(reversed(same_title))):
        cases.append(case("[Group] Identical Fixture - 03 (1080p).mkv", ("local", "", ""),
                          page=rows, watch=False))
    cases.append(case("[Group] Identical Fixture - 03 (1080p).mkv", ("anilist", 90001, 3),
                      page=[same_title[0], same_title[0]], watch=True))
    for episode in (1, 169, 170, 171, 172, 174, 180, 200):
        second = episode > 170
        cases.append(case(
            f"[SubsPlease] Black Clover - {episode:03d} (1080p).mkv",
            ("anilist", 195604 if second else 97940, episode - 170 if second else episode),
            page=[clover, clover2], entries=[clover2], watch=True,
        ))
    cases.extend([
        case("[Judas] Black Clover - S02E02 (053).mkv", ("anilist", 97940, 53),
             page=[clover2, clover], entries=[clover2], watch=True),
        case("[Judas] Black Clover - OP 01 - Haruka Mirai.mkv", ("local", "", ""),
             page=[clover], duration=90),
        case("[SubsPlease] Black Clover - 174.5 (1080p).mkv", ("anilist", 195604, 174.5),
             page=[clover], entries=[clover2], watch=False, label="174.5"),
        case("[SubsPlease] Black Clover - 174-175 (1080p).mkv", ("anilist", 195604, 4),
             page=[clover], entries=[clover2], watch=False),
        case("[SubsPlease] Black Clover - 172 (1080p).mkv", ("anilist", 97940, 172),
             page=[clover], watch=False),
        case("[SubsPlease] Black Clover S2 - 02 (1080p).mkv", ("anilist", 195604, 2),
             page=[clover2, clover], watch=True),
    ])
    first = anime(1, "Fixture Show", 12, sequel=2)
    second = anime(2, "Fixture Show II", 10, sequel=3)
    third = anime(3, "Fixture Show III", 5)
    for episode, ident, number in ((12, 1, 12), (13, 2, 1), (22, 2, 10), (23, 3, 1), (27, 3, 5), (28, 3, 28)):
        cases.append(case(f"[Group] Fixture Show - {episode}v2 (720p).mkv",
                          ("anilist", ident, number), page=[third, second, first],
                          entries=[second, third], watch=episode <= 27))
    first_cour = anime(101, "Another Series", 24, sequel=102)
    second_cour = anime(102, "Another Series Part 2", 12, sequel=103)
    final_cour = anime(103, "Another Series Part 3", 12)
    second_cour["relations"]["edges"].append(
        {"relationType": "PREQUEL", "node": {"id": 101, "type": "ANIME", "format": "TV"}}
    )
    cases.extend([
        case("[Group] Another Series (Part 2) - 25 (1080p).mkv", ("anilist", 102, 1),
             page=[final_cour, second_cour, first_cour], entries=[first_cour, final_cour], watch=True),
        case("[Group] Another Series (Part 2) - 09 (1080p).mkv", ("anilist", 102, 9),
             page=[final_cour, second_cour, first_cour], entries=[first_cour, final_cour], watch=True),
        case("[Group] Another Series (Part 2) - 36 (1080p).mkv", ("anilist", 102, 12),
             page=[final_cour, second_cour, first_cour], entries=[first_cour, final_cour], watch=True),
        case("Bakugan_ Mechtanium Surge Episode 44 (1-2).mp4", ("anilist", 10330, 44),
             page=[anime(10330, "Bakugan Battle Brawlers: Mechtanium Surge", 46, aliases=["Bakugan: Mechtanium Surge"])], watch=True),
        case("[Group] Fixture Show - 13 (OVA) - After the Finale [1080p].mkv",
             ("anilist", 104, 1), page=[first, anime(104, "Fixture Show: After the Finale", 1,
                                                       format="SPECIAL")], watch=True),
        case("Fixture Show S17E02.mkv", ("anilist", 105, 2), folder="Fixture Show Named Arc",
             page=[first, anime(105, "Fixture Show: Named Arc", 13, aliases=["Fixture Show Named Arc"])],
             watch=True),
        case("Fixture.Show.S17E02.The.Episode.Subtitle.1080p.mkv", ("anilist", 105, 2),
             folder="Fixture Show Named Arc",
             page=[first, anime(105, "Fixture Show: Named Arc", 13, aliases=["Fixture Show Named Arc"])],
             watch=True),
        case("Fixture Show S02E02 (014).mkv", ("anilist", 2, 2), page=[first, second],
             entries=[second], watch=True),
        case("03.mkv", ("anilist", 1, 3), page=[first], folder="Fixture Show", watch=True),
        case("S02E04.mkv", ("tmdb-tv", "Example Show", "S02E04"), folder="Example Show",
             hits={"tmdb-tv": [dict(id=1, name="Example Show", kind="tv", numbering="S02E04")]}),
        case("02.mkv", ("tmdb-tv", "Example Show", "S01E02"), folder="Example Show Season 1",
             hits={"tmdb-tv": [dict(id=1, name="Example Show", kind="tv", numbering="S01E02")]}),
        case("movie.mkv", ("tmdb-movie", "Example Film", ""), folder="Example Film (2024)",
             duration=6500, hits={"tmdb-movie": [dict(id=1, name="Example Film", kind="movie", year="2024")]}),
        case("movie.mkv", ("tmdb-movie", "Example Film", ""), folder="Example Film",
             duration=6500, hits={"tmdb-movie": [dict(id=1, name="Example Film", kind="movie", year="2024")]}),
        # Two films of one name: the best guess is shown and the user is asked.
        case("movie.mkv", ("tmdb-movie", "Example Film", ""), folder="Example Film", duration=6500, doubt=1,
             hits={"tmdb-movie": [dict(id=1, name="Example Film", kind="movie", year="2024"),
                                  dict(id=2, name="Example Film", kind="movie", year="1994")]}),
        case("movie.mkv", ("anilist", 106, ""), folder="Example Anime Film (2024)",
             duration=6500, page=[anime(106, "Example Anime Film", 1, format="MOVIE", year=2024, duration=108)], watch=True),
        # A film has no episode number. It counts when picked by hand or when the name fits one film.
        case("[Group] Fixture Show Final Battle [BD 1080p].mkv", ("anilist", 107, ""), duration=5000,
             entries=[anime(107, "Fixture Show: Final Bat Tle", 1, format="MOVIE", year=2024)],
             correction={"id": 107}, watch=True),
        case("[Group] Fixture Show Movie 2 [BD 1080p].mkv", ("anilist", 107, ""), duration=5000,
             entries=[anime(107, "Fixture Show: Final Battle", 1, format="MOVIE", sequel=108),
                      anime(108, "Fixture Show: Next Battle", 1, format="MOVIE")],
             correction={"id": 107}, watch=True),
        case("[Group] Fixture Show Final Battle [BD 1080p].mkv", ("anilist", 107, ""), duration=5000,
             page=[anime(107, "Fixture Show: Final Battle", 1, format="MOVIE", year=2024)], watch=True),
        case("[Group] Fixture Show Final [BD 1080p].mkv", ("anilist", 107, ""), duration=5000,
             page=[anime(107, "Fixture Show: Final Battle", 1, format="MOVIE", year=2024)], watch=False),
        # Two unrelated films of one name: nothing is guessed, and the user is asked.
        case("[Group] Fixture Show Final Battle [BD 1080p].mkv", ("local", "", ""), duration=5000,
             doubt=1, review="Several titles fit this name",
             page=[anime(107, "Fixture Show: Final Battle", 1, format="MOVIE", year=2024),
                   anime(109, "Fixture Show Final Battle", 1, format="MOVIE", year=1999)], watch=False),
        case("movie.mkv", ("local", "", ""), folder="Example Film (2024)", duration=75),
        case("movie.mkv", ("local", "", ""), folder="Movies", duration=6500),
        case("04.mkv", ("local", "", ""), folder="Season 2"),
        case("Screen Recording 2026-11-12.mp4", ("local", "", ""), folder="Example Film (2024)", duration=80),
        case("Fixture Show - 04.mkv", ("anilist", 1, 4), page=[first],
             folder="Unrelated Film (2024)", watch=True),
        case("movie.mkv", ("tmdb-movie", "Actual Film", ""), folder="Unrelated Film (2024)",
             duration=6500, tags={"title": "Actual Film (2020)"},
             hits={"tmdb-movie": [dict(id=1, name="Actual Film", kind="movie", year="2020")]}),
    ])
    cases.extend([
        case("[SubsPlease] Youjo Senki S2 - 08 (1080p).mkv", ("anilist", 135865, 8),
             page=[anime(21613, "Youjo Senki", 12), anime(135865, "Youjo Senki II", 12)], watch=True),
        case("Loki.S02E04.Heart.of.the.TVA.1080p.mkv", ("tmdb-tv", "Loki", "S02E04"),
             page=[anime(335, "Matantei Loki RAGNAROK", 26)], duration=2891,
             hits={"tmdb-tv": [dict(id=84958, name="Loki", kind="tv", genre="Drama",
                                    numbering="S02E04", episode_title="Heart of the TVA")]}),
        case("Arcane S02E04 Paint the Town Blue 1080p.mkv", ("tmdb-tv", "Arcane", "S02E04"),
             page=[anime(217391, "1999! Shenmi Xue Duice Bu", 12,
                         aliases=["1999! Arcane Incident Department"], duration=6, format="ONA")],
             duration=2346, hits={"tmdb-tv": [dict(id=94605, name="Arcane", kind="tv",
                                                  genre="Animation", numbering="S02E04")]}),
        case("Arcane S02E04 Paint the Town Blue 1080p.mkv", ("tvmaze", "Arcane: League of Legends", "S02E04"),
             page=[anime(217391, "1999! Shenmi Xue Duice Bu", 12,
                         aliases=["1999! Arcane Incident Department"], duration=6, format="ONA")],
             duration=2346, hits={"tvmaze": [dict(id=1, name="Arcane: League of Legends", kind="tv",
                                                 show_type="Animation", numbering="S02E04",
                                                 episode_title="Paint the Town Blue")]}),
        case("Screen Recording 2026-11-12.mp4", ("local", "", ""), duration=50,
             page=[anime(50, "Screen Recording", 1)]),
        case("Interstellar (2014) (2160p x265 10bit HDR Tigole).mkv", ("tmdb-movie", "Interstellar", ""),
             page=[anime(199, "Xingji Yi You", 12, aliases=["Interstellar Journey"], year=2022)],
             duration=10144, hits={"tmdb-movie": [dict(id=157336, name="Interstellar", year="2014",
                                                       kind="movie", genre="Adventure, Science Fiction")]}),
        case("Severance.S01E02.mkv", ("unavailable", "", ""), anime_offline=True),
        case("Daredevil.2003.Director.s.Cut.1080p.mkv", ("tmdb-movie", "Daredevil", ""),
             duration=7200, hits={"tmdb-movie": [dict(id=9480, name="Daredevil", year="2003", kind="movie")]}),
        case("Artist - Song.flac", ("musicbrainz", "Song", ""), video=False, duration=191,
             tags={"title": "Song", "artist": "Artist", "album": "Record"},
             hits={"musicbrainz": [dict(id="song", name="Song", artist="Artist", album="Record", duration_ms=191000)]}),
        case("Artist - Untagged.flac", ("acoustid", "Untagged", ""), video=False, duration=191,
             hits={"acoustid": [dict(id="track", name="Untagged", artist="Artist", score=0.99)]}),
    ])
    return cases


def outcome(native):
    if native["provider"] == "anilist":
        return "anilist", native["id"], native["episode"]
    return native["provider"], native["name"], native["numbering"]


def run(command, cases, output=None):
    payload = "".join(json.dumps(test, ensure_ascii=True) + "\n" for test in cases)
    process = subprocess.run(command, input=payload, encoding="utf-8", check=True,
                             capture_output=True, timeout=120)
    responses = [json.loads(line) for line in process.stdout.splitlines()]
    if len(responses) != len(cases):
        raise RuntimeError(f"Native runner returned {len(responses)} of {len(cases)} cases")
    counts = Counter()
    results = []
    for test, native in zip(cases, responses):
        expected, error = test["expected"], native.get("error")
        actual = () if error else outcome(native)
        if error:
            verdict = "error"
        elif expected is None:
            verdict = "unverified"
        elif tuple(str(part) for part in expected) != tuple(str(part) for part in actual) or any(
                test[field] != native[field] for field in ("watch", "review", "label", "progress", "doubt") if field in test):
            verdict = "fail"
        else:
            verdict = "pass"
        counts[verdict] += 1
        row = dict(file=test.get("path", test["filename"]), category=test.get("category", "Public fixture"),
                   verdict=verdict, expected=expected, actual=actual, evidence=test.get("evidence", ""),
                   **{field: native.get(field) for field in ("watch", "label", "review", "why", "doubt")}, error=error)
        results.append(row)
        if verdict in ("fail", "error") and output is None:
            print(json.dumps(row, ensure_ascii=True), file=sys.stderr)
    if output is not None:
        output.parent.mkdir(parents=True, exist_ok=True)
        with output.open("w", encoding="utf-8-sig", newline="") as file:
            writer = csv.DictWriter(file, fieldnames=results[0].keys())
            writer.writeheader()
            for row in results:
                writer.writerow({key: "'" + value if isinstance(value, str) and value.startswith(("=", "+", "-", "@"))
                                 else value for key, value in row.items()})
    print(f"{len(cases)} cases, " + ", ".join(f"{count} {label}" for label, count in sorted(counts.items())))
    return 1 if counts["error"] or (counts["fail"] and output is None) else 0


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("native_runner", type=Path)
    parser.add_argument("titles", type=Path, nargs="?", help="The title database that ships with the plugin")
    parser.add_argument("--cases", type=Path, help="Private JSONL cases with provider fixtures")
    parser.add_argument("--output", type=Path, help="Write per-case CSV and report mismatches without stopping")
    args = parser.parse_args()
    cases = fixture_cases() if args.cases is None else [
        json.loads(line) for line in args.cases.read_text(encoding="utf-8").splitlines()
    ]
    if not cases:
        parser.error("No cases to replay")
    command = [args.native_runner.resolve()] + ([args.titles.resolve()] if args.titles else [])
    return run(command, cases, args.output)


if __name__ == "__main__":
    sys.exit(main())
