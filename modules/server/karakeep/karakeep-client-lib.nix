# Karakeep client — the small part of Karakeep's web API our collectors use.
#
# How it works:
#   1. Makes bookmarks: links, notes, and uploaded images or PDFs.
#   2. Files them with a tag (made on first use) or into a list (found or made).
#   3. Reads a list's bookmarks page by page, for moving lists over to tags.
#
# Used by:   the Matrix link collector (synapse/karakeep-links.nix) and the
#            RSS poller (karakeep/rss.nix), so an API change is fixed once.
# Escaping:  the Python sits in a Nix string, so '' is written ''' and ${ is
#            written ''${. The code uses double quotes to avoid both.
{ pkgs }:

pkgs.writeText "karakeep_client.py" ''
#!/usr/bin/env python3
"""Just enough of Karakeep's v1 API for a collector."""

import logging

import requests

log = logging.getLogger("karakeep")

# Karakeep's largest page size for bookmark listings.
PAGE_SIZE = 100
# The bookmark API counts note length in UTF-16 code units.
MAX_NOTE_LENGTH = 50_000


def bookmark_note(note):
    """Keep a long caption from making Karakeep reject the whole bookmark."""
    encoded = note.encode("utf-16-le")
    if len(encoded) <= MAX_NOTE_LENGTH * 2:
        return note
    log.warning("shortening a bookmark note to fit Karakeep's limit")
    return encoded[:MAX_NOTE_LENGTH * 2].decode("utf-16-le", errors="ignore")


class Karakeep:
    def __init__(self, base, api_key, timeout):
        self.base = base.rstrip("/")
        self.timeout = timeout
        self.session = requests.Session()
        self.session.headers.update({"Authorization": f"Bearer {api_key}"})
        self.lists = {}

    def _url(self, path):
        return f"{self.base}/api/v1{path}"

    def all_lists(self):
        """Every list this account can see, as Karakeep describes them."""
        response = self.session.get(self._url("/lists"), timeout=self.timeout)
        response.raise_for_status()
        return (response.json() or {}).get("lists", [])

    def list_id(self, name):
        """The id of the list with this name, creating it if need be.

        Names are cached after the first read. Karakeep allows two lists with
        the same name, so looking up by name every time would eventually pick
        a different one; holding the id we created is what keeps a collector
        filing into the same place.
        """
        if not self.lists:
            for entry in self.all_lists():
                self.lists[entry["name"]] = entry["id"]

        if name in self.lists:
            return self.lists[name]

        response = self.session.post(
            self._url("/lists"),
            json={"name": name, "icon": "🔖"},
            timeout=self.timeout,
        )
        response.raise_for_status()
        created = response.json()
        self.lists[name] = created["id"]
        log.info("created list %s", name)
        return created["id"]

    def list_bookmarks(self, list_id):
        """Every bookmark in a list, fetched a page at a time."""
        params = {"limit": PAGE_SIZE, "includeContent": "false"}
        while True:
            response = self.session.get(
                self._url(f"/lists/{list_id}/bookmarks"),
                params=params,
                timeout=self.timeout,
            )
            response.raise_for_status()
            page = response.json() or {}
            yield from page.get("bookmarks", [])
            if not page.get("nextCursor"):
                return
            params["cursor"] = page["nextCursor"]

    def add_link(self, url, title=None, note=None):
        """Bookmark a link and return the bookmark's id.

        A link Karakeep already has is not an error: it answers 200 with the
        existing bookmark rather than 201 with a new one, so the id is still
        the right one to tag or put in a list.
        """
        body = {"type": "link", "url": url}
        if title:
            body["title"] = title
        if note:
            body["note"] = bookmark_note(note)
        response = self.session.post(
            self._url("/bookmarks"), json=body, timeout=self.timeout
        )
        response.raise_for_status()
        return response.json()["id"]

    def add_text(self, text, title):
        response = self.session.post(
            self._url("/bookmarks"),
            json={"type": "text", "text": text, "title": title},
            timeout=self.timeout,
        )
        response.raise_for_status()
        return response.json()["id"]

    def add_asset(self, path, file_name, media_type, note=None):
        """Upload a file, then bookmark it.

        Karakeep only takes images and PDFs as assets. Anything else is kept
        as a text bookmark naming the file, so an attachment is never silently
        dropped just because Karakeep has no viewer for it.
        """
        if media_type and media_type.startswith("image/"):
            asset_type = "image"
        elif media_type == "application/pdf":
            asset_type = "pdf"
        else:
            return self.add_text(
                f"{file_name} ({media_type or 'unknown type'})", file_name
            )

        with open(path, "rb") as handle:
            response = self.session.post(
                self._url("/assets"),
                files={"file": (file_name, handle, media_type)},
                timeout=self.timeout,
            )
        response.raise_for_status()
        asset = response.json()

        body = {
            "type": "asset",
            "assetType": asset_type,
            "assetId": asset["assetId"],
            "fileName": file_name,
        }
        if note:
            body["note"] = bookmark_note(note)
        response = self.session.post(
            self._url("/bookmarks"), json=body, timeout=self.timeout
        )
        response.raise_for_status()
        return response.json()["id"]

    def attach_tags(self, bookmark_id, names):
        """Put tags on a bookmark, making any tag that does not exist yet.

        Safe to repeat: a tag the bookmark already has stays as it is. Karakeep
        trims each name and drops a leading "#". Returns the tags' ids.
        """
        response = self.session.post(
            self._url(f"/bookmarks/{bookmark_id}/tags"),
            json={"tags": [{"tagName": name} for name in names]},
            timeout=self.timeout,
        )
        response.raise_for_status()
        return (response.json() or {}).get("attached", [])

    def put_in_list(self, list_id, bookmark_id):
        response = self.session.put(
            self._url(f"/lists/{list_id}/bookmarks/{bookmark_id}"),
            timeout=self.timeout,
        )
        # Already in the list is not a failure worth stopping for.
        if response.status_code not in (200, 201, 204, 409):
            response.raise_for_status()
''
