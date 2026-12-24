# SPDX-License-Identifier: AGPL-3.0-or-later
"""Browsing the whole list, opening any anime from it, and undoing the last list change."""
import json
import secrets
import time

from account import AccountError, EntryChanged, graphql
import listsync
import mal

PAGE = 40
FRESH = 600  # seconds before the list is read again when its page opens
ENTRY = ("progress", "status", "repeat")
DETAILS = ("raw", "startedAt", "completedAt", "notes", "private", "hiddenFromStatusLists", "favourite", "priority", "tags")
SHOWN = ("entry", "details", "other", "differences", "read_state", "offline")


class ListTools:
    """The part of the worker that handles anime other than the one that is playing."""

    library = None

    def subject(self, job):
        """The account, and the anime a job is about: the one playing, or the one opened from My list."""
        if not job.get("pick"):
            return self.context(job, True)
        account, player = self.context(job)
        picked = self.get("response", self.window).get("picked") or {}
        if not account.get("id") or picked.get("media") != job["pick"]:
            raise AccountError("Open this anime from My list again.")
        return account, dict(media=picked["media"], title=picked["title"], total=picked["total"], picked=True,
                             session=player.get("session", 0), tracking={}, episode="")

    def show(self, p, **fields):
        """Reply with an entry, on the page of the anime it belongs to."""
        if fields.get("entry"):
            self.update_library(fields["entry"], fields.get("details"))
        if p.get("picked"):
            fields.pop("proposal", None)
            mine = {name: fields.pop(name) for name in SHOWN if name in fields}
            fields["picked"] = dict(self.get("response", self.window).get("picked") or {}, **mine)
            player = self.get("player", self.window)
            if player.get("media") == p["media"] and player.get("allowed"):
                fields.update(mine)
        self.reply(**fields)

    # My list

    def list_read(self, job):
        account, _ = self.context(job)
        if not account.get("id"):
            raise AccountError("Connect an account first.")
        try:
            library = self.load_library(account, job.get("refresh"))
        except AccountError as exc:
            self.reply(library={"error": str(exc)})
            raise
        library["view"] = {name: job.get(name) for name in ("status", "query", "sort", "page")}
        library["found"] = self.library_order(library)
        self.reply(library=self.library_page(account))

    def load_library(self, account, refresh=False):
        library = self.library
        if (refresh or not library or library["generation"] != account["generation"]
                or time.time() - library["time"] > FRESH):
            items = self.site(account).read_library(self.credential(account), account["id"])
            library = self.library = dict(generation=account["generation"], viewer=account["id"], time=time.time(),
                                          view=None, found=[], items={item["key"]: item for item in items})
        return library

    @staticmethod
    def library_order(library):
        """Which anime the view shows, and in what order. It is worked out once per view, so that a row does not
        move from under the pointer when its episode is recorded."""
        view = library["view"]
        query = str(view["query"] or "").casefold().strip()
        found = [item for item in library["items"].values() if query in item["names"].casefold()
                 and (view["status"] not in listsync.STATUS or item["status"] == view["status"])]
        if view["sort"] == "title":
            found.sort(key=lambda item: item["title"].casefold())
        elif view["sort"] == "score":
            found.sort(key=lambda item: (-item["raw"], item["title"].casefold()))
        else:
            found.sort(key=lambda item: -(item["updatedAt"] or 0))
        return [item["key"] for item in found]

    def library_page(self, account):
        """One page of the list. The whole list can hold thousands of anime, too much for every panel update."""
        view, items = self.library["view"], list(self.library["items"].values())
        query = str(view["query"] or "").casefold().strip()
        counts = {}
        for item in items:
            if query in item["names"].casefold():
                counts[item["status"]] = counts.get(item["status"], 0) + 1
        status = view["status"] if view["status"] in listsync.STATUS else "all"
        found = [self.library["items"][key] for key in self.library["found"] if key in self.library["items"]]
        pages = max(1, -(-len(found) // PAGE))
        page = min(max(1, view["page"] if type(view["page"]) is int else 1), pages)
        chosen = self.score_format(account)
        return dict(status=status, query=view["query"] or "", sort=view["sort"] or "updated", page=page, pages=pages,
                    count=len(found), total=len(items), counts=counts, items=[
                        dict({name: item[name] for name in ("key", "title", "progress", "total", "status", "cover")},
                             score=listsync.from_raw(chosen, item["raw"])) for item in found[(page - 1) * PAGE:page * PAGE]])

    def update_library(self, entry, details):
        """Keep the list that is already read in step with an entry that was just read or saved."""
        library = self.library
        if not library or library["viewer"] != entry["viewer"]:
            return
        own = str(entry["viewer"]).startswith("mal:")
        key = (entry["id"] or self.get("mal-id", str(entry["media"])).get("id")) if own else entry["media"]
        if own and entry["media"] < 0:
            key = -entry["media"]
        if not entry["id"]:
            library["items"].pop(key, None)
        elif key in library["items"]:
            library["items"][key].update({name: entry[name] for name in ("progress", "status", "updatedAt")})
            if details:
                library["items"][key]["raw"] = details["raw"]
        else:
            self.library = None  # Newly added, and only the site knows its title.
            self.reply(library=None)
            return
        if library["view"] and self.get("response", self.window).get("library"):
            self.reply(library=self.library_page(self.tracker()))

    def list_open(self, job):
        account, player = self.context(job)
        if not account.get("id"):
            raise AccountError("Connect an account first.")
        key = job.get("key")
        try:
            item = self.load_library(account)["items"].get(key)
        except AccountError:
            self.reply(picked=dict(key=key, read_state="offline"))
            raise
        if not item:
            raise AccountError("Refresh My list and choose the anime again.")
        media = key if account.get("site") != "myanimelist" else self.anilist_media(key)
        self.reply(picked=dict(key=key, media=media, title=item["title"], total=item["total"], cover=item["cover"],
                               read_state="loading"))
        self.handle(dict(job, op="read", pick=media, quiet=True))

    def list_step(self, job):
        """Record the next episode in one step, for an anime on My list or the one that is playing."""
        if job.get("key"):
            self.list_open(job)
            picked = self.get("response", self.window).get("picked") or {}
            job, base, total = dict(job, pick=picked.get("media")), picked.get("entry"), picked.get("total") or 0
        else:
            base, total = job["base"], self.subject(job)[1].get("total") or 0
        if not base:
            raise AccountError("Your list could not be read. Try again.")
        if base["progress"] != job["progress"]:
            raise AccountError(f"This entry changed to episode {base['progress']} in the meantime. Nothing was sent.")
        target = base["progress"] + 1
        if total and target > total:
            raise AccountError("Every episode is already recorded.")
        if total and target == total and base["status"] == "REPEATING":
            raise AccountError("Open this anime to finish its rewatch.")
        status = ("COMPLETED" if total and target == total else
                  None if base["status"] in ("CURRENT", "REPEATING", "COMPLETED") else "CURRENT")
        self.write(dict(job, base=base, target=target, status=status))

    def anilist_media(self, mal_id):
        """The AniList id that local records of a MyAnimeList anime are kept under.

        An anime AniList does not have keeps its MyAnimeList id, negative so the two never collide."""
        row = self.db.execute("SELECT scope FROM records WHERE category='mal-id' AND json_extract(value,'$.id')=?",
                              (mal_id,)).fetchone()
        if row:
            return int(row[0])
        try:
            data = graphql("query($id:Int){Media(idMal:$id,type:ANIME){id}}", {"id": mal_id}, None)
            media = (data.get("Media") or {}).get("id")
        except AccountError:
            media = None
        if type(media) is not int or media <= 0:
            return -mal_id
        with self.transaction():
            self.put("mal-id", str(media), {"id": mal_id, "activity": time.time()})
        return media

    # Undo

    def remember_change(self, account, p, base, entry, before=None, details=None, names=(), merge=False,
                        retry=False):
        """Keep what an entry was before a change, so that the change can be undone.

        before and details are the parts besides progress, when they were read on both sides of the change.
        merge only joins a follow-up to the change it belongs to, such as dates that are filled in after progress.
        retry marks an edit that only MyAnimeList got, so that sending it again still knows what MyAnimeList had."""
        scope = f"{account['id']}/last"
        fields = {name: base.get(name) for name in ENTRY if base.get(name) != entry.get(name)}
        after = {name: entry.get(name) for name in fields}
        if before and details is not None:
            for name in DETAILS:
                if name in before and before[name] != details.get(name):
                    fields[name], after[name] = before[name], details.get(name)
        found = self.get("mal-id", str(p["media"])).get("id")
        change = dict(id=secrets.token_hex(8), media=p["media"], title=p.get("title") or p.get("match_title") or "Anime",
                      total=p.get("total") or 0, time=time.time(), fields=fields, after=after, entry=dict(entry),
                      added=not base.get("id") and bool(entry.get("id")), removed=bool(base.get("id")) and not entry.get("id"),
                      names=sorted(set(names) - set(fields)), mal=None, retry=retry,
                      waiting=self.get("mal-queue", str(found)) if found else {})
        with self.transaction():
            previous = self.get("list-undo", scope)
            if merge:
                # If anything else touched the entry since, undo would take that back as well. A copy that was made
                # by itself is not kept on its own either: undoing it would only make it happen again.
                if previous.get("media") != p["media"] or any(
                        previous["entry"].get(name) != base.get(name) for name in (*ENTRY, "id", "updatedAt")):
                    return
                change.update(fields=dict(fields, **previous["fields"]), after=dict(previous["after"], **after),
                              added=previous["added"], names=sorted({*previous["names"], *change["names"]}),
                              mal=previous["mal"], waiting=previous["waiting"], time=previous["time"])
            elif previous.get("retry") and previous["media"] == p["media"]:
                change.update(mal=previous["mal"], waiting=previous["waiting"])
            self.put("list-undo", scope, change)

    def remember_follow(self, media, before, sent, *, added=False, since=None):
        """Add MyAnimeList's side to the last change, once it is known what MyAnimeList had."""
        scope = f"{self.tracker().get('id')}/last"
        change = self.get("list-undo", scope)
        if change.get("media") != media or (since is not None and since < change["time"]):
            return
        earlier = change["mal"] or {"before": {}, "sent": {}, "added": added}
        self.put("list-undo", scope, dict(change, mal=dict(
            before=dict(before, **earlier["before"]), sent=dict(earlier["sent"], **sent), added=earlier["added"],
            account=self.get("mal-account", "current").get("generation"))))

    def last_change(self, account):
        """What the panel shows about the change that can be undone."""
        change = self.get("list-undo", f"{account.get('id')}/last")
        if not change:
            return None
        return dict({name: change[name] for name in ("id", "title", "time", "added", "removed", "names")},
                    before=change["fields"], after=change["after"])

    def undo(self, job):
        with self.list_lock():
            account, player = self.context(job)
            scope = f"{account.get('id')}/last"
            change = self.get("list-undo", scope)
            if not change or change["id"] != job.get("change"):
                raise AccountError("The list has changed since. Review the change again.")
            site, valid = self.site(account), lambda: self.context(job)
            p = dict(media=change["media"], total=change["total"], tracking={}, episode="")
            entry_scope = f"{account['id']}/{change['media']}"
            if unresolved := self.get("write-intent", entry_scope):
                self.recover_write(account, entry_scope, unresolved)
                raise AccountError("Previous update was confirmed. Review the change again.")
            if change["fields"]:
                token = self.credential(account)
                try:
                    if change["added"]:
                        site.delete_entry(token, change["entry"], valid)
                        entry, details = None, None
                    else:
                        entry, details = site.save_entry(token, change["entry"], change["fields"], valid)
                except EntryChanged as exc:
                    # An earlier attempt may have got this far before it was cut off.
                    entry = exc.entry if exc.entry["id"] else None
                    details = site.read_details(token, entry) if entry else None
                    found = dict(details or {}, **entry or {})
                    if bool(entry) == change["added"] or not all(
                            found.get(name) == value for name, value in change["fields"].items() if entry):
                        with self.transaction():
                            self.delete("list-undo", scope)
                        raise AccountError("This entry was changed again since, so it was left as it is.") from None
                with self.transaction():
                    if entry:
                        self.remember_entry(account, p, entry)
                    else:
                        self.delete("entry", entry_scope)
                        self.clear_proposals(entry_scope)
                    # Only MyAnimeList's side is left if that fails now.
                    self.put("list-undo", scope, dict(change, fields={}, added=False, removed=False))
                if entry and not change["removed"]:
                    self.update_library(entry, details)
            note = self.undo_follow(change)
            with self.transaction():
                self.delete("list-undo", scope)
            message = f"Undone for {change['title']}." + note
            if change["added"] or change["removed"]:
                # The list needs its row back or gone, and only the site has the row's title.
                self.library = None
                self.reply(message=message, library=None)
            else:
                self.reply(message=message)
        # Show what is on the list now.
        player = self.get("player", self.window)
        if player.get("media") == change["media"] and player.get("allowed"):
            self.handle(dict(job, op="read", media=change["media"], pick=None, quiet=True))

    def undo_follow(self, change):
        """Undo the part that went to MyAnimeList as a follower. Returns a note for the reply."""
        found = self.get("mal-id", str(change["media"])).get("id")
        with self.transaction():
            queued = self.get("mal-queue", str(found)) if found else {}
            if queued and queued.get("time", 0) >= change["time"]:
                # Not sent yet, so only what waited before this change should still go.
                if change["waiting"]:
                    self.put("mal-queue", str(found), change["waiting"])
                else:
                    self.delete("mal-queue", str(found))
        side = change["mal"]
        if not side or not found:
            return ""
        current = self.get("mal-account", "current")
        if current.get("generation") != side["account"]:
            return " MyAnimeList was left as it is, because its account changed."
        try:
            with mal.account_errors():
                token = self.mal_token(current)
                remote, _ = mal.read_anime(token, found)
                now = mal.current_form(remote)
                if any(str(now.get(name)) != str(value) for name, value in side["sent"].items() if name in mal.COMPARED) \
                        or (not side["sent"] and remote):
                    return " MyAnimeList was changed again since, so it was left as it is."
                if side["added"]:
                    mal.remove(token, found)
                else:
                    mal.update(token, found, side["before"])
        except AccountError as exc:
            raise AccountError(f"MyAnimeList is not undone yet. {exc} Undo again to retry.") from None
        return ""
