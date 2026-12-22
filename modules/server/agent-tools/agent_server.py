#!/usr/bin/env python3
"""The tools the agent can call, served over MCP.

MCP (the Model Context Protocol) is how an agent learns which tools exist and
calls them. The agent behind the Matrix assistant room and the voice service
(modules/server/agent) speaks it as a client, so a tool written here shows up
there; Claude Code on another machine can use it too, with the token.

This is the "streamable HTTP" transport reduced to what a tool server needs:
one URL, JSON-RPC 2.0 in a POST, a JSON answer back. No sessions, so a restart
of this program is invisible to its clients -- a session id it no longer knew
would make every later call fail until the client itself was restarted. No
server-to-client stream either (a GET is answered 405, which the protocol
allows): a tool server has nothing to say that was not asked.

The tools themselves live in group modules (tools_*.py), each switched on by
the module that owns the thing it reaches: Nextcloud's tools by the nextcloud
module, the chat tools by synapse, the web and GitHub tools by agent-tools
itself. Every group gets the same small API: `register(registry, config,
context)`.

Security, in the order a request meets it: the port is on the tailnet address
only, a request carrying an Origin header (a browser) is refused, and every
request needs the bearer token from `tokenFile`, which only this program and
the services it is handed to (systemd's LoadCredential) hold.
"""

import argparse
import asyncio
import hmac
import importlib
import json
import logging
import os
import sys
import time

import aiohttp
from aiohttp import web

# The group modules, and agent_common which they all share, sit next to this
# file. Put first on the path before importing it.
sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))

from agent_common import ChoiceRequired, ModelLimit, ToolError, assistant_request  # noqa: E402

log = logging.getLogger("agent-tools")

# Newest first. A client asking for one of these gets it back; anything else
# gets the newest, and the client decides whether it can live with that.
PROTOCOL_VERSIONS = ["2025-06-18", "2025-03-26", "2024-11-05"]

INSTRUCTIONS = """\
Tools for the user's chats (every WhatsApp, Signal, SMS, Discord and email
conversation is a Matrix room), their Nextcloud (calendar, tasks, contacts,
files), GitHub, music and the web. Ask for little: a date range, a room, a
search word. Lists are cut to the first results and say so, so narrow the
question instead of asking for everything. Times are in the user's time zone.
Anything that sends or deletes is done only when the user plainly asked for it
in this conversation."""


class Tool:
    def __init__(self, name, description, properties, required, handler,
                 timeout, read_only, destructive):
        self.name = name
        # A string, or a function returning one: a description that names
        # what is there now (the task tags) is made when the list is asked for.
        self._description = description
        self.input_schema = {
            "type": "object",
            "properties": properties,
            "required": list(required),
        }
        self.handler = handler
        self.timeout = timeout
        self.read_only = read_only
        self.destructive = destructive

    @property
    def description(self):
        if callable(self._description):
            try:
                return self._description()
            except Exception:  # noqa: BLE001 -- a listing must not fail over a hint
                log.exception("the description of %s failed", self.name)
                return ""
        return self._description

    def listing(self):
        schema, description = self.input_schema, self.description
        if assistant_request.get() and self.name in ("cloud_files", "cloud_api"):
            properties = dict(schema["properties"])
            if self.name == "cloud_files":
                description = ("List or read Nextcloud user files, write a new text file, create a folder, "
                               "or copy a single file to a new dest. Existing files cannot be replaced.")
                properties["op"] = {"type": "string", "enum": ["list", "read", "mkdir", "write", "copy"]}
                properties["dest"] = {"type": "string", "description": "New path for a copy"}
                properties.pop("with")
                properties.pop("read_only")
            else:
                description = ("Read Nextcloud app data via OCS GET or calendar and address book data "
                               "via DAV. Use the dedicated tools for files and changes.")
                properties["method"] = {"type": "string", "enum": ["GET", "PROPFIND", "REPORT"]}
                properties.pop("data")
            schema = dict(schema, properties=properties)
        return {
            "name": self.name,
            "description": description,
            "inputSchema": schema,
            "annotations": {
                "readOnlyHint": self.read_only,
                "destructiveHint": self.destructive,
            },
        }


class Registry:
    """Every tool this server offers, by name."""

    def __init__(self, enabled=None):
        self.tools = {}
        # None: everything a group registers. A set: only those names, which
        # is how a module's per-tool switches reach here.
        self.enabled = enabled

    def tool(self, name, description, properties=None, required=(),
             timeout=60, read_only=True, destructive=False):
        def register(handler):
            if self.enabled is not None and name not in self.enabled:
                return handler
            if name in self.tools:
                raise SystemExit(f"two groups both register a tool called {name}")
            self.tools[name] = Tool(name, description, properties or {}, required,
                                    handler, timeout, read_only, destructive)
            return handler
        return register


