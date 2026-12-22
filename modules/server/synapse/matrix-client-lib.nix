# matrix-client-lib — shared Python code for talking to Matrix.
#
# Just enough of the Matrix API for a bot that logs in as a normal user and
# only makes outgoing requests. Copied in as matrix_client.py by its users.
# Inside this Nix string, '' is written ''' and ${ is written ''${.
{ pkgs }:

pkgs.writeText "matrix_client.py" ''
#!/usr/bin/env python3
"""Just enough of the Matrix client-server API for a bridge, over outbound
requests only.

Shared by the bridges written here. The RSS bridge logs in as an ordinary
user and only ever dials out, which works from anywhere and needs no
registration file. The appservices (GitHub, SMS) use it with their token and
?user_id= (a Puppet subclass of their own) to speak as their users; the SMS
bridge is also called by Synapse, at this host's tailnet address, since the
Docker network's address for the host is not knowable from the configuration.
"""

import asyncio
import logging
import time
import urllib.parse

import aiohttp

log = logging.getLogger("matrix")


class Matrix:
    """Just enough of the client-server API, over outbound requests only."""

    def __init__(self, session, homeserver, user_id, token):
        self.session = session
        self.homeserver = homeserver.rstrip("/")
        self.user_id = user_id
        self.token = token
        self._txn = int(time.time() * 1000)

    @classmethod
    async def login(cls, session, homeserver, localpart, password, attempts=6):
        url = f"{homeserver.rstrip('/')}/_matrix/client/v3/login"
        body = {
            "type": "m.login.password",
            "identifier": {"type": "m.id.user", "user": localpart},
            "password": password,
        }

        for attempt in range(attempts):
            async with session.post(url, json=body) as response:
                data = await response.json()
                if response.status == 200:
                    return cls(session, homeserver, data["user_id"], data["access_token"])

                # Synapse rate-limits login per account, and a bridge that
                # exits here restarts and tries again immediately — which is
                # what turns one transient failure into a loop that keeps the
                # account locked out long after the original fault is fixed.
                # Waiting the interval Synapse asks for breaks that cycle.
                if data.get("errcode") == "M_LIMIT_EXCEEDED":
                    delay = data.get("retry_after_ms", 5000) / 1000 + 1
                    log.warning("login rate-limited, waiting %.0fs (attempt %d/%d)",
                                delay, attempt + 1, attempts)
                    await asyncio.sleep(delay)
                    continue

                raise SystemExit(
                    f"Matrix login failed for {localpart}: {data.get('errcode')} "
                    f"{data.get('error')}"
                )

        raise SystemExit(
            f"Matrix login for {localpart} still rate-limited after {attempts} attempts. "
            f"Something is restarting this bridge in a loop; check the journal."
        )

    def _url(self, path, **params):
        query = "?" + urllib.parse.urlencode(params) if params else ""
        return f"{self.homeserver}/_matrix/client/v3/{path}{query}"

    @property
    def _headers(self):
        return {"Authorization": f"Bearer {self.token}"}

    async def _request(self, method, path, *, json_body=None, http_timeout=60, **params):
        # Named http_timeout, not timeout: /sync takes its own `timeout` query
        # parameter, and the two collided into "got multiple values for
        # keyword argument 'timeout'".
        async with self.session.request(
            method, self._url(path, **params), json=json_body,
            headers=self._headers, timeout=aiohttp.ClientTimeout(total=http_timeout),
        ) as response:
            data = await response.json()
            if response.status != 200:
                raise RuntimeError(f"{method} {path}: {data.get('errcode')} {data.get('error')}")
            return data

    def next_txn(self):
        self._txn += 1
        return str(self._txn)

    async def create_room(self, name, invite):
        return (await self._request("POST", "createRoom", json_body={
            "name": name,
            "preset": "private_chat",
            "invite": invite,
            "is_direct": False,
            # Without this the bot is the only administrator, because it
            # created the room — leaving the actual humans on power level 0,
            # unable to rename the room or change any of its settings.
            "power_level_content_override": {
                "users": {self.user_id: 100, **{u: 100 for u in invite}},
            },
            # Encryption is deliberately absent. The bridge would have to
            # implement E2EE to post into its own rooms, and the plaintext is
            # already on a phone and a server that both hold it unencrypted.
        }))["room_id"]

    async def send_text(self, room_id, body, timestamp=None):
        params = {}
        if timestamp is not None:
            # Backfilled messages keep the time the SMS actually arrived, so a
            # thread does not appear as if it all happened at startup.
            params["ts"] = timestamp
        return await self._request(
            "PUT", f"rooms/{urllib.parse.quote(room_id)}/send/m.room.message/{self.next_txn()}",
            json_body={"msgtype": "m.text", "body": body}, **params,
        )

    async def send_html(self, room_id, body, formatted, timestamp=None,
                        msgtype="m.text"):
        """Send with an HTML rendering alongside the plain-text fallback.

        `body` is what a client that cannot render HTML shows, so it has to
        stand on its own rather than being a stripped version of the markup.
        """
        params = {}
        if timestamp is not None:
            params["ts"] = timestamp
        return await self._request(
            "PUT", f"rooms/{urllib.parse.quote(room_id)}/send/m.room.message/{self.next_txn()}",
            json_body={
                # m.notice for anything automated: clients treat it as output
                # from a program rather than a person, so it does not raise
                # the same notifications. m.text for anything a human wrote.
                "msgtype": msgtype,
                "body": body,
                "format": "org.matrix.custom.html",
                "formatted_body": formatted,
            },
            **params,
        )

    async def upload(self, data, content_type, filename):
        """Put bytes in the media repository and return their mxc:// URI.

        Required for images to appear at all: clients refuse to load remote
        URLs out of a message body, so an `<img src="https://...">` renders as
        nothing. Only mxc:// content, which the homeserver itself serves, is
        displayed.
        """
        url = (f"{self.homeserver}/_matrix/media/v3/upload"
               f"?filename={urllib.parse.quote(filename)}")
        async with self.session.post(
            url, data=data,
            headers={**self._headers, "Content-Type": content_type},
            timeout=aiohttp.ClientTimeout(total=120),
        ) as response:
            body = await response.json()
            if response.status != 200:
                raise RuntimeError(f"upload failed: {body.get('errcode')} {body.get('error')}")
            return body["content_uri"]

    async def send_image(self, room_id, body, mxc, info=None, timestamp=None):
        params = {}
        if timestamp is not None:
            params["ts"] = timestamp
        return await self._request(
            "PUT", f"rooms/{urllib.parse.quote(room_id)}/send/m.room.message/{self.next_txn()}",
            json_body={
                "msgtype": "m.image",
                "body": body,
                "url": mxc,
                "info": info or {},
            },
            **params,
        )

    async def sync(self, since=None, timeout_ms=30000):
        params = {"timeout": timeout_ms, "full_state": "false"}
        if since:
            params["since"] = since
        return await self._request("GET", "sync", http_timeout=timeout_ms / 1000 + 30, **params)

    async def join(self, room_id):
        return await self._request("POST", f"rooms/{urllib.parse.quote(room_id)}/join")

    async def get_power_levels(self, room_id):
        return await self._request(
            "GET", f"rooms/{urllib.parse.quote(room_id)}/state/m.room.power_levels/"
        )

    async def set_power_levels(self, room_id, content):
        return await self._request(
            "PUT", f"rooms/{urllib.parse.quote(room_id)}/state/m.room.power_levels/",
            json_body=content,
        )

    async def get_state_event(self, room_id, event_type, state_key=""):
        """One piece of room state, or None where there is none.

        A room with no name is ordinary rather than exceptional -- a direct
        chat usually has none -- so the 404 that asking for one produces is
        an answer, not a fault.
        """
        try:
            return await self._request(
                "GET",
                f"rooms/{urllib.parse.quote(room_id)}/state/"
                f"{urllib.parse.quote(event_type)}/{urllib.parse.quote(state_key)}",
            )
        except RuntimeError as error:
            # _request turns any non-200 into a RuntimeError carrying the
            # errcode, so that is what there is to match on.
            if "M_NOT_FOUND" in str(error):
                return None
            raise

    async def redact(self, room_id, event_id, reason=None):
        body = {"reason": reason} if reason else {}
        return await self._request(
            "PUT",
            f"rooms/{urllib.parse.quote(room_id)}/redact/"
            f"{urllib.parse.quote(event_id)}/{self.next_txn()}",
            json_body=body,
        )
''
