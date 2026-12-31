# SPDX-License-Identifier: AGPL-3.0-or-later
"""MyAnimeList sign-in, list reads and list updates."""
import contextlib
import html
import json
import secrets
import socket
import time
import urllib.error
import urllib.parse
import urllib.request
from http.server import BaseHTTPRequestHandler, HTTPServer

import listsync
import service_status
from account import AccountError, EntryChanged, NoRedirect, RateLimited, SessionExpired, Unavailable

# A public client: MyAnimeList issues no secret for the "other" app type, and sign-in uses PKCE.
CLIENT_ID = "29916c7943c7e6e29d923774fbbf2d39"
PORT = 47654
REDIRECT = f"http://localhost:{PORT}/callback"
AUTHORIZE = "https://myanimelist.net/v1/oauth2/authorize"
TOKEN = "https://myanimelist.net/v1/oauth2/token"
API = "https://api.myanimelist.net/v2"
USER_AGENT = "mpv-rich-presence"
# These are left out of my_list_status unless they are asked for.
LIST_FIELDS = "num_episodes,my_list_status{num_times_rewatched,start_date,finish_date,comments,tags,priority}"
# The helper sets this so its requests share MyAnimeList's wait with the other mpv windows.
shared_limit = None


class MalError(Exception):
    def __init__(self, message, retry=False, retry_after=None):
        super().__init__(message)
        self.retry = retry
        self.retry_after = retry_after


class MalExpired(MalError):
    pass


class MalMissing(MalError):
    pass


def call(method, url, token=None, form=None, opener=None):
    headers = {"Accept": "application/json", "User-Agent": USER_AGENT}
    data = None
    if token:
        headers["Authorization"] = "Bearer " + token
    if form is not None:
        data = urllib.parse.urlencode(form).encode()
        headers["Content-Type"] = "application/x-www-form-urlencoded"
    request = urllib.request.Request(url, data=data, headers=headers, method=method)
    if shared_limit:
        try:
            shared_limit.before()
        except RateLimited as exc:
            raise MalError(str(exc), retry=True, retry_after=exc.retry_after) from None
    try:
        # A redirect would carry the token to another address.
        with (opener or urllib.request.build_opener(NoRedirect).open)(request, timeout=15) as response:
            body = response.read()
            result = json.loads(body) if body.strip() else None
        service_status.record("myanimelist", "OK")
        return result
    except urllib.error.HTTPError as exc:
        service_status.record("myanimelist", *service_status.classify(exc))
        if exc.code == 401:
            raise MalExpired("MyAnimeList sign-in expired. Connect again.") from None
        if exc.code == 404:
            raise MalMissing("MyAnimeList has no such entry.") from None
        # MyAnimeList answers 403 instead of 429 when it thinks there are too many requests.
        if exc.code in (403, 429):
            wait = (exc.headers or {}).get("Retry-After", "")
            wait = int(wait) if wait.isdigit() else 60
            if shared_limit:
                shared_limit.hold(wait)
            raise MalError("MyAnimeList asked to slow down.", retry=True, retry_after=wait) from None
        raise MalError(f"MyAnimeList request failed (HTTP {exc.code}).", retry=exc.code >= 500) from None
    except (OSError, ValueError) as exc:
        service_status.record("myanimelist", *service_status.classify(exc))
        raise MalError("MyAnimeList is offline or timed out.", retry=True) from None


def tokens(fields, opener=None):
    result = call("POST", TOKEN, form=dict(fields, client_id=CLIENT_ID), opener=opener)
    if not isinstance(result, dict) or not isinstance(result.get("access_token"), str) \
            or not isinstance(result.get("refresh_token"), str):
        raise MalError("MyAnimeList returned no sign-in token.")
    lifetime = float(result.get("expires_in") or 3600)
    return {"access": result["access_token"], "refresh": result["refresh_token"],
            "expires": time.time() + lifetime, "lifetime": lifetime}


def refresh_due(saved):
    """Whether half the access token's lifetime is gone.

    MyAnimeList's refresh token lasts a month, so waiting for the last hour would sign out anyone who
    does not open mpv in that hour. Tokens saved by v2.10 carry no lifetime."""
    return saved["expires"] - time.time() <= saved.get("lifetime", 30 * 86400) / 2