class Context:
    """What every group shares: one HTTP session, the state folder, a way to
    run something for as long as the server runs, and `shared`, where a group
    leaves what another may use (Nextcloud's files, for the chat tools to save
    an attachment into)."""

    def __init__(self, config):
        self.config = config
        self.state_dir = config["stateDir"]
        self.timezone = config.get("timezone", "UTC")
        self.session = None
        self.shared = {}
        self._background = []
        self._started = []

    def background(self, factory):
        """Run `factory()` (a coroutine function) once the server is up."""
        self._background.append(factory)

    def reader(self):
        """What turns a file into text (file_reader.py), made on first use."""
        if "reader" not in self.shared:
            import file_reader  # noqa: PLC0415 -- beside this file, on the path above
            self.shared["reader"] = file_reader.Reader(self.config.get("reader") or {}, self)
        return self.shared["reader"]

    async def start(self):
        self.session = aiohttp.ClientSession()
        for factory in self._background:
            self._started.append(asyncio.create_task(factory()))

    async def stop(self):
        for task in self._started:
            task.cancel()
        if self.session:
            await self.session.close()


# ---------------------------------------------------------------------------
# JSON-RPC
# ---------------------------------------------------------------------------


def rpc_error(ident, code, message):
    return {"jsonrpc": "2.0", "id": ident, "error": {"code": code, "message": message}}


def rpc_result(ident, result):
    return {"jsonrpc": "2.0", "id": ident, "result": result}


def summarize(arguments):
    """Arguments as one short log line. Message bodies stay out of the log."""
    shown = {}
    for key, value in (arguments or {}).items():
        if key in ("text", "body", "content", "message"):
            shown[key] = f"<{len(str(value))} chars>"
        else:
            shown[key] = value
    text = json.dumps(shown, ensure_ascii=False, default=str)
    return text if len(text) <= 300 else text[:297] + "..."


class Server:
    def __init__(self, registry, context, token):
        self.registry = registry
        self.context = context
        self.token = token

    def available(self):
        # Use the sandbox gh with its own OpenShell sign-in. Never run
        # caller-supplied command arguments under the tool server account.
        if assistant_request.get():
            return {k: v for k, v in self.registry.tools.items() if k != "github_cli"}
        return self.registry.tools

    async def call_tool(self, name, arguments):
        tool = self.available().get(name)
        if tool is None:
            available = ", ".join(sorted(self.available()))
            return {"content": [{"type": "text", "text":
                    f"There is no tool called {name}. Available: {available}"}],
                    "isError": True}
        if not isinstance(arguments, dict):
            arguments = {}

        started = time.monotonic()
        meta = {}
        try:
            text = await asyncio.wait_for(tool.handler(arguments), tool.timeout)
            error = False
        except ToolError as problem:
            text, error = str(problem), True
            if isinstance(problem, ChoiceRequired):
                meta["matrix/ask"] = True
            if isinstance(problem, ModelLimit):
                meta["matrix/limit"] = problem.retry_after
        except asyncio.TimeoutError:
            text, error = (f"{name} did not finish within {tool.timeout} seconds. "
                           "Check earlier actions before repeating them."), True
            meta["matrix/ask"] = True
        except Exception as problem:  # noqa: BLE001 -- reported, not hidden
            log.exception("%s failed", name)
            text, error = f"{name} failed: {problem.__class__.__name__}: {problem}", True

        log.info("%s %s %s in %.1fs", "FAIL" if error else "ok", name,
                 "" if assistant_request.get() else summarize(arguments), time.monotonic() - started)
        return {"content": [{"type": "text", "text": str(text)}], "isError": error, "_meta": meta}

    async def answer(self, message):
        """One request in, one response out (None for a notification)."""
        if not isinstance(message, dict) or message.get("jsonrpc") != "2.0":
            return rpc_error(None, -32600, "not a JSON-RPC 2.0 message")
        if "method" not in message:
            return None  # a client's answer to something we never asked
        method = message["method"]
        ident = message.get("id")
        params = message.get("params") or {}

        if ident is None:
            # Notifications (initialized, cancelled) need nothing back.
            return None

        if method == "initialize":
            asked = params.get("protocolVersion")
            version = asked if asked in PROTOCOL_VERSIONS else PROTOCOL_VERSIONS[0]
            return rpc_result(ident, {
                "protocolVersion": version,
                "capabilities": {"tools": {"listChanged": False}},
                "serverInfo": {"name": "matrix-agent-tools", "version": "1.0.0"},
                "instructions": INSTRUCTIONS,
            })
        if method == "ping":
            return rpc_result(ident, {})
        if method == "tools/list":
            return rpc_result(ident, {"tools": [
                tool.listing() for _, tool in sorted(self.available().items())
            ]})
        if method == "tools/call":
            return rpc_result(ident, await self.call_tool(
                params.get("name"), params.get("arguments") or {}))
        return rpc_error(ident, -32601, f"method not found: {method}")

    def authorized(self, request):
        header = request.headers.get("Authorization", "")
        if not header.startswith("Bearer "):
            return False
        return hmac.compare_digest(header[7:].strip().encode(), self.token.encode())

    async def handle(self, request):
        # A browser always sends Origin, and nothing that should talk to this
        # does. Refusing it shuts out DNS-rebinding pages before the token
        # is even looked at.
        if request.headers.get("Origin"):
            return web.Response(status=403, text="browsers are not served here")
        if not self.authorized(request):
            return web.Response(status=401, text="missing or wrong token",
                                headers={"WWW-Authenticate": "Bearer"})
        if request.method == "GET":
            # No server-to-client stream: allowed, and what clients expect
            # from a server that only answers.
            return web.Response(status=405, headers={"Allow": "POST"})
        if request.method == "DELETE":
            return web.Response(status=405, headers={"Allow": "POST"})
        return await self.dispatch(request)

    async def dispatch(self, request):
        """Authenticated network clients and the private assistant socket share the registry."""
        try:
            body = await request.json()
        except (ValueError, UnicodeDecodeError):
            return web.json_response(rpc_error(None, -32700, "not JSON"), status=400)

        batch = isinstance(body, list)
        replies = []
        for message in (body if batch else [body]):
            reply = await self.answer(message)
            if reply is not None:
                replies.append(reply)

        if not replies:
            return web.Response(status=202)
        return web.json_response(replies if batch else replies[0],
                                 dumps=lambda o: json.dumps(o, ensure_ascii=False))

    def assistant_app(self, config):
        """Only on the owner-only Unix socket. Keep the model key on the host."""
        async def tools(request):
            token = assistant_request.set(True)
            try:
                return await self.dispatch(request)
            finally:
                assistant_request.reset(token)

        async def complete(request):
            body = await request.json()
            if not isinstance(body, dict) or body.get("model") != config["model"] or body.get("stream"):
                raise web.HTTPBadRequest(text="Use the configured assistant model without streaming.")
            headers = {"Authorization": "Bearer " + config["apiKey"]}
            async with self.context.session.post(
                config["endpoint"], json=body, headers=headers, allow_redirects=False,
                timeout=aiohttp.ClientTimeout(total=config["httpTimeout"]),
            ) as response:
                if response.status == 429:
                    return web.Response(status=429, headers={
                        "Retry-After": response.headers.get("Retry-After", "")})
                if response.status != 200:
                    return web.Response(status=502, text=f"CLIProxyAPI returned {response.status}")
                return web.Response(body=await response.read(), content_type="application/json")

        app = web.Application(client_max_size=16 * 1024 * 1024)
        app.router.add_post("/mcp", tools)
        app.router.add_post("/v1/chat/completions", complete)
        return app


