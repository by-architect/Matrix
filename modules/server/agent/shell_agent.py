"""Run the assistant loop and its local commands inside OpenShell only."""

import argparse
import asyncio
import collections
import fcntl
import json
import logging
import os
from pathlib import Path
import signal
import sys

import aiohttp
from aiohttp import web

from agent import Agent, AskUser, LimitReached, LLMError, MAX_TOOL_CHARS
from assistant_client import ShellClient


async def run_command(argv, timeout=250):
    if (not isinstance(argv, list) or not argv or not argv[0]
            or not all(isinstance(arg, str) and "\x00" not in arg for arg in argv)):
        return "ERROR: supply a non-empty array of command arguments."
    try:
        process = await asyncio.create_subprocess_exec(
            *argv, start_new_session=True, stdin=asyncio.subprocess.DEVNULL,
            stdout=asyncio.subprocess.PIPE, stderr=asyncio.subprocess.STDOUT)
    except OSError as error:
        return f"ERROR: {error}"

    # Drain both output streams even after the preview is full. A large
    # transfer should finish without filling memory or getting SIGPIPE.
    output = bytearray()
    try:
        async with asyncio.timeout(timeout):
            while chunk := await process.stdout.read(16384):
                output.extend(chunk[:max(0, MAX_TOOL_CHARS + 1 - len(output))])
            code = await process.wait()
    except (TimeoutError, asyncio.CancelledError) as error:
        try:
            os.killpg(process.pid, signal.SIGKILL)
        except ProcessLookupError:
            pass
        except PermissionError:
            # Some sandboxes only allow signalling a direct child.
            if process.returncode is None:
                process.kill()
        try:
            await asyncio.wait_for(process.communicate(), 2)
        except TimeoutError:
            pass  # a grandchild can still hold the output pipe open
        if isinstance(error, asyncio.CancelledError):
            raise
        raise AskUser("The command timed out. Check for changes before repeating it.")
    text = output[:MAX_TOOL_CHARS].decode(errors="replace")
    if len(output) > MAX_TOOL_CHARS:
        text += "\n[output shortened]"
    if code == 2 and os.path.basename(argv[0]) in ("files", "logos", "mpc"):
        raise AskUser(text.strip())
    return f"exit {code}\n{text}"


def application(agent):
    # A voice follow-up or reset must wait for the turn it refers to.
    locks = collections.defaultdict(asyncio.Lock)

    async def handle(request):
        body = await request.json()
        conversation = body["conversation"]
        async with locks[conversation]:
            try:
                if request.path == "/reset":
                    await agent.reset(conversation)
                    answer = "Conversation cleared."
                else:
                    answer = await agent.ask(conversation, body["text"])
            except LimitReached as limit:
                headers = {"Retry-After": str(limit.retry_after)} if limit.reset_known else {}
                return web.Response(status=429, headers=headers)
            except (LLMError, TimeoutError) as error:
                logging.warning("Assistant stopped: %s", error)
                return web.Response(status=502)
            return web.json_response({"answer": answer})

    app = web.Application()
    app.router.add_post("/ask", handle)
    app.router.add_post("/reset", handle)
    return app


async def main(config, args):
    state = Path(config["state"])
    socket = str(state / "assistant.sock")
    if args.action in ("ask", "reset"):
        client = ShellClient(socket, config["httpTimeout"])
        answer = await client.request(args.action, "terminal", " ".join(args.text or []))
        print("".join(c for c in answer if c.isprintable() or c in "\n\t"))
        return
    connector = aiohttp.UnixConnector(path=config["toolsSocket"])
    async with aiohttp.ClientSession(connector=connector) as session:
        agent = Agent(session, config, state / "history", command=run_command)
        if args.action == "tools":
            for tool in await agent.tools():
                print(tool["function"]["name"])
            return
        if args.action == "call":
            result = await agent.call_tool(args.name, args.arguments)
            print("".join(c for c in result if c.isprintable() or c in "\n\t"))
            if result.startswith("ERROR:"):
                sys.exit(1)
            return
        # UnixSite replaces stale sockets. A second manual 'serve' must
        # never replace the socket of a worker that is still running.
        lock = (state / "worker.lock").open("a")
        try:
            fcntl.flock(lock, fcntl.LOCK_EX | fcntl.LOCK_NB)
        except BlockingIOError:
            sys.exit("The assistant is already running.")
        runner = web.AppRunner(application(agent), access_log=None, handler_cancellation=True)
        await runner.setup()
        try:
            # The host directory has the setgid bit and a private group
            # shared only with the two front ends. History stays owner-only.
            await web.UnixSite(runner, socket).start()
            os.chmod(socket, 0o660)
            await asyncio.Event().wait()
        finally:
            await runner.cleanup()
            lock.close()


if __name__ == "__main__":
    os.umask(0o077)
    parser = argparse.ArgumentParser(prog="assistant")
    parser.add_argument("config", help=argparse.SUPPRESS)
    actions = parser.add_subparsers(dest="action", required=True)
    actions.add_parser("serve", help="Start the worker (managed by OpenShell)")
    actions.add_parser("ask", help="Ask in the terminal conversation").add_argument("text", nargs="+")
    actions.add_parser("reset", help="Clear the terminal conversation").set_defaults(text=[])
    actions.add_parser("tools", help="List available tools")
    call = actions.add_parser("call", help="Call a tool directly")
    call.add_argument("name")
    call.add_argument("arguments", nargs="?", default="{}", help="Arguments as a JSON object")
    args = parser.parse_args()
    try:
        asyncio.run(main(json.loads(Path(args.config).read_text()), args))
    except LimitReached as limit:
        until = f" until {limit.reset_text()}" if limit.reset_known else ""
        sys.exit(f"Claude limit reached{until}. Stopped without retrying. Check any earlier actions.")
    except (AskUser, LLMError, TimeoutError) as error:
        sys.exit(str(error) or "Time limit reached. Check earlier actions before repeating them.")
