"""Public advisories and NixOS announcements for the existing Matrix bot."""

import asyncio
import html
import json
import logging
import re
import textwrap
import xml.etree.ElementTree as ET
from typing import NamedTuple

import aiohttp


log = logging.getLogger("matrix-bridge")
RELEASES = "https://nixos.org/blog/announcements-rss.xml"
ATTACKS = "https://raw.githubusercontent.com/cisagov/kev-data/main/known_exploited_vulnerabilities.json"
ADVISORIES = ("https://api.github.com/advisories?type=reviewed&severity={}"
              "&sort=published&direction=desc&per_page=100")
CVE = re.compile(r"CVE-[0-9]{4}-[0-9]{4,12}")
GHSA = re.compile(r"GHSA-[a-z0-9]{4}-[a-z0-9]{4}-[a-z0-9]{4}")
RELEASE = re.compile(r"[0-9]{2}\.(?:05|11)")


def latest_release(data):
    """A release announcement is stronger evidence than a staging branch."""
    versions = []
    for item in ET.fromstring(data).findall("./channel/item"):
        match = re.fullmatch(r"NixOS ([0-9]{2}\.[0-9]{2}) released", item.findtext("title", "").strip())
        if match and RELEASE.fullmatch(match[1]):
            versions.append(match[1])
    if not versions:
        raise ValueError("no stable NixOS release in announcements")
    return max(versions)


def summary(value):
    # Only link to the official record, never to a URL embedded in feed text.
    clean = re.sub(r"https?://\S+", "", value, flags=re.I)
    clean = re.sub(r"[\x00-\x1f\x7f\u202a-\u202e\u2066-\u2069]", " ", clean)
    return textwrap.shorten(clean, width=230, placeholder="…")


def attack_summary(row):
    # CISA often puts a long technical classification before the effect.
    # Keep the product, impact and any conditions on who can exploit it.
    detail = row.get("shortDescription") or row["vulnerabilityName"]
    match = re.match(r"(.{1,90}?) contains? [^.]+? vulnerability[^.]*? that "
                     r"((?:could |may )?allows? .+)", detail)
    if match:
        effect = match[2].partition(" due to ")[0].partition(". ")[0]
        detail = f"A flaw in {match[1]} {effect.rstrip('.')}."
    return summary(detail)


class Report(NamedTuple):
    date: str
    ident: str
    detail: str
    ghsa: str = ""

    @property
    def url(self):
        if self.ghsa:
            return f"https://github.com/advisories/{self.ghsa}"
        return f"https://www.cve.org/CVERecord?id={self.ident}"

    @property
    def ids(self):
        # GitHub can add a CVE number after publishing the advisory.
        return {self.ident, self.ghsa} if self.ghsa else {self.ident}


def reports(source, data):
    """Read the publishers' own short descriptions in publication order."""
    result = []
    if source == "attacks":
        rows = data["vulnerabilities"]
        if len(rows) != data["count"]:
            raise ValueError("incomplete CISA catalog")
        for row in rows:
            ident = row["cveID"]
            if CVE.fullmatch(ident):
                result.append(Report(row["dateAdded"], ident, attack_summary(row)))
    else:
        for row in data:
            ghsa = row["ghsa_id"]
            if (row["type"] != "reviewed" or row["severity"] != source or row.get("withdrawn_at")
                    or not GHSA.fullmatch(ghsa)):
                continue
            ident = row.get("cve_id") or ghsa
            if ident == ghsa or CVE.fullmatch(ident):
                result.append(Report(row["published_at"], ident, summary(row["summary"]), ghsa))
    if not result:
        raise ValueError(f"no usable reports in {source}")
    return sorted(result)


class SecurityNews:
    def __init__(self, bridge):
        self.bridge = bridge
        self.state = bridge.state
        self.etags = {}

    async def room(self):
        room_id = self.state.get("security_room_id")
        if not room_id:
            room_id = await self.bridge.bot.create_room("Security", self.bridge.cfg["owners"])
            self.state.set("security_room_id", room_id)
        return room_id

    async def releases(self, data):
        current = self.bridge.cfg["nixosRelease"]
        latest = latest_release(data)
        if not RELEASE.fullmatch(current):
            raise ValueError("unknown installed NixOS release")
        if latest <= current or latest <= self.state.get("notified_nixos_release", ""):
            return
        url = f"https://nixos.org/blog/announcements/20{latest[:2]}/nixos-{latest.replace('.', '')}/"
        line = (f"NixOS {latest} stable is available. "
                f"Matrix will stay on {current} until you upgrade manually.")
        await self.bridge.post(f"{line} {url}", f'{line} <a href="{url}">Announcement</a>', True)
        self.state.set("notified_nixos_release", latest)

    async def news(self, source, data):
        room_id = await self.room()
        entries = reports(source, json.loads(data))
        key = f"security_seen_{source}"
        saved = self.state.get(key)
        # Start with one recent example per feed. Remember its baseline
        # before posting, so an interrupted first post is retried.
        if saved is None:
            known = {ident for report in entries[:-1] for ident in report.ids}
            self.state.set(key, json.dumps(sorted(known)))
        else:
            known = set(json.loads(saved))
        # A confirmed attack merits a new alert even after a GitHub advisory.
        # In the reverse order the room already has the more important news.
        attack = source == "attacks"
        attacked = set() if attack else set(json.loads(self.state.get("security_seen_attacks", "[]")))
        label = "Confirmed attacks" if attack else source.capitalize()
        for report in entries:
            if report.ids <= known:
                continue
            if not report.ids & known and report.ident not in attacked:
                body = f"{label} · {report.ident} · {report.detail} {report.url}"
                formatted = (f'<b>{label}</b> · <a href="{report.url}">{report.ident}</a> · '
                             + html.escape(report.detail))
                owners = self.bridge.cfg["owners"] if attack else []
                await self.bridge.bot.post(room_id, body, formatted, True, owners)
            known.update(report.ids)
            self.state.set(key, json.dumps(sorted(known)))

    async def check(self, session, source, url):
        headers = {"If-None-Match": self.etags[source]} if source in self.etags else {}
        async with session.get(url, headers=headers, allow_redirects=False) as response:
            if response.status == 304:
                return
            if response.status != 200:
                raise ValueError(f"HTTP {response.status}")
            data = bytearray()
            async for chunk in response.content.iter_chunked(65536):
                data.extend(chunk)
                if len(data) > 8 * 1024 * 1024:
                    raise ValueError("feed too large")
            etag = response.headers.get("ETag")
        if source == "releases":
            await self.releases(data)
        else:
            await self.news(source, data)
        # Do not accept a 304 on the next check if delivery failed.
        if etag:
            self.etags[source] = etag

    async def run(self):
        # A separate unauthenticated session never sends the bot's credentials
        # or any information about installed software to a public feed.
        feeds = {"releases": RELEASES, "attacks": ATTACKS,
                 "critical": ADVISORIES.format("critical"), "high": ADVISORIES.format("high")}
        async with aiohttp.ClientSession(timeout=aiohttp.ClientTimeout(total=30)) as session:
            while True:
                try:
                    await self.room()
                except Exception as error:
                    log.warning("could not create Security room: %s", error)
                for source, url in feeds.items():
                    try:
                        await self.check(session, source, url)
                    except Exception as error:
                        log.warning("could not deliver %s news: %s", source, error)
                await asyncio.sleep(600)
