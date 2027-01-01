"""Use the same Nextcloud lists and version checks in the Nixup shell."""

import argparse
import asyncio
import json
from pathlib import Path
import sys

import aiohttp
import nextcloud_api as dav
from tasks import Changed, Tasks


async def run(tasks, args):
    if args.action == "lists":
        return [{"id": k, "name": cal["name"], "writable": cal["writable"]}
                for k, cal in (await tasks.lists()).items()]
    view = await tasks.view(args.list)
    if args.list and view["selected"] != args.list:
        raise Changed
    if args.action == "list":
        return view
    await tasks.change(args.list, args.action, args.id, args.title)
    return {"saved": True}


async def main():
    cli = argparse.ArgumentParser(prog="logos-tasks", description=__doc__)
    commands = cli.add_subparsers(dest="action", required=True)
    commands.add_parser("lists")
    commands.add_parser("list").add_argument("list", nargs="?", default="")
    cli.set_defaults(title="", id="")
    for action in ("add", "edit", "complete", "reopen", "delete"):
        command = commands.add_parser(action)
        command.add_argument("list", help="list id from lists")
        if action != "add":
            command.add_argument("id", help="task version from list")
        if action in ("add", "edit"):
            command.add_argument("title")
    args = cli.parse_args()
    config = json.loads(Path("/etc/logos-tasks/account.json").read_text())
    password = Path(config["passwordFile"]).read_text().rstrip("\r\n")
    async with aiohttp.ClientSession() as session:
        cloud = dav.Nextcloud(session, config["url"].rstrip("/").removesuffix("/remote.php/dav"),
                              config["userName"], password)
        async with asyncio.timeout(20):
            result = await run(Tasks(cloud), args)
        print(json.dumps(result, ensure_ascii=False, indent=2))


if __name__ == "__main__":
    try:
        asyncio.run(main())
    except (Changed, dav.NextcloudError, TimeoutError, PermissionError, ValueError, OSError) as exc:
        if isinstance(exc, Changed) or getattr(exc, "status", None) in (404, 412):
            sys.exit("List or task changed. Refresh before retrying.")
        if isinstance(exc, PermissionError):
            sys.exit("Check list permissions and access to the Nixup credential.")
        sys.exit("Cannot confirm the operation. Check the connection and refresh before retrying.")
