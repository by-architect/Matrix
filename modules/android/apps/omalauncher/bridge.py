"""Local HTTPS endpoint for Omalauncher. Runs as a Nixup DynamicUser."""

import asyncio
import json
import os
from pathlib import Path
import secrets
from xml.etree.ElementTree import ParseError
import zoneinfo

import aiohttp
from aiohttp import web

import nextcloud_api as dav
from agenda import Agenda
from pairing import pairing
from tasks import Changed, Tasks

STATE = Path("/var/lib/logos-tasks")


def endpoint(tasks, token, agenda=None):
    lock = asyncio.Lock()

    async def handle(request):
        if not secrets.compare_digest(request.headers.get("Authorization", "").encode(), b"Bearer " + token.encode()):
            raise web.HTTPForbidden()
        try:
            if agenda is not None and request.path == "/agenda":
                async with asyncio.timeout(12):
                    result = await agenda.month(request.query["day"], int(request.query["shift"]),
                                                request.query["tz"], request.query.get("hide", ""))
                    # Keep non-Latin titles as UTF-8 within OWL's 1 MiB limit.
                    return web.json_response(result, headers={"Cache-Control": "no-store"},
                                             dumps=lambda obj: json.dumps(obj, ensure_ascii=False))
            async with asyncio.timeout(10), lock:
                if request.method == "GET":
                    result = await tasks.view(request.query.get("list", ""))
                else:
                    data = await request.json()
                    if not isinstance(data, dict) or not all(isinstance(v, str) for v in data.values()):
                        raise ValueError
                    await tasks.change(data["list"], data["action"], data.get("id", ""), data.get("title", ""))
                    result = {"saved": True}
                return web.json_response(result, headers={"Cache-Control": "no-store"})
        except (ValueError, KeyError, OverflowError):
            raise web.HTTPBadRequest() from None
        except PermissionError:
            raise web.HTTPForbidden() from None
        except Changed:
            raise web.HTTPConflict() from None
        except dav.NextcloudError as error:
            if error.status in (404, 409, 412):
                raise web.HTTPConflict() from None
            if error.status == 403:
                raise web.HTTPForbidden() from None
            raise web.HTTPBadGateway() from None
        except (TimeoutError, ParseError, OSError):
            raise web.HTTPBadGateway() from None

    return handle


async def application(token):
    config = json.loads(Path("/etc/logos-tasks/account.json").read_text())
    zoneinfo.reset_tzpath([config["zones"]])
    password = (Path(os.environ["CREDENTIALS_DIRECTORY"]) / "caldav").read_text().rstrip("\r\n")
    session = aiohttp.ClientSession()
    cloud = dav.Nextcloud(session, config["url"].rstrip("/").removesuffix("/remote.php/dav"),
                          config["userName"], password)
    handler = endpoint(Tasks(cloud), token, Agenda(cloud))
    app = web.Application(client_max_size=16384)
    app.router.add_get("/tasks", handler, allow_head=False)
    app.router.add_get("/agenda", handler, allow_head=False)
    app.router.add_post("/tasks", handler)
    app.on_cleanup.append(lambda _: session.close())
    return app


if __name__ == "__main__":
    os.umask(0o077)
    context, capability = pairing(STATE)
    web.run_app(application(capability), host="127.0.0.1", port=18761, ssl_context=context, access_log=None)
