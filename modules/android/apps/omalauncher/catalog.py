"""Read public store search results. No account, install or APK requests."""

import asyncio
from html.parser import HTMLParser
import re
import time
from urllib.parse import parse_qs, urljoin, urlsplit

import aiohttp

SITES = {"play": "https://play.google.com/store/search", "fdroid": "https://search.f-droid.org/"}
PACKAGE = re.compile(r"[A-Za-z][A-Za-z0-9_]*(?:\.[A-Za-z][A-Za-z0-9_]*)+")
ICONS = {"play": {"play-lh.googleusercontent.com", "lh3.googleusercontent.com",
                  "play.google.com"},
         "fdroid": {"f-droid.org", "www.f-droid.org", "search.f-droid.org"}}


def package_id(store, link):
    url = urlsplit(urljoin(SITES[store], link))
    if url.scheme != "https":
        return ""
    if store == "play" and url.netloc == "play.google.com" and url.path == "/store/apps/details":
        key = parse_qs(url.query).get("id", [""])[0]
    elif store == "fdroid" and url.netloc in ICONS["fdroid"] and "/packages/" in url.path:
        key = url.path.rstrip("/").rsplit("/", 1)[-1]
    else:
        return ""
    return key if len(key) <= 180 and PACKAGE.fullmatch(key) else ""


def icon_url(store, value):
    if not value:
        return ""
    url = urlsplit(urljoin(SITES[store], value))
    if url.scheme != "https" or url.netloc not in ICONS[store] or len(url.geturl()) > 1024:
        return ""
    if store == "play" and url.hostname.endswith(".googleusercontent.com"):
        return url.geturl().split("=")[0] + "=w128-h128"
    return url.geturl()


class Cards(HTMLParser):
    def __init__(self, store):
        super().__init__()
        self.store = store
        self.items = {}
        self.key = ""
        self.heading = None
        self.title = []

    def handle_starttag(self, tag, attrs):
        attrs = dict(attrs)
        if tag == "a":
            self.finish()
            self.key = package_id(self.store, attrs.get("href") or "")
            self.name, self.icon, self.label = "", "", attrs.get("aria-label") or ""
            self.title = []
            self.heading = None
        elif self.key and (tag in ("h2", "h3", "h4") or attrs.get("itemprop") == "name"):
            self.heading = tag
        elif self.key and tag == "img" and not self.icon:
            self.icon = icon_url(self.store, attrs.get("data-src")) or icon_url(self.store, attrs.get("src"))
            self.label = self.label or attrs.get("alt") or ""

    def handle_data(self, data):
        if self.key and self.heading:
            self.title.append(data)
        elif self.key and not self.name and data.strip():
            self.name = " ".join(data.split())

    def handle_endtag(self, tag):
        if tag == self.heading:
            self.heading = None
        if tag == "a":
            self.finish()

    def finish(self):
        if not self.key:
            return
        prev = self.items.get(self.key, {})
        name = " ".join("".join(self.title).split()) or self.name or prev.get("name") or self.label
        icon = self.icon or prev.get("icon") or ""
        self.items[self.key] = dict(store=self.store, id=self.key, name=name[:96], icon=icon)
        self.key = ""


def parse(store, html):
    cards = Cards(store)
    cards.feed(html)
    cards.close()
    cards.finish()
    rows = [row for row in cards.items.values() if row["name"]]
    # A consent page, challenge or an unfamiliar layout isn't an empty result.
    if not rows and not re.search(r"(?i)no (?:apps|results|packages)|did not match|nothing found", html):
        raise OSError("Store did not return recognizable search results")
    return rows[:16]


async def fetch(session, store, query):
    params = {"q": query}
    params.update({"c": "apps", "hl": "en"} if store == "play" else {"lang": "en"})
    async with session.get(SITES[store], params=params, allow_redirects=False,
                           headers={"User-Agent": "Mozilla/5.0 (Linux; Android 14) AppleWebKit/537.36 "
                                                   "(KHTML, like Gecko) Chrome/130.0.0.0 Mobile Safari/537.36"}) as res:
        if res.status != 200:
            raise OSError
        body = bytearray()
        async for chunk in res.content.iter_chunked(65536):
            body.extend(chunk)
            if len(body) > 5_000_000:
                raise OSError
    return await asyncio.to_thread(parse, store, body.decode("utf-8", "replace"))


class Catalog:
    def __init__(self):
        self.cache = {}
        self.limit = asyncio.Semaphore(2)

    async def search(self, query):
        if not 2 <= len(query) <= 96 or not query.isprintable():
            raise ValueError
        if query in self.cache:
            when, result = self.cache[query]
            if time.monotonic() - when < 90:
                return result
        async with self.limit, aiohttp.ClientSession(timeout=aiohttp.ClientTimeout(total=6),
                                                    cookie_jar=aiohttp.DummyCookieJar()) as session:
            replies = await asyncio.gather(*(fetch(session, s, query) for s in SITES), return_exceptions=True)
        rows, unavailable = [], []
        for store, items in zip(SITES, replies):
            if isinstance(items, Exception):
                unavailable.append(store)
            else:
                for i, row in enumerate(items):
                    name = row["name"].casefold()
                    q = query.casefold()
                    score = 0 if name == q or row["id"].casefold() == q else 1 if name.startswith(q) else 2
                    rows.append((score, i, row))
        rows.sort(key=lambda item: item[:2])
        result = dict(query=query, apps=[row for _, _, row in rows], unavailable=unavailable)
        if len(self.cache) >= 16:
            self.cache.pop(next(iter(self.cache)))
        if not unavailable:
            self.cache[query] = time.monotonic(), result
        return result