# ---------------------------------------------------------------------------
# Start-up
# ---------------------------------------------------------------------------


def read_token(path):
    try:
        with open(path, encoding="utf-8") as handle:
            token = handle.read().strip()
    except OSError as error:
        raise SystemExit(f"cannot read the token file {path}: {error}")
    if len(token) < 32:
        raise SystemExit(f"the token in {path} is too short to be one this made")
    return token


def build(config):
    enabled = config.get("enabledTools")
    registry = Registry(set(enabled) if enabled is not None else None)
    context = Context(config)
    for group in config.get("groups", []):
        module = importlib.import_module(group["module"])
        module.register(registry, group.get("config", {}), context)
    if not registry.tools:
        raise SystemExit("no tools are switched on; nothing to serve")
    return registry, context


async def run(config):
    registry, context = build(config)
    server = Server(registry, context, read_token(config["tokenFile"]))

    app = web.Application(client_max_size=4 * 1024 * 1024)
    app.router.add_route("*", "/mcp", server.handle)
    app.router.add_get("/health", lambda _request: web.Response(text="ok"))

    await context.start()
    runner = web.AppRunner(app, access_log=None)
    await runner.setup()
    site = web.TCPSite(runner, config["address"], config["port"])
    await site.start()
    assistant = None
    if config.get("assistant"):
        from shell_socket import activation_socket
        assistant = web.AppRunner(server.assistant_app(config["assistant"]), access_log=None)
        await assistant.setup()
        await web.SockSite(assistant, activation_socket("matrix-assistant-tools.socket")).start()
    log.info("serving %d tools on http://%s:%s/mcp: %s", len(registry.tools),
             config["address"], config["port"], ", ".join(sorted(registry.tools)))

    try:
        await asyncio.Event().wait()
    finally:
        if assistant:
            await assistant.cleanup()
        await runner.cleanup()
        await context.stop()


def main():
    parser = argparse.ArgumentParser(description=__doc__.splitlines()[0])
    parser.add_argument("--config", required=True)
    parser.add_argument("--list", action="store_true",
                        help="print the tool list as JSON and exit")
    args = parser.parse_args()

    logging.basicConfig(level=logging.INFO,
                        format="%(asctime)s %(levelname)s %(name)s %(message)s")
    with open(args.config, encoding="utf-8") as handle:
        config = json.load(handle)

    if args.list:
        registry, _ = build(config)
        print(json.dumps([t.listing() for _, t in sorted(registry.tools.items())],
                         indent=1, ensure_ascii=False))
        return

    try:
        asyncio.run(run(config))
    except KeyboardInterrupt:
        pass


if __name__ == "__main__":
    main()
