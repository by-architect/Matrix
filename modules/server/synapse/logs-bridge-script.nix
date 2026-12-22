# logs-bridge-script — the Python program behind logs.nix.
#
# A small web server: POST a line to /log/<name> and it lands in the Matrix
# room for that name, made the first time. Callers use their own token.
# Inside this Nix string, '' is written ''' and ${ is written ''${.
{ pkgs }:

pkgs.writeText "bridge.py" ''
#!/usr/bin/env python3
"""An HTTP endpoint that files log lines into Matrix rooms by name.

Matrix can already create a room and send into it — this exists for the part
it cannot do: address a room by a name you chose. The client-server API only
knows room ids, so a log producer would otherwise have to remember one, and
calling createRoom twice makes two rooms rather than finding the first.

So: POST to /log/<name>, and the line lands in the room for that name, which
is created the first time it is used. Producers hold a token scoped to this
service rather than a Matrix access token, which would carry full access to
the bot's account.

  curl -H 'Authorization: Bearer TOKEN' -d 'disk almost full' \\
       http://mjolnir:8010/log/backups

  curl -H 'Authorization: Bearer TOKEN' -H 'Content-Type: application/json' \\
       -d '{"message":"rsync failed","level":"error","format":"code"}' \\
       http://mjolnir:8010/log/backups
"""

import argparse
import asyncio
import hmac
import json
import logging
import os
import sqlite3
import sys
import time

import aiohttp
from aiohttp import web

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
from matrix_client import Matrix

log = logging.getLogger("logs-bridge")

# Rendered before the message. m.notice for everything: it is the msgtype for
# automated output, and clients use it to keep bots from triggering the same
# notifications a person would.
LEVELS = {
    "debug": ("🔍", "#8a8a8a"),
    "info": ("ℹ️", "#4a86c8"),
    "notice": ("📌", "#4a86c8"),
    "warning": ("⚠️", "#c8860d"),
    "warn": ("⚠️", "#c8860d"),
    "error": ("❌", "#c0392b"),
    "critical": ("🔥", "#b0006e"),
    "fatal": ("🔥", "#b0006e"),
    "success": ("✅", "#2e7d32"),
    "power-up": ("⚡", "#2e7d32"),
    "power-down": ("💤", "#8a8a8a"),
}

# Field name colouring for the `fields` format. Matrix's HTML subset allows
# <font color> and <span data-mx-color>, and nothing else about colour — no
# stylesheets, no inline style attributes — so this is what "colourful" can
# mean in a message.
FIELD_COLOUR = "#7a7a7a"
VALUE_COLOUR = "#3c8dbc"


def open_state(path):
    db = sqlite3.connect(path, check_same_thread=False)
    db.executescript(
        """
        CREATE TABLE IF NOT EXISTS rooms (
            name    TEXT PRIMARY KEY,
            room_id TEXT NOT NULL,
            at      INTEGER NOT NULL
        );
        """
    )
    db.commit()
    return db


def escape(text):
    return text.replace("&", "&amp;").replace("<", "&lt;").replace(">", "&gt;")


class LogService:
    def __init__(self, cfg, db, matrix):
        self.cfg = cfg
        self.db = db
        self.matrix = matrix
        # Serialised: Synapse rate-limits sends per account, and parallel
        # posts from several producers would burn that allowance in bursts
        # and start losing lines.
        self.lock = asyncio.Lock()

    # ---------------- rooms

    async def room_for(self, name):
        row = self.db.execute(
            "SELECT room_id FROM rooms WHERE name = ?", (name,)
        ).fetchone()
        if row:
            return row[0]

        title = f"{self.cfg['roomPrefix']}{name}"
        room_id = await self.matrix.create_room(title, self.cfg["owners"])
        self.db.execute(
            "INSERT INTO rooms (name, room_id, at) VALUES (?, ?, ?)",
            (name, room_id, int(time.time())),
        )
        self.db.commit()
        log.info("created %s for %r", room_id, name)
        return room_id

    # ---------------- rendering

    def render_fields(self, fields, level):
        """A JSON object as a colour-coded key/value block."""
        icon, colour = LEVELS.get((level or "").lower(), ("", None))
        lines, html = [], []

        for key, value in fields.items():
            if value is None or value == "":
                continue
            text = value if isinstance(value, str) else json.dumps(value, ensure_ascii=False)
            lines.append(f"{key}: {text}")
            html.append(
                f'<font color="{FIELD_COLOUR}">{escape(str(key))}</font> '
                f'<font color="{VALUE_COLOUR}">{escape(text)}</font>'
            )

        body = "\n".join(lines)
        rendered = "<br/>".join(html)
        if icon:
            body = f"{icon} {body}"
            rendered = f'<font color="{colour}">{icon}</font> {rendered}'
        return body, rendered

    def render(self, message, level, fmt):
        """Plain-text body and HTML rendering for one line.

        Both are produced because a client that cannot render HTML shows the
        body verbatim, so it has to stand on its own rather than be a stripped
        version of the markup.
        """
        icon, colour = LEVELS.get((level or "").lower(), ("", None))
        prefix = f"{icon} " if icon else ""

        if fmt == "code":
            body = f"{prefix}{message}"
            html = f"<pre><code>{escape(message)}</code></pre>"
        elif fmt == "html":
            # Passed through: Synapse and the clients sanitise it, so the
            # worst a producer can do is have its markup dropped.
            body = message
            html = message
        else:
            body = f"{prefix}{message}"
            html = escape(message).replace("\n", "<br/>")

        if fmt != "html":
            # The whole line takes the level's colour, not just the icon: at a
            # glance a room should read as a column of severity, and a red
            # marker in front of grey text does not do that.
            if colour:
                html = f'<font color="{colour}">{prefix}{html}</font>'
            elif prefix:
                html = prefix + html

        return body, html

    async def emit(self, name, message, level=None, fmt="text", timestamp=None,
                   msgtype=None, fields=None):
        async with self.lock:
            room_id = await self.room_for(name)
            if fmt == "fields":
                body, html = self.render_fields(fields or {}, level)
                if message:
                    plain, marked = self.render(message, level, "text")
                    body = f"{plain}\n{body}"
                    html = f"{marked}<br/>{html}"
            else:
                body, html = self.render(message, level, fmt)
            result = await self.matrix.send_html(
                room_id, body, html, timestamp=timestamp,
                msgtype=msgtype or self.cfg["msgtype"],
            )
            return room_id, result.get("event_id")


