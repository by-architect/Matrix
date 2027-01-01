"""Separate, unprivileged loopback endpoint for the Logos search field."""

import asyncio
import os
import secrets
import socket

from aiohttp import web
from pairing import pairing
from dial import ADDRESS, PACKET, STATE, peer_uid


def submit(packet):
    with socket.socket(socket.AF_UNIX, socket.SOCK_SEQPACKET) as sock:
        sock.settimeout(10)
        sock.connect(ADDRESS)
        if peer_uid(sock) != 0:
            raise PermissionError
        sock.sendall(packet)
        return sock.recv(32).decode("ascii")


def endpoint(token):
    lock = asyncio.Lock()

    async def handle(request):
        if not secrets.compare_digest(request.headers.get("Authorization", "").encode(), b"Bearer " + token.encode()):
            raise web.HTTPForbidden()
        if lock.locked():
            raise web.HTTPTooManyRequests()
        async with lock:
            try:
                async with asyncio.timeout(3):
                    packet = await request.read()
                if not PACKET.fullmatch(packet):
                    raise web.HTTPBadRequest()
                result = await asyncio.to_thread(submit, packet)
                return web.json_response({"result": result}, headers={"Cache-Control": "no-store"})
            except OSError:
                raise web.HTTPServiceUnavailable() from None

    return handle


if __name__ == "__main__":
    os.umask(0o077)
    context, capability = pairing(STATE)
    app = web.Application(client_max_size=80)
    app.router.add_post("/contact", endpoint(capability))
    web.run_app(app, host="127.0.0.1", port=18762, ssl_context=context, access_log=None)