def refresh(saved, opener=None):
    try:
        return tokens({"grant_type": "refresh_token", "refresh_token": saved["refresh"]}, opener)
    except MalError as exc:
        if isinstance(exc, MalExpired) or "HTTP 400" in str(exc):
            raise MalExpired("MyAnimeList sign-in expired. Connect again.") from None
        raise


def profile(token, opener=None):
    user = call("GET", API + "/users/@me", token, opener=opener)
    if not isinstance(user, dict) or not isinstance(user.get("name"), str):
        raise MalError("MyAnimeList did not return a profile.")
    return {"id": user.get("id"), "name": user["name"],
            "avatar": user.get("picture") if str(user.get("picture", "")).startswith("https://") else ""}


def sign_in(valid, open_browser, opener=None, timeout=180):
    """Approve access in the browser and receive the code on a loopback port."""
    state = secrets.token_urlsafe(32)
    # MyAnimeList supports only the plain PKCE method, so the verifier is the challenge.
    verifier = secrets.token_urlsafe(64)[:128]
    found = {}

    class Callback(BaseHTTPRequestHandler):
        def log_message(self, *args):
            pass

        def do_GET(self):
            url = urllib.parse.urlsplit(self.path)
            query = urllib.parse.parse_qs(url.query)
            if url.path != "/callback":
                self.send_error(404)
                return
            if query.get("state") != [state]:
                text, ok = "This sign-in link is not the one mpv started. Connect again from mpv.", False
            elif "code" not in query:
                text, ok = "Access was not approved. You can close this tab.", False
                found["error"] = "MyAnimeList access was not approved."
            else:
                found["code"] = query["code"][0]
                text, ok = "MyAnimeList is connected. You can close this tab and return to mpv.", True
            body = (f"<!doctype html><meta charset=utf-8><title>mpv Rich Presence</title>"
                    f"<body style='font:16px system-ui;background:#0b1622;color:#e5edf5;display:grid;"
                    f"place-items:center;min-height:90vh'><p>{html.escape(text)}</p>")
            self.send_response(200 if ok else 400)
            self.send_header("Content-Type", "text/html; charset=utf-8")
            self.send_header("Cache-Control", "no-store")
            self.send_header("Referrer-Policy", "no-referrer")
            self.end_headers()
            self.wfile.write(body.encode())

    class Server(HTTPServer):
        address_family = socket.AF_INET
        # Linux holds a port for a minute after its last answer. Reusing it then never lets two programs listen at once.
        allow_reuse_address = not hasattr(socket, "SO_EXCLUSIVEADDRUSE")

        def server_bind(self):
            # Windows lets two programs share a port otherwise, and either could get the answer.
            if hasattr(socket, "SO_EXCLUSIVEADDRUSE"):
                self.socket.setsockopt(socket.SOL_SOCKET, socket.SO_EXCLUSIVEADDRUSE, 1)
            super().server_bind()

    try:
        server = Server(("127.0.0.1", PORT), Callback)
    except OSError:
        raise MalError(f"Port {PORT} is in use. Close other sign-ins and try again.") from None
    with server:
        server.timeout = 0.5
        query = urllib.parse.urlencode(dict(response_type="code", client_id=CLIENT_ID, state=state,
                                            redirect_uri=REDIRECT, code_challenge=verifier,
                                            code_challenge_method="plain"))
        if not open_browser(AUTHORIZE + "?" + query):
            raise MalError("Could not open your browser.")
        deadline = time.monotonic() + timeout
        while not found and time.monotonic() < deadline:
            valid()
            server.handle_request()
    if found.get("error"):
        raise MalError(found["error"])
    if "code" not in found:
        raise MalError("MyAnimeList sign-in timed out. Connect again.")
    return tokens({"grant_type": "authorization_code", "code": found["code"],
                   "redirect_uri": REDIRECT, "code_verifier": verifier}, opener)


def read_anime(token, mal_id, opener=None):
    """The viewer's list status, empty when the anime is not on the list, and MyAnimeList's episode count."""
    result = call("GET", f"{API}/anime/{int(mal_id)}?fields={LIST_FIELDS}", token, opener=opener)
    if not isinstance(result, dict):
        raise MalError("MyAnimeList returned an incomplete entry.")
    status = result.get("my_list_status")
    status = dict(status) if isinstance(status, dict) else {}
    # MyAnimeList takes notes and tags as plain text but answers with them HTML-encoded.
    if status.get("comments"):
        status["comments"] = html.unescape(status["comments"])
    if status.get("tags"):
        status["tags"] = [html.unescape(tag) for tag in status["tags"]]
    return status, result.get("num_episodes") or 0


