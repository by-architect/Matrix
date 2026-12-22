#!/usr/bin/env python3
"""The internet, for the agent: read a page, search, check the connection,
locate an IP address, and the weather.

AnythingLLM has its own web search, and it hangs. Every request here has a
hard time limit and a size limit, and answers in plain text, so a slow site
costs one failed tool call rather than a stuck conversation.

`fetch` only goes to public addresses. This runs on the server, inside the
tailnet, next to Nextcloud, AnythingLLM and the router's admin page; a page
the agent read could otherwise talk it into fetching one of those and passing
what it found to the next URL. Names are resolved first and every address is
checked, so a public name pointing at 192.168.1.1 is refused too.
"""

import asyncio
import html
import ipaddress
import json
import socket
import time
import urllib.parse
from html.parser import HTMLParser

import aiohttp

from agent_common import ToolError, assistant_request, choice, clip, need, number, parse_when, zone_of

USER_AGENT = "Mozilla/5.0 (X11; Linux x86_64) matrix-agent-tools/1.0"
MAX_BYTES = 3 * 1024 * 1024

WEATHER_CODES = {
    0: "clear", 1: "mostly clear", 2: "partly cloudy", 3: "overcast",
    45: "fog", 48: "freezing fog", 51: "light drizzle", 53: "drizzle",
    55: "heavy drizzle", 56: "freezing drizzle", 57: "freezing drizzle",
    61: "light rain", 63: "rain", 65: "heavy rain", 66: "freezing rain",
    67: "freezing rain", 71: "light snow", 73: "snow", 75: "heavy snow",
    77: "snow grains", 80: "light showers", 81: "showers", 82: "heavy showers",
    85: "snow showers", 86: "heavy snow showers", 95: "thunderstorm",
    96: "thunderstorm with hail", 99: "thunderstorm with heavy hail",
}


class TextExtractor(HTMLParser):
    """A page's readable text, its title and its links."""

    SKIP = {"script", "style", "noscript", "svg", "template", "iframe", "head"}
    BLOCK = {"p", "div", "br", "li", "tr", "h1", "h2", "h3", "h4", "h5", "h6",
             "section", "article", "header", "footer", "pre", "blockquote", "table", "ul", "ol"}

    def __init__(self):
        super().__init__(convert_charrefs=True)
        self.parts = []
        self.title = ""
        self.links = []
        self._skip = 0
        self._in_title = False
        self._href = None

    def handle_starttag(self, tag, attrs):
        if tag in self.SKIP:
            self._skip += 1
        if tag == "title":
            self._in_title = True
        if tag in self.BLOCK:
            self.parts.append("\n")
        if tag == "a":
            self._href = dict(attrs).get("href")

    def handle_endtag(self, tag):
        if tag in self.SKIP and self._skip:
            self._skip -= 1
        if tag == "title":
            self._in_title = False
        if tag in self.BLOCK:
            self.parts.append("\n")
        if tag == "a":
            self._href = None

    def handle_data(self, data):
        if self._in_title:
            self.title += data
            return
        if self._skip:
            return
        self.parts.append(data)
        if self._href and data.strip() and len(self.links) < 200:
            self.links.append((data.strip(), self._href))

    def text(self):
        lines = []
        for line in "".join(self.parts).splitlines():
            line = " ".join(line.split())
            if line:
                lines.append(line)
        return "\n".join(lines)


async def public_only(url):
    """Refuse URLs whose host is not on the public internet."""
    parsed = urllib.parse.urlparse(url)
    if parsed.scheme not in ("http", "https") or not parsed.hostname:
        raise ToolError("only http:// and https:// addresses can be fetched")
    host = parsed.hostname
    if host.endswith((".ts.net", ".local", ".lan", ".internal", ".home", "localhost")):
        raise ToolError(f"{host} is a private name; this tool reads public pages only")
    try:
        infos = await asyncio.get_running_loop().getaddrinfo(
            host, parsed.port or (443 if parsed.scheme == "https" else 80),
            type=socket.SOCK_STREAM)
    except socket.gaierror as error:
        raise ToolError(f"cannot resolve {host}: {error.strerror}")
    for info in infos:
        address = ipaddress.ip_address(info[4][0])
        if not address.is_global or address in ipaddress.ip_network("100.64.0.0/10"):
            raise ToolError(f"{host} points at a private address ({address}); "
                            "this tool reads public pages only")