# --------------------------------------------------------------------------- http


def authorised(request, token):
    supplied = request.headers.get("Authorization", "")
    if supplied.startswith("Bearer "):
        supplied = supplied[7:]
    else:
        supplied = request.query.get("token", "")
    # Constant time, so the endpoint cannot be used to guess the token one
    # character at a time.
    return hmac.compare_digest(supplied, token)


def make_app(service, token):
    routes = web.RouteTableDef()

    @routes.get("/health")
    async def health(request):
        return web.json_response({"status": "ok"})

    @routes.get("/rooms")
    async def rooms(request):
        if not authorised(request, token):
            return web.json_response({"error": "unauthorised"}, status=401)
        rows = service.db.execute(
            "SELECT name, room_id, at FROM rooms ORDER BY name"
        ).fetchall()
        return web.json_response(
            {"rooms": [{"name": n, "room_id": r, "created": a} for n, r, a in rows]}
        )

    @routes.post("/log/{name}")
    async def post_log(request):
        if not authorised(request, token):
            return web.json_response({"error": "unauthorised"}, status=401)

        name = request.match_info["name"].strip()
        if not name:
            return web.json_response({"error": "empty log name"}, status=400)

        raw = await request.text()
        content_type = (request.headers.get("Content-Type") or "").split(";")[0]

        level = request.query.get("level")
        fmt = request.query.get("format", "text")
        timestamp = None
        msgtype = None

        if content_type == "application/json":
            try:
                payload = json.loads(raw)
            except ValueError as exc:
                return web.json_response({"error": f"bad json: {exc}"}, status=400)
            if not isinstance(payload, dict):
                return web.json_response({"error": "json body must be an object"},
                                         status=400)
            message = payload.get("message")
            if message is None and not payload.get("fields"):
                return web.json_response(
                    {"error": "missing 'message' (or 'fields')"}, status=400
                )
            message = "" if message is None else str(message)
            level = payload.get("level", level)
            fmt = payload.get("format", fmt)
            timestamp = payload.get("ts")
            msgtype = payload.get("msgtype")
            fields = payload.get("fields")
        else:
            message = raw
            fields = None

        if not message.strip() and not fields:
            return web.json_response({"error": "empty message"}, status=400)
        if fmt not in ("text", "code", "html", "fields"):
            return web.json_response(
                {"error": f"format must be text, code, html or fields (got {fmt!r})"},
                status=400,
            )
        if len(message) > service.cfg["maxMessageChars"]:
            message = message[: service.cfg["maxMessageChars"]] + "\n… (truncated)"

        try:
            room_id, event_id = await service.emit(
                name, message, level=level, fmt=fmt, timestamp=timestamp,
                msgtype=msgtype, fields=fields,
            )
        except Exception as exc:
            log.error("could not post to %r: %s", name, exc)
            return web.json_response({"error": str(exc)}, status=502)

        return web.json_response({"room_id": room_id, "event_id": event_id})

    app = web.Application(client_max_size=service.cfg["maxBodyBytes"])
    app.add_routes(routes)
    return app


# --------------------------------------------------------------------------- main


async def run(cfg):
    db = open_state(cfg["statePath"])

    async with aiohttp.ClientSession() as session:
        matrix = await Matrix.login(
            session, cfg["homeserver"], cfg["login"], cfg["password"]
        )
        log.info("logged in as %s", matrix.user_id)

        service = LogService(cfg, db, matrix)

        # Repair rooms made before owners were given power level 100.
        for (room_id,) in db.execute("SELECT room_id FROM rooms").fetchall():
            try:
                levels = await matrix.get_power_levels(room_id)
                users = levels.setdefault("users", {})
                if all(users.get(o) == 100 for o in cfg["owners"]):
                    continue
                for owner in cfg["owners"]:
                    users[owner] = 100
                await matrix.set_power_levels(room_id, levels)
            except Exception as exc:
                log.error("could not set power levels in %s: %s", room_id, exc)

        runner = web.AppRunner(make_app(service, cfg["token"]))
        await runner.setup()
        site = web.TCPSite(runner, cfg["bind"], cfg["port"])
        await site.start()
        log.info("listening on %s:%d", cfg["bind"], cfg["port"])

        await asyncio.Event().wait()


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--config", required=True)
    args = parser.parse_args()

    logging.basicConfig(format="%(levelname)s %(message)s", level=logging.INFO,
                        stream=sys.stdout)
    try:
        asyncio.run(run(json.load(open(args.config))))
    except KeyboardInterrupt:
        return 0
    return 0


if __name__ == "__main__":
    sys.exit(main())
''