# What tells whether an entry is still as this plugin left it. MyAnimeList may shorten notes and reorder tags.
COMPARED = ("status", "is_rewatching", "num_watched_episodes", "score", "num_times_rewatched")


def current_form(remote):
    """An entry as the form values that would restore it."""
    return dict(status=remote.get("status"), is_rewatching="true" if remote.get("is_rewatching") else "false",
                num_watched_episodes=remote.get("num_episodes_watched") or 0, score=remote.get("score") or 0,
                num_times_rewatched=remote.get("num_times_rewatched") or 0, start_date=remote.get("start_date") or "",
                finish_date=remote.get("finish_date") or "", comments=remote.get("comments") or "",
                priority=remote.get("priority") or 0, tags=", ".join(remote.get("tags") or []))


def read_library(token, opener=None):
    items, limit = [], 1000
    for page in range(20):
        result = call("GET", f"{API}/users/@me/animelist?fields=list_status,num_episodes,alternative_titles"
                      f"&nsfw=true&limit={limit}&offset={page * limit}", token, opener=opener)
        rows = result.get("data") if isinstance(result, dict) else None
        if not isinstance(rows, list):
            raise MalError("MyAnimeList returned an incomplete list.")
        for row in rows:
            anime = row["node"]
            entry = listsync.entry_from_mal(row.get("list_status"), None, None, anime["id"])
            other = anime.get("alternative_titles") or {}
            names = [anime["title"], other.get("en"), other.get("ja"), *(other.get("synonyms") or [])]
            items.append(dict(
                key=anime["id"], title=anime["title"], names=" ".join(name for name in names if name),
                progress=entry["progress"], total=anime.get("num_episodes") or 0, status=entry["status"],
                raw=listsync.raw_score((row.get("list_status") or {}).get("score")), updatedAt=entry["updatedAt"],
                cover=(anime.get("main_picture") or {}).get("medium")))
        if not (result.get("paging") or {}).get("next"):
            break
    return items


def plan(status, progress, remote, today=None, dates=False, total=0, repeat=None):
    """Fields to send so MyAnimeList matches an AniList entry, or None when it already does.

    MyAnimeList progress only goes down when a rewatch starts, and dates already there are kept."""
    if status not in listsync.STATUS:
        return None
    mal_status, rewatching = listsync.STATUS[status]
    have = remote.get("num_episodes_watched") or 0
    # The two sites can count a season differently, so each keeps to its own episode count.
    progress = listsync.episodes(progress, total, status == "COMPLETED")
    fields = {}
    if rewatching:
        if not remote.get("is_rewatching"):
            fields.update(is_rewatching="true", num_watched_episodes=progress)
            if remote.get("status") != "completed":
                fields["status"] = "completed"
        elif progress > have:
            fields["num_watched_episodes"] = progress
    elif remote.get("is_rewatching"):
        # A rewatch on MyAnimeList ends when AniList completes the entry again.
        if progress > have:
            fields["num_watched_episodes"] = progress
        if status == "COMPLETED":
            fields.update(status="completed", is_rewatching="false")
    else:
        if have > progress:
            # MyAnimeList is further along. Leave it rather than lowering it.
            return None
        if progress > have:
            fields["num_watched_episodes"] = progress
        if remote.get("status") != mal_status:
            fields["status"] = mal_status
    if status == "COMPLETED" and repeat and repeat > (remote.get("num_times_rewatched") or 0):
        fields["num_times_rewatched"] = repeat
    if dates and today:
        if progress >= 1 and not remote.get("start_date"):
            fields["start_date"] = today.isoformat()
        if status == "COMPLETED" and not remote.get("finish_date"):
            fields["finish_date"] = today.isoformat()
    return fields or None


def update(token, mal_id, fields, opener=None):
    result = call("PATCH", f"{API}/anime/{int(mal_id)}/my_list_status", token, form=fields, opener=opener)
    if not isinstance(result, dict):
        raise MalError("MyAnimeList did not confirm the update.")
    return result


def remove(token, mal_id, opener=None):
    try:
        call("DELETE", f"{API}/anime/{int(mal_id)}/my_list_status", token, opener=opener)
    except MalMissing:
        pass  # Already gone, for example when an earlier answer was lost.