def register(registry, config, context):
    zone_name = context.timezone
    default_place = config.get("weatherLocation") or ""
    searx = config.get("searxngUrl") or ""

    def timeout(seconds):
        return aiohttp.ClientTimeout(total=seconds, connect=8, sock_read=seconds)

    async def get(url, seconds=20, **kwargs):
        headers = {"User-Agent": USER_AGENT, "Accept-Language": "en,tr;q=0.8"}
        headers.update(kwargs.pop("headers", {}))
        kwargs.setdefault("max_redirects", 5)
        async with context.session.get(url, headers=headers, timeout=timeout(seconds),
                                       **kwargs) as response:
            body = bytearray()
            async for chunk in response.content.iter_chunked(65536):
                body.extend(chunk)
                if len(body) > MAX_BYTES:
                    break
            return response, bytes(body[:MAX_BYTES + 1])

    async def get_json(url, seconds=15):
        response, body = await get(url, seconds, headers={"Accept": "application/json"})
        if response.status != 200:
            raise ToolError(f"{urllib.parse.urlparse(url).hostname} answered {response.status}")
        return json.loads(body.decode(errors="replace"))

    # -------------------------------------------------------------- fetching
    async def fetch(url, offset, length, links):
        # The proxy checks the actual destination at connect time, even
        # if DNS changed after the initial public address check.
        proxy = (context.config.get("assistant") or {}).get("webProxy") if assistant_request.get() else None
        if "://" not in url:
            url = "https://" + url
        # Redirects are followed by hand, so each address is checked before
        # it is asked: aiohttp following them itself would already have sent
        # the request when a redirect pointed somewhere private.
        for _ in range(6):
            await public_only(url)
            try:
                response, body = await get(url, 25, allow_redirects=False, proxy=proxy)
            except asyncio.TimeoutError:
                raise ToolError(f"{url} did not answer within 25 seconds")
            except aiohttp.ClientError as error:
                raise ToolError(f"cannot fetch {url}: {error}")
            if response.status in (301, 302, 303, 307, 308) and response.headers.get("Location"):
                url = urllib.parse.urljoin(url, response.headers["Location"])
                continue
            break
        else:
            raise ToolError(f"{url} redirects too many times")

        kind = response.headers.get("Content-Type", "").split(";")[0].strip().lower()
        charset = response.charset or "utf-8"
        head = f"{response.status} {response.url}"
        if len(body) > MAX_BYTES:
            head += " (cut at 3 MB)"
        if kind in ("text/html", "application/xhtml+xml", ""):
            parser = TextExtractor()
            parser.feed(body.decode(charset, errors="replace"))
            text = parser.text()
            if parser.title.strip():
                head += "\nTitle: " + " ".join(parser.title.split())
            if links:
                seen, rows = set(), []
                for label, href in parser.links:
                    target = urllib.parse.urljoin(str(response.url), href)
                    if target.startswith("http") and target not in seen:
                        seen.add(target)
                        rows.append(f"- {label[:80]} -> {target}")
                text += "\n\nLinks:\n" + "\n".join(rows[:60])
        elif kind == "application/json" or kind.endswith("+json"):
            try:
                text = json.dumps(json.loads(body.decode(charset, errors="replace")),
                                  indent=1, ensure_ascii=False)
            except ValueError:
                text = body.decode(charset, errors="replace")
        elif kind.startswith("text/") or kind in ("application/xml", "application/rss+xml",
                                                   "application/atom+xml"):
            text = body.decode(charset, errors="replace")
        else:
            return f"{head}\n{kind or 'unknown type'}, {len(body)} bytes: not text, not shown."

        piece = text[offset:offset + length]
        rest = len(text) - offset - len(piece)
        tail = f"\n… {rest} more characters; call again with offset={offset + len(piece)}." if rest > 0 else ""
        return f"{head}\n\n{piece}{tail}"

    # ------------------------------------------------------------- searching
    async def search(query, limit):
        if searx:
            try:
                data = await get_json(f"{searx.rstrip('/')}/search?format=json&q="
                                      + urllib.parse.quote(query), 15)
                rows = [f"{i}. {r.get('title', '').strip()}\n   {r.get('url')}\n   "
                        f"{' '.join((r.get('content') or '').split())[:240]}"
                        for i, r in enumerate(data.get("results", [])[:limit], 1)]
                if rows:
                    return "\n".join(rows)
            except (ToolError, aiohttp.ClientError, asyncio.TimeoutError, ValueError):
                pass  # fall through to DuckDuckGo

        try:
            async with context.session.post(
                "https://html.duckduckgo.com/html/", data={"q": query, "kl": "wt-wt"},
                headers={"User-Agent": USER_AGENT}, timeout=timeout(20),
            ) as response:
                page = (await response.content.read(MAX_BYTES)).decode(errors="replace")
        except (aiohttp.ClientError, asyncio.TimeoutError) as error:
            raise ToolError(f"the search engine did not answer: {error or 'timeout'}")

        results = DuckResults()
        results.feed(page)
        if not results.items:
            if "anomaly" in page.lower() or "captcha" in page.lower():
                raise ToolError("DuckDuckGo asked for a captcha; try again in a few minutes")
            return f"No results for {query!r}."
        rows = []
        for i, (title, url, snippet) in enumerate(results.items[:limit], 1):
            rows.append(f"{i}. {title}\n   {url}\n   {snippet[:240]}")
        return "\n".join(rows)

    # -------------------------------------------------------------- checking
    async def check():
        rows = []
        for name in ("cloudflare.com", "github.com"):
            started = time.monotonic()
            try:
                infos = await asyncio.wait_for(asyncio.get_running_loop().getaddrinfo(
                    name, 443, type=socket.SOCK_STREAM), 8)
                rows.append(f"DNS {name}: ok ({infos[0][4][0]}, "
                            f"{(time.monotonic() - started) * 1000:.0f} ms)")
            except (OSError, asyncio.TimeoutError) as error:
                rows.append(f"DNS {name}: FAILED ({error or 'timeout'})")
        for url in ("https://www.google.com/generate_204", "https://1.1.1.1/cdn-cgi/trace",
                    "https://github.com"):
            started = time.monotonic()
            try:
                response, _ = await get(url, 10)
                rows.append(f"HTTP {urllib.parse.urlparse(url).hostname}: {response.status} "
                            f"in {(time.monotonic() - started) * 1000:.0f} ms")
            except (aiohttp.ClientError, asyncio.TimeoutError) as error:
                rows.append(f"HTTP {urllib.parse.urlparse(url).hostname}: FAILED "
                            f"({error.__class__.__name__})")
        failed = sum("FAILED" in r for r in rows)
        verdict = ("Internet works." if not failed else
                   "Internet is down." if failed == len(rows) else "Internet partly works.")
        return f"{verdict} (checked from the server)\n" + "\n".join(rows)

    async def locate(ip):
        if ip:
            try:
                address = ipaddress.ip_address(ip)
            except ValueError:
                raise ToolError(f"{ip!r} is not an IP address")
            if not address.is_global or address in ipaddress.ip_network("100.64.0.0/10"):
                return f"{ip} is a private address (local network or tailnet); it has no location."
        target = f"https://ipinfo.io/{ip}/json" if ip else "https://ipinfo.io/json"
        try:
            data = await get_json(target)
            place = ", ".join(x for x in (data.get("city"), data.get("region"), data.get("country")) if x)
            return (f"{data.get('ip')}: {place or 'unknown place'}; network {data.get('org', '?')}; "
                    f"approx. coordinates {data.get('loc', '?')}; time zone {data.get('timezone', '?')}"
                    + ("" if ip else " (the server's public address)"))
        except (ToolError, aiohttp.ClientError, asyncio.TimeoutError, ValueError):
            data = await get_json(f"http://ip-api.com/json/{ip}")
            if data.get("status") != "success":
                raise ToolError(f"no location for {ip or 'this address'}: {data.get('message')}")
            return (f"{data.get('query')}: {data.get('city')}, {data.get('regionName')}, "
                    f"{data.get('country')}; network {data.get('isp')}")

    async def weather(place):
        place = place or default_place
        if not place:
            raise ToolError("say which place, e.g. location='Istanbul'")
        found = await get_json("https://geocoding-api.open-meteo.com/v1/search?count=1&format=json"
                               "&language=en&name=" + urllib.parse.quote(place))
        if not found.get("results"):
            raise ToolError(f"no place called {place!r}")
        spot = found["results"][0]
        forecast = await get_json(
            "https://api.open-meteo.com/v1/forecast?"
            f"latitude={spot['latitude']}&longitude={spot['longitude']}"
            "&current=temperature_2m,apparent_temperature,relative_humidity_2m,"
            "precipitation,weather_code,wind_speed_10m"
            "&daily=weather_code,temperature_2m_max,temperature_2m_min,"
            "precipitation_probability_max,sunrise,sunset"
            f"&timezone={urllib.parse.quote(zone_name)}&forecast_days=4")
        now = forecast.get("current", {})
        where = ", ".join(x for x in (spot.get("name"), spot.get("admin1"), spot.get("country")) if x)
        rows = [f"{where} now: {now.get('temperature_2m')}°C (feels "
                f"{now.get('apparent_temperature')}°C), "
                f"{WEATHER_CODES.get(now.get('weather_code'), 'unknown')}, humidity "
                f"{now.get('relative_humidity_2m')}%, wind {now.get('wind_speed_10m')} km/h, "
                f"precipitation {now.get('precipitation')} mm"]
        daily = forecast.get("daily", {})
        for i, day in enumerate(daily.get("time", [])):
            rows.append(f"{day}: {daily['temperature_2m_min'][i]}–{daily['temperature_2m_max'][i]}°C, "
                        f"{WEATHER_CODES.get(daily['weather_code'][i], '?')}, rain chance "
                        f"{daily['precipitation_probability_max'][i]}%")
        return "\n".join(rows)

    async def prayer_times(arguments):
        city = str(arguments.get("location") or default_place).strip()
        if not city:
            raise ToolError("Ask which city to use for prayer times.")
        day = parse_when(arguments.get("date") or "today", zone_of(zone_name)).date()
        query = urllib.parse.urlencode({"city": city, "country": arguments.get("country") or "Turkey",
                                        "method": 13})
        url = f"https://api.aladhan.com/v1/timingsByCity/{day:%d-%m-%Y}?{query}"
        data = (await get_json(url)).get("data") or {}
        meta = data.get("meta") or {}
        times = data.get("timings") or {}
        names = ("Fajr", "Sunrise", "Dhuhr", "Asr", "Maghrib", "Isha")
        if (data.get("date", {}).get("gregorian", {}).get("date") != day.strftime("%d-%m-%Y")
                or meta.get("method", {}).get("id") != 13 or not all(times.get(k) for k in names)):
            raise ToolError("Could not verify the date and Diyanet prayer times for that location.")
        return (f"{city}, {day} ({meta.get('timezone', 'local time')}, AlAdhan, Diyanet method 13)\n"
                + "\n".join(f"{k} {times[k]}" for k in names))

    @registry.tool(
        "web",
        "The internet: read a web page as text (fetch; long pages continue with "
        "offset), search the web (search), check whether the internet works from "
        "the server (check; for another machine use device what=internet), the "
        "location of an IP address or of the server's own (ip), and the weather "
        "with a 3-day forecast (weather), or daily prayer times (prayer_times, Diyanet method).",
        {
            "op": {"type": "string", "enum": ["fetch", "search", "check", "ip", "weather", "prayer_times"]},
            "url": {"type": "string", "description": "For fetch: the address"},
            "query": {"type": "string", "description": "For search: what to look for"},
            "ip": {"type": "string", "description": "For ip: the address; empty for the server's own"},
            "location": {"type": "string", "description": "City for weather or prayer times, default home"},
            "country": {"type": "string", "description": "Country for prayer times, default Turkey"},
            "date": {"type": "string", "description": "Prayer date YYYY-MM-DD, today or tomorrow"},
            "offset": {"type": "integer", "description": "For fetch: where to continue reading"},
            "links": {"type": "boolean", "description": "For fetch: also list the page's links"},
            "limit": {"type": "integer", "description": "For search: how many results (default 6)"},
        },
        ["op"], timeout=60)
    async def web(arguments):
        op = choice(arguments, "op", ["fetch", "search", "check", "ip", "weather", "prayer_times"])
        if op == "prayer_times":
            return await prayer_times(arguments)
        if op == "fetch":
            return await fetch(need(arguments, "url"), number(arguments, "offset", 0, 0, 10**8),
                               6000, bool(arguments.get("links")))
        if op == "search":
            return clip(await search(need(arguments, "query"), number(arguments, "limit", 6, 1, 15)), 6000)
        if op == "check":
            return await check()
        if op == "ip":
            return await locate(str(arguments.get("ip") or "").strip())
        return await weather(str(arguments.get("location") or "").strip())


