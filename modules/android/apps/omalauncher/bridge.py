"""Local HTTPS endpoint for Omalauncher. Runs as a Nixup DynamicUser."""

import asyncio
from datetime import datetime, timedelta, timezone
from ipaddress import ip_address
import json
import os
from pathlib import Path
import secrets
import ssl
from xml.etree.ElementTree import ParseError

import aiohttp
from aiohttp import web
from cryptography import x509
from cryptography.hazmat.primitives import hashes, serialization
from cryptography.hazmat.primitives.asymmetric import ec

import nextcloud_api as dav
from tasks import Changed, Tasks

STATE = Path("/var/lib/logos-tasks")


def private_file(path, data):
    temp = path.with_suffix(".new")
    temp.write_bytes(data)
    temp.replace(path)


def pairing(state):
    # Keep the same pairing across restarts. The OWL client pins this certificate
    # before sending its local capability, even if another app grabs the port.
    pem = state / "local.pem"
    pair = state / "pair"
    if not pem.exists() or not pair.exists():
        key = ec.generate_private_key(ec.SECP256R1())
        name = x509.Name([x509.NameAttribute(x509.NameOID.COMMON_NAME, "Logos tasks")])
        now = datetime.now(timezone.utc)
        cert = (x509.CertificateBuilder().subject_name(name).issuer_name(name)
                .public_key(key.public_key()).serial_number(x509.random_serial_number())
                .not_valid_before(now - timedelta(days=1)).not_valid_after(now + timedelta(days=3650))
                .add_extension(x509.SubjectAlternativeName([x509.IPAddress(ip_address("127.0.0.1"))]), False)
                .sign(key, hashes.SHA256()))
        private_file(pem, cert.public_bytes(serialization.Encoding.PEM) + key.private_bytes(
            serialization.Encoding.PEM, serialization.PrivateFormat.PKCS8, serialization.NoEncryption()))
        pin = cert.fingerprint(hashes.SHA256()).hex()
        private_file(pair, f"{pin} {secrets.token_hex(32)}".encode())
    context = ssl.SSLContext(ssl.PROTOCOL_TLS_SERVER)
    context.load_cert_chain(pem)
    return context, pair.read_text().split()[1]


def endpoint(tasks, token):
    lock = asyncio.Lock()

    async def handle(request):
        if not secrets.compare_digest(request.headers.get("Authorization", "").encode(), b"Bearer " + token.encode()):
            raise web.HTTPForbidden()
        try:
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
        except (ValueError, KeyError):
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
    password = (Path(os.environ["CREDENTIALS_DIRECTORY"]) / "caldav").read_text().rstrip("\r\n")
    session = aiohttp.ClientSession()
    cloud = dav.Nextcloud(session, config["url"].rstrip("/").removesuffix("/remote.php/dav"),
                          config["userName"], password)
    handler = endpoint(Tasks(cloud), token)
    app = web.Application(client_max_size=16384)
    app.router.add_get("/tasks", handler, allow_head=False)
    app.router.add_post("/tasks", handler)
    app.on_cleanup.append(lambda _: session.close())
    return app


if __name__ == "__main__":
    os.umask(0o077)
    context, capability = pairing(STATE)
    web.run_app(application(capability), host="127.0.0.1", port=18761, ssl_context=context, access_log=None)