@contextlib.contextmanager
def account_errors():
    """MyAnimeList failures as the errors the tracking code already handles for AniList."""
    try:
        yield
    except MalExpired:
        raise SessionExpired("MyAnimeList sign-in expired. Select Reconnect MyAnimeList.") from None
    except MalError as exc:
        if exc.retry_after:
            raise RateLimited(exc.retry_after, "MyAnimeList") from None
        raise (Unavailable if exc.retry else AccountError)(str(exc)) from None


class Site:
    """MyAnimeList behind the calls that tracking makes for AniList. lookup finds the MyAnimeList id."""

    name = "MyAnimeList"

    def __init__(self, lookup):
        self.lookup = lookup
        self.totals = {}

    def anime(self, token, media):
        mal_id = self.lookup(media)
        if not mal_id:
            raise AccountError("This anime is not on MyAnimeList.")
        with account_errors():
            remote, self.totals[media] = read_anime(token, mal_id)
        return mal_id, remote

    def read_entry(self, token, viewer, media):
        mal_id, remote = self.anime(token, media)
        return listsync.entry_from_mal(remote, viewer, media, mal_id)

    def check(self, token, base):
        fresh = self.read_entry(token, base["viewer"], base["media"])
        if any(fresh[key] != base.get(key) for key in fresh):
            raise EntryChanged(fresh, self.name)
        return fresh

    def final_status(self, status, base, target, total):
        """MyAnimeList does not complete an entry by itself when the last episode is recorded."""
        current = status or base.get("status") or "CURRENT"
        return "COMPLETED" if total and target >= total and current == "CURRENT" else status

    def save_progress(self, token, base, target, total, valid, status=None, repeat_count=None,
                      before_send=lambda: None):
        if type(target) is not int or target < 0 or (total and target > total):
            raise AccountError("Progress is out of range.")
        if status is not None and status not in listsync.STATUS:
            raise AccountError("Unknown list status.")
        if repeat_count is not None and (type(repeat_count) is not int or not 0 <= repeat_count <= 1000):
            raise AccountError("Rewatch count is out of range.")
        fresh = self.check(token, base)
        valid()
        if not fresh["id"] and status is None:
            status = "CURRENT"
        wanted = dict(progress=listsync.episodes(target, self.totals[base["media"]], status == "COMPLETED"))
        if status is not None:
            wanted["status"] = status
        if repeat_count is not None:
            wanted["repeat"] = repeat_count
        if fresh["id"] and all(fresh[key] == value for key, value in wanted.items()):
            return fresh
        before_send()
        try:
            with account_errors():
                update(token, self.lookup(base["media"]), listsync.mal_form(wanted, self.totals[base["media"]]))
        except (SessionExpired, RateLimited):
            raise
        except AccountError:
            pass  # The answer may have been lost after it was saved. The read below settles it.
        entry = self.read_entry(token, base["viewer"], base["media"])
        if not entry["id"] or any(entry[key] != value for key, value in wanted.items()):
            raise AccountError("Update unconfirmed. Refresh before trying again.")
        return entry

    def read_extras(self, token, entry):
        return self.read_details(token, entry)

    def save_extras(self, token, entry, started=None, completed=None, score=None):
        fields = {name: value for name, value in (("startedAt", started), ("completedAt", completed), ("raw", score))
                  if value is not None}
        with account_errors():
            update(token, self.lookup(entry["media"]), listsync.mal_form(fields))

    def read_details(self, token, entry):
        _, remote = self.anime(token, entry["media"])
        return dict(listsync.details_from_mal(remote), score_format="POINT_10")

    def save_entry(self, token, base, fields, valid):
        fresh = self.check(token, base)
        if not fresh["id"] and "status" not in fields:
            raise AccountError("Choose a status to add this anime to your list.")
        valid()
        form = listsync.mal_form(fields, self.totals[base["media"]])
        if form:
            with account_errors():
                update(token, self.lookup(base["media"]), form)
        mal_id, remote = self.anime(token, base["media"])
        return (listsync.entry_from_mal(remote, base["viewer"], base["media"], mal_id),
                dict(listsync.details_from_mal(remote), score_format="POINT_10"))

    def read_library(self, token, viewer):
        with account_errors():
            return read_library(token)

    def delete_entry(self, token, base, valid):
        if not self.check(token, base)["id"]:
            return
        valid()
        with account_errors():
            remove(token, self.lookup(base["media"]))
