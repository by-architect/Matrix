"""One request per connection on a private, systemd-managed OpenShell socket."""

import asyncio
import json
import logging
import os
import socket

from agent_common import ToolError


def activation_socket(unit):
    # systemd can pass several sockets to the tool server in any order.
    # By default each descriptor is named after its .socket unit.
    names = os.getenv("LISTEN_FDNAMES", "").split(":")
    if (os.getenv("LISTEN_PID") != str(os.getpid())
            or os.getenv("LISTEN_FDS") != str(len(names)) or names.count(unit) != 1):
        raise RuntimeError(f"Expected one systemd socket named {unit}")
    return socket.socket(fileno=3 + names.index(unit))


async def serve(listener, dispatch, label):
    async def handle(reader, writer):
        try:
            try:
                request = json.loads(await asyncio.wait_for(reader.readline(), 10))
                result = await asyncio.wait_for(dispatch(request), 120)
                response = {"output": result}
            except ToolError as error:
                response = {"error": str(error)}
            except (ValueError, RecursionError):
                response = {"error": f"Invalid or oversized {label} request."}
            except Exception:
                logging.exception("%s request failed", label)
                response = {"error": f"The {label} request failed. Check for changes before retrying."}
            writer.write(json.dumps(response).encode() + b"\n")
            await asyncio.wait_for(writer.drain(), 15)
        except (ConnectionError, TimeoutError):
            pass
        finally:
            writer.close()

    async with await asyncio.start_unix_server(handle, sock=listener) as server:
        await server.serve_forever()
