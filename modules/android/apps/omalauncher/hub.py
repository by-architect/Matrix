"""Paired Home clients. No private SSH key, call or CalDAV credentials here."""

import asyncio
import hmac
import json
import os
import time
import zoneinfo

from aiohttp import web

from catalog import Catalog
from local import CONFIG, CONTROL, HUB, ask, check
from pairing import pairing
from today import Today

ACCESS = {
    "apps": {"players", "media", "awake", "quick", "today"},
    "search": {"hosts", "sessions", "terminal", "catalog", "store"},
    "matrix": {"status", "prepare", "confirm"},
}
READS = {"players", "awake", "today", "hosts", "sessions", "catalog", "status"}


def endpoint(secret, today):
    config = json.loads(CONFIG.read_text())
    names = [{"name": name, "system": p["system"], "trusted": p["trusted"]}
             for name, p in config["peers"].items()]
    catalog = Catalog()
    clients = {op: b"Bearer " + hmac.digest(secret.encode(), role.encode(), "sha256").hex().encode()
               for role, ops in ACCESS.items() for op in ops}
    gate = asyncio.Semaphore(5)

    async def handle(request):
        op = request.match_info["op"]
        auth = request.headers.get("Authorization", "").encode()
        if op not in clients or not hmac.compare_digest(auth, clients[op]):
            raise web.HTTPForbidden()
        if request.method != ("GET" if op in READS else "POST"):
            raise web.HTTPBadRequest()
        try:
            if op == "catalog":
                result = await catalog.search(request.query["q"])
            elif op == "today":
                result = await today.read()
            elif op == "hosts":
                result = dict(hosts=names)
            elif op == "status" and not names:
                result = dict(hosts=[], synced=int(time.time()))
            else:
                data = dict(request.query) if op in READS else await request.json()
                check(data)
                data["op"] = op
                async with gate:
                    result = await asyncio.to_thread(ask, CONTROL, 0, data)
            return web.json_response(result, headers={"Cache-Control": "no-store"})
        except (ValueError, KeyError):
            raise web.HTTPBadRequest() from None
        except OSError:
            raise web.HTTPServiceUnavailable() from None

    return handle


if __name__ == "__main__":
    os.umask(0o077)
    context, token = pairing(HUB)
    settings = json.loads(CONFIG.with_name("today.json").read_text())
    zoneinfo.reset_tzpath([settings["zones"]])
    app = web.Application(client_max_size=2048)
    app.router.add_route("*", "/{op}", endpoint(token, Today(settings["location"], HUB / "today.json")))
    web.run_app(app, host="127.0.0.1", port=18763, ssl_context=context, access_log=None)
