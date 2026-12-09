# SPDX-License-Identifier: AGPL-3.0-or-later
"""MyAnimeList sign-in and list updates, following what AniList records."""
import html
import json
import secrets
import socket
import time
import urllib.error
import urllib.parse
import urllib.request
from http.server import BaseHTTPRequestHandler, HTTPServer

import service_status

# A public client: MyAnimeList issues no secret for the "other" app type, and sign-in uses PKCE.
CLIENT_ID = "29916c7943c7e6e29d923774fbbf2d39"
PORT = 47654
REDIRECT = f"http://localhost:{PORT}/callback"
AUTHORIZE = "https://myanimelist.net/v1/oauth2/authorize"
TOKEN = "https://myanimelist.net/v1/oauth2/token"
API = "https://api.myanimelist.net/v2"
USER_AGENT = "mpv-rich-presence"
# AniList list statuses in MyAnimeList's words. A rewatch stays "completed" with is_rewatching set.
STATUS = {"CURRENT": "watching", "COMPLETED": "completed", "PAUSED": "on_hold",
          "DROPPED": "dropped", "PLANNING": "plan_to_watch"}


class MalError(Exception):
    def __init__(self, message, retry=False):
        super().__init__(message)
        self.retry = retry


class MalExpired(MalError):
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
    try:
        with (opener or urllib.request.urlopen)(request, timeout=15) as response:
            result = json.load(response)
        service_status.record("myanimelist", "OK")
        return result
    except urllib.error.HTTPError as exc:
        service_status.record("myanimelist", *service_status.classify(exc))
        if exc.code == 401:
            raise MalExpired("MyAnimeList sign-in expired. Connect again.") from None
        raise MalError(f"MyAnimeList request failed (HTTP {exc.code}).",
                       retry=exc.code == 429 or exc.code >= 500) from None
    except (OSError, ValueError) as exc:
        service_status.record("myanimelist", *service_status.classify(exc))
        raise MalError("MyAnimeList is offline or timed out.", retry=True) from None


def tokens(fields, opener=None):
    result = call("POST", TOKEN, form=dict(fields, client_id=CLIENT_ID), opener=opener)
    if not isinstance(result, dict) or not isinstance(result.get("access_token"), str) \
            or not isinstance(result.get("refresh_token"), str):
        raise MalError("MyAnimeList returned no sign-in token.")
    return {"access": result["access_token"], "refresh": result["refresh_token"],
            "expires": time.time() + float(result.get("expires_in") or 3600)}


def refresh(saved, opener=None):
    """New tokens when the access token is close to expiring. MyAnimeList's last about a month."""
    if saved["expires"] - time.time() > 3600:
        return None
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


def read_status(token, mal_id, opener=None):
    """The viewer's list status for an anime, or an empty dict when it is not on the list."""
    result = call("GET", f"{API}/anime/{int(mal_id)}?fields=my_list_status", token, opener=opener)
    status = result.get("my_list_status") if isinstance(result, dict) else None
    return status if isinstance(status, dict) else {}


def plan(status, progress, remote, today=None, dates=False):
    """Fields to send so MyAnimeList matches an AniList entry, or None when it already does.

    MyAnimeList progress only goes down when a rewatch starts, and dates already there are kept."""
    if status not in STATUS and status != "REPEATING":
        return None
    have = remote.get("num_episodes_watched") or 0
    rewatching = status == "REPEATING"
    fields = {}
    if rewatching:
        if not remote.get("is_rewatching"):
            fields.update(is_rewatching="true", num_watched_episodes=progress)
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
        if remote.get("status") != STATUS[status]:
            fields["status"] = STATUS[status]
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