class DuckResults(HTMLParser):
    """Results out of DuckDuckGo's plain-HTML page: title, address, snippet."""

    def __init__(self):
        super().__init__(convert_charrefs=True)
        self.items = []
        self._mode = None
        self._mode_tag = None
        self._title = []
        self._url = ""
        self._snippet = []

    def handle_starttag(self, tag, attrs):
        attrs = dict(attrs)
        classes = (attrs.get("class") or "").split()
        if tag == "a" and "result__a" in classes:
            self._flush()
            self._mode, self._mode_tag = "title", tag
            self._url = self._real_url(attrs.get("href") or "")
        elif "result__snippet" in classes:
            self._mode, self._mode_tag = "snippet", tag

    def handle_endtag(self, tag):
        if self._mode and tag == self._mode_tag:
            self._mode = None

    def handle_data(self, data):
        if self._mode == "title":
            self._title.append(data)
        elif self._mode == "snippet":
            self._snippet.append(data)

    def feed(self, data):
        super().feed(data)
        self._flush()

    def _flush(self):
        title = " ".join("".join(self._title).split())
        if title and self._url and not self._url.startswith("https://duckduckgo.com/y.js"):
            self.items.append((html.unescape(title), self._url,
                               " ".join("".join(self._snippet).split())))
        self._title, self._snippet, self._url = [], [], ""

    @staticmethod
    def _real_url(href):
        if href.startswith("//"):
            href = "https:" + href
        parsed = urllib.parse.urlparse(href)
        if parsed.netloc.endswith("duckduckgo.com") and parsed.path.startswith("/l/"):
            target = urllib.parse.parse_qs(parsed.query).get("uddg", [""])[0]
            return target or href
        return href
