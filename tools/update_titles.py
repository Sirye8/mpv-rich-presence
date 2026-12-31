# SPDX-License-Identifier: AGPL-3.0-or-later
"""Refreshes the title lists in data/ from Wikidata: python tools/update_titles.py [anime|films|shows ...]

The build turns them into titles.sqlite3. Run the recognition tests afterwards: a new title can change what a
short or misspelled name means. data/words.txt is kept by hand.
"""
import collections
import json
import pathlib
import sys
import time
import unicodedata
import urllib.error
import urllib.parse
import urllib.request

DATA = pathlib.Path(__file__).resolve().parent.parent / "data"
SERVICE = "https://qlever.dev/api/wikidata?"
PREFIXES = """PREFIX wdt: <http://www.wikidata.org/prop/direct/> PREFIX rdfs: <http://www.w3.org/2000/01/rdf-schema#>
PREFIX skos: <http://www.w3.org/2004/02/skos/core#> PREFIX wikibase: <http://wikiba.se/ontology#> """
# The TMDB id property, and on how many Wikipedias a title has to be to be listed.
KNOWN = {"films": ("P4947", 10), "shows": ("P4983", 5)}


def ask(query):
    request = urllib.request.Request(SERVICE + urllib.parse.urlencode({"query": PREFIXES + query}),
        headers={"Accept": "application/sparql-results+json", "User-Agent": "title-list-builder/1.0"})
    for _ in range(5):
        time.sleep(5)
        try:
            with urllib.request.urlopen(request, timeout=100) as reply:
                return [{key: item["value"] for key, item in row.items()} for row in json.load(reply)["results"]["bindings"]]
        except urllib.error.HTTPError as error:
            if error.code != 429:
                raise
            wait = int(error.headers.get("Retry-After") or 600) + 60
            print(f"The service asks to wait {wait} seconds.", flush=True)
            time.sleep(wait)
    raise SystemExit("The service kept refusing. Try again later.")


def letters(name):
    """What two spellings of one name share."""
    plain = unicodedata.normalize("NFKD", name.replace("&", "and")).casefold()
    return "".join(c for c in plain if c.isalnum())


def latin(name, share):
    return sum(c.isascii() for c in name) >= share * len(name)


def anime():
    """[AniList id, names...], ordered by id."""
    names = collections.defaultdict(dict)
    for query in ('?x rdfs:label ?l . FILTER(lang(?l) IN ("en","ja-latn","mul","fr","es","de","it","pt"))',
                  '?x skos:altLabel ?l . FILTER(lang(?l) IN ("en","ja-latn","mul"))', "?x wdt:P2125 ?l"):
        for row in ask(f"SELECT ?a ?l WHERE {{ ?x wdt:P8729 ?a . {query} }}"):
            name, key = row["l"], letters(row["l"])
            if row["a"].isdigit() and key and len(key) <= 90 and latin(name, .9):
                names[int(row["a"])].setdefault(key, name)
    return [[number, *found.values()] for number, found in sorted(names.items())]


def known(rows, others, least):
    """[name, other names...], best known first. Rows are (id, how many Wikipedias, name)."""
    main, rank, more = {}, {}, collections.defaultdict(list)
    for number, pages, name in rows:
        main.setdefault(number, name)
        rank[number] = max(rank.get(number, 0), pages)
    for number, _, name in others:
        more[number].append(name)
    out = []
    for number in sorted(main, key=lambda number: -rank[number]):
        if rank[number] < least:
            continue
        seen, names = {letters(main[number])}, [main[number]]
        for name in more[number]:
            key = letters(name)
            if len(key) >= 4 and len(name) <= 70 and key not in seen and latin(name, .8):
                seen.add(key)
                names.append(name)
        out.append(names)
    return out


def films_or_shows(kind):
    number, least = KNOWN[kind]
    def rows(label, language):
        return [(row["a"], int(row["n"]), row["l"]) for row in ask(
            f"SELECT ?a ?n ?l WHERE {{ ?x wdt:{number} ?a . ?x wikibase:sitelinks ?n . ?x {label} ?l . "
            f'FILTER(?n>={least}) FILTER(lang(?l)="{language}") }}')]
    return known(rows("rdfs:label", "en") + rows("rdfs:label", "mul"), rows("skos:altLabel", "en"), least)


def main(kinds):
    for kind in kinds or ("anime", "films", "shows"):
        if kind != "anime" and kind not in KNOWN:
            raise SystemExit(f"Unknown list: {kind}")
        path = DATA / f"{kind}.json"
        before = len(json.loads(path.read_text(encoding="utf-8")))
        found = anime() if kind == "anime" else films_or_shows(kind)
        # Half an answer must not replace a whole list.
        if len(found) < before * .95:
            raise SystemExit(f"{kind}: only {len(found)} titles came back, {before} are listed. Nothing was changed.")
        path.write_text(json.dumps(found, ensure_ascii=False, separators=(",", ":")), encoding="utf-8")
        print(f"{kind}: {before} -> {len(found)} titles", flush=True)


if __name__ == "__main__":
    main(sys.argv[1:])
