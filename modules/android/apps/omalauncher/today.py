"""Public city forecasts and prayer schedules for the paired Home page."""

import asyncio
from datetime import datetime, time, timedelta
import json
import re
from zoneinfo import ZoneInfo

import aiohttp

from pairing import private_file

TIMES = ("Fajr", "Sunrise", "Dhuhr", "Asr", "Maghrib", "Isha")
METHOD = 13  # AlAdhan's Turkish Diyanet calculation
WEATHER = "https://api.open-meteo.com/v1/forecast"
PRAYERS = "https://api.aladhan.com/v1/timings/"


def schedule(data, day, zone):
    meta = data["meta"]
    if (data["date"]["gregorian"]["date"] != day.strftime("%d-%m-%Y")
            or meta["method"]["id"] != METHOD or meta["timezone"] != zone.key):
        raise ValueError
    start = datetime.combine(day, time.min, zone)
    times = []
    for name in TIMES:
        raw = data["timings"][name]
        if not re.fullmatch(r"(?:[01]\d|2[0-3]):[0-5]\d(?: \([^)]+\))?", raw):
            raise ValueError
        local = datetime.combine(day, time.fromisoformat(raw[:5]), zone)
        at = int(local.timestamp())
        if times and at <= times[-1]["at"]:
            raise ValueError
        times.append(dict(name=name, at=at, prayer=name != "Sunrise"))
    return dict(start=int(start.timestamp()), end=int((start + timedelta(days=1)).timestamp()), times=times)


def conditions(code, daylight):
    # Open-Meteo uses WMO codes. OWL's weatherIcon() expects wttr.in codes.
    if code in (0, 1):
        return ("Clear" if code == 0 else "Mostly clear", "sun" if daylight else "moon")
    if code == 2:
        return "Partly cloudy", "partly-day" if daylight else "partly-night"
    if code == 3:
        return "Overcast", "cloudy"
    if code in (45, 48):
        return "Fog", "fog-day" if daylight else "fog-night"
    if code in (51, 53, 55):
        return "Drizzle", "rain"
    if code in (56, 57, 66, 67):
        return "Freezing rain", "sleet"
    if code in (61, 63, 65):
        return "Rain", "rain"
    if code in (80, 81, 82):
        return "Showers", "showers-day" if daylight else "showers-night"
    if code in (71, 73, 75, 77, 85, 86):
        return "Snow", "snow"
    if code in (95, 96, 99):
        return "Thunderstorms", "thunder"
    return "Weather", "wind"


def forecast(data, day, zone):
    current, daily = data["current"], data["daily"]
    stamp = datetime.fromisoformat(current["time"])
    stamp = stamp.replace(tzinfo=zone) if stamp.tzinfo is None else stamp.astimezone(zone)
    if stamp.date() != day or daily["time"][0] != day.isoformat():
        raise ValueError
    sky, icon = conditions(current["weather_code"], current["is_day"])
    rain = daily["precipitation_probability_max"][0]
    return dict(at=int(stamp.timestamp()), sky=sky, icon=icon,
                temperature=round(current["temperature_2m"]), feels=round(current["apparent_temperature"]),
                high=round(daily["temperature_2m_max"][0]), low=round(daily["temperature_2m_min"][0]),
                rain=None if rain is None else round(rain), humidity=round(current["relative_humidity_2m"]),
                wind=round(current["wind_speed_10m"]))


def weather_stamp(report, now):
    at = report.get("at") if isinstance(report, dict) else None
    if isinstance(at, int) and 0 <= now.timestamp() - at < 6 * 3600:
        if datetime.fromtimestamp(at, now.tzinfo).date() == now.date():
            return at
    return None


async def fetch(location, zone, day, weather):
    params = {key: location[key] for key in ("latitude", "longitude")}
    if weather:
        url = WEATHER
        params.update(timezone=zone.key, forecast_days=1,
                      current="temperature_2m,apparent_temperature,relative_humidity_2m,wind_speed_10m,weather_code,is_day",
                      daily="temperature_2m_max,temperature_2m_min,precipitation_probability_max")
    else:
        url = PRAYERS + day.strftime("%d-%m-%Y")
        params.update(timezonestring=zone.key, method=METHOD)
    async with aiohttp.ClientSession(timeout=aiohttp.ClientTimeout(total=6),
                                     cookie_jar=aiohttp.DummyCookieJar()) as session:
        async with session.get(url, params=params, allow_redirects=False) as response:
            if response.status != 200:
                raise OSError
            body = bytearray()
            async for chunk in response.content.iter_chunked(8192):
                body.extend(chunk)
                if len(body) > 65536:
                    raise ValueError
    data = json.loads(body)
    return forecast(data, day, zone) if weather else schedule(data["data"], day, zone)


class Today:
    def __init__(self, location, path):
        self.location = location
        self.path = path
        self.lock = asyncio.Lock()
        self.cache = {}
        self.attempted = {}
        try:
            saved = json.loads(path.read_text())
            if saved["location"] == location and isinstance(saved["cache"], dict):
                self.cache = saved["cache"]
        except (KeyError, TypeError, OSError, ValueError):
            pass

    async def read(self, now=None):
        # The Home face refreshes all sources after a media tap. Reuse each
        # validated schedule for its date, and limit retries of failed feeds.
        async with self.lock:
            zone = ZoneInfo(self.location["timeZone"])
            local = datetime.now(zone) if now is None else now.astimezone(zone)
            stamp = int(local.timestamp())
            day = local.date()
            dates = (day, day + timedelta(days=1))
            wanted = {d.isoformat(): d for d in dates}
            wanted["weather"] = day
            previous = self.cache
            cache = {k: v for k, v in previous.items() if k in wanted}
            last_weather = weather_stamp(cache.get("weather"), local)
            if last_weather is None:
                cache.pop("weather", None)
            self.attempted = {k: t for k, t in self.attempted.items() if 0 <= stamp - t < 60}
            needed = [k for k in wanted if k not in self.attempted and
                      (k not in cache or (k == "weather" and stamp - last_weather >= 1800))]
            self.attempted.update(dict.fromkeys(needed, stamp))
            replies = await asyncio.gather(*(fetch(self.location, zone, wanted[k], k == "weather")
                                             for k in needed), return_exceptions=True)
            for key, result in zip(needed, replies):
                if not isinstance(result, dict):
                    continue
                if key == "weather":
                    at = weather_stamp(result, local)
                    if at is None or (last_weather is not None and at < last_weather):
                        continue
                cache[key] = result
            if cache != previous:
                self.cache = cache
                try:
                    private_file(self.path, json.dumps(dict(location=self.location, cache=cache)).encode())
                except OSError:
                    pass  # A full disk should not stop a live forecast.
            return dict(city=self.location["name"], zone=zone.key, weather=cache.get("weather"),
                        days=[cache[d.isoformat()] for d in dates if d.isoformat() in cache])
