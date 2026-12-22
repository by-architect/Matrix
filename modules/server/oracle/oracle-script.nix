# oracle-script — the Python program behind oracle (default.nix).
#
# Runs one report task: runs its command, asks the model about the output,
# and posts the answer to the task's room. Started by that task's timer.
# Inside this Nix string '' is written ''' and ${ is written ''${.
{ pkgs }:

pkgs.writeText "oracle.py" ''
#!/usr/bin/env python3
"""Run one oracle task: a command, a prompt, and a room to answer into.

Invoked once per run by the timer for that task, rather than as a daemon with
a schedule of its own. systemd already knows how to run something every month
and how to catch up a run missed while the machine was off, and a unit per
task means one that hangs or fails is visible and re-runnable by name.

The command is the interesting half. A model can only report on what it is
shown, so each task brings its own way of collecting that -- a file, a query,
a script -- and this only decides what to do with the output.
"""

import argparse
import asyncio
import json
import logging
import os
import re
import sys

import aiohttp

from llm_client import ask_once
from matrix_client import Matrix

log = logging.getLogger("oracle")

# Reasoning models emit this around their working, and a report is read by a
# person: qwen3 answers a question about yesterday's errors with several
# paragraphs of deliberation before the answer, and posting that is worse than
# posting nothing. room-analyzer strips the same thing for the same reason.
THINKING = re.compile(r"<think>.*?</think>", re.S)


def collect(task, limit):
    """Run the task's command and return what it printed.

    Failure is deliberately fatal rather than reported into the room. A
    command that cannot run is a broken task, not a finding, and a room full
    of "could not read your calendar" teaches you to ignore the room.
    """
    import subprocess

    result = subprocess.run(
        ["bash", "-c", task["command"]],
        capture_output=True,
        text=True,
        timeout=task["commandTimeout"],
    )

    if result.returncode != 0:
        raise RuntimeError(
            f"command failed ({result.returncode}): "
            f"{result.stderr.strip()[:400] or 'no stderr'}"
        )

    output = result.stdout.strip()
    if not output:
        return ""

    if len(output) > limit:
        # Which end to keep is the task's to say, because it depends on how
        # the command ordered its output: a chat log is chronological and the
        # recent end matters, a list sorted by count puts what matters first.
        # Getting this backwards is not a subtle loss -- it feeds the model
        # precisely the part that does not matter.
        if task["keep"] == "head":
            log.warning("output %d chars, keeping the first %d", len(output), limit)
            output = output[:limit] + "\n[later input truncated]"
        else:
            log.warning("output %d chars, keeping the last %d", len(output), limit)
            output = "[earlier input truncated]\n" + output[-limit:]

    return output


async def ask(session, cfg, task, text):
    """The task's question, asked of whatever is serving it.

    The context window is not set from here, and that is the one thing worth
    knowing about this function. Asking over chat completions, how much of
    `text` the model can actually read is a property of what answers -- the
    model CLIProxyAPI routes to.

    That matters because the failure is silent. A model handed more than it
    can hold does not complain: it keeps one end and answers confidently from
    that. An early version of this reported on a machine full of failed
    backups by discussing a browser console message, because that was all
    that fit. maxInputChars is the guard that remains on this side -- it at
    least says in the log when it has cut something -- so a workspace used
    for reports wants a context window to match it.
    """
    answer = await ask_once(
        session,
        {**cfg, "model": task.get("model") or cfg["model"]},
        task["prompt"],
        text,
    )
    return THINKING.sub("", answer).strip()


def load_rooms(path):
    try:
        with open(path, encoding="utf-8") as handle:
            return json.load(handle)
    except FileNotFoundError:
        return {}


def save_rooms(path, rooms):
    os.makedirs(os.path.dirname(path), exist_ok=True)
    temporary = path + ".tmp"
    with open(temporary, "w", encoding="utf-8") as handle:
        json.dump(rooms, handle, indent=2)
    os.replace(temporary, path)


async def room_for(matrix, cfg, name):
    """The room a task reports into, created on first use.

    Oracle makes its own rooms rather than being pointed at existing ones,
    which is the whole reason it can post at all: a bot cannot invite itself
    into a room somebody else made, but the room it creates is one it is
    already in. The owner is invited, and made an administrator of it.
    """
    rooms = load_rooms(cfg["statePath"])
    if name in rooms:
        return rooms[name]

    room_id = await matrix.create_room(name, [cfg["owner"]])
    rooms[name] = room_id
    save_rooms(cfg["statePath"], rooms)
    log.info("created %s (%s)", name, room_id)
    return room_id


async def run(cfg, task):
    text = collect(task, task["maxInputChars"])
    if not text:
        log.info("%s: command produced nothing, saying nothing", task["name"])
        return

    async with aiohttp.ClientSession() as session:
        answer = await ask(session, cfg, task, text)
        if not answer:
            log.info("%s: no answer", task["name"])
            return

        matrix = await Matrix.login(
            session, cfg["homeserver"], cfg["login"], cfg["password"]
        )
        room_id = await room_for(matrix, cfg, task["room"])

        body = f"{task['title']}\n{cfg['separator']}\n{answer}"
        await matrix.send_text(room_id, body)
        log.info("%s: reported %d chars into %s", task["name"], len(answer), task["room"])


def main():
    parser = argparse.ArgumentParser()
    parser.add_argument("--config", required=True)
    parser.add_argument("--task", required=True)
    args = parser.parse_args()

    logging.basicConfig(
        level=logging.INFO, format="%(asctime)s %(levelname)s %(name)s %(message)s"
    )

    with open(args.config, encoding="utf-8") as handle:
        cfg = json.load(handle)

    task = next((t for t in cfg["tasks"] if t["name"] == args.task), None)
    if task is None:
        log.error("no task called %s", args.task)
        sys.exit(1)

    try:
        asyncio.run(run(cfg, task))
    except Exception as error:
        # Exit non-zero so the failure is the unit's, and shows up in
        # `systemctl --failed` rather than only in a log nobody reads.
        #
        # The type as well as the message: a timeout from aiohttp stringifies
        # to nothing at all, so the log read "ERROR oracle people:" and left
        # the actual cause -- the model taking longer than it was given -- to
        # be guessed at.
        detail = str(error) or error.__class__.__name__
        log.error("%s: %s", args.task, detail)
        sys.exit(1)


if __name__ == "__main__":
    main()
''
