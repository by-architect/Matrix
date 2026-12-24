"""The only long-running command inside the planner shell."""

import json
import os
from pathlib import Path
import socket
import subprocess
import sys
import tempfile
import time

SOCKET = "/sandbox/.planner/planner.sock"
SKILL = Path("/sandbox/.codex/skills/plan-inbox/SKILL.md")


def request(op, **fields):
    with socket.socket(socket.AF_UNIX) as connection:
        connection.settimeout(135)
        connection.connect(SOCKET)
        data = json.dumps(dict(op=op, **fields), ensure_ascii=False).encode() + b"\n"
        if len(data) > 65536:
            raise ValueError("Oversized planner response")
        connection.sendall(data)
        with connection.makefile("rb") as stream:
            reply = json.loads(stream.readline())
    if "error" in reply:
        raise ValueError("Planner request rejected")
    return reply["output"]


def classify(payload, skill, schema):
    # Private input travels on stdin. Do not put it in process arguments or logs.
    prompt = skill + "\n\nInput data follows.\n" + json.dumps(payload, ensure_ascii=False)
    with tempfile.TemporaryDirectory() as folder:
        output = Path(folder) / "result.json"
        subprocess.run([
            "codex", "--no-daemon", "exec", "--ephemeral", "--skip-git-repo-check",
            "--ignore-user-config", "--no-subagents", "--disable", "shell_tool",
            "--sandbox", "read-only", "-c", 'web_search="disabled"',
            "-c", 'model_reasoning_effort="low"', "--output-schema", schema,
            "--output-last-message", str(output), "-",
        ], input=prompt.encode(), stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL,
            # Use the system provider settings and keep each run's local files private to it.
            env=dict(os.environ, CODEX_HOME=folder), cwd=folder, timeout=180, check=True)
        return json.loads(output.read_text(encoding="utf-8"))


def run(schema):
    while True:
        try:
            job = request("next")
            if not job:
                continue
            try:
                skill = SKILL.read_text(encoding="utf-8")
                result = classify(job["input"], skill, schema)
            except (OSError, subprocess.SubprocessError, ValueError):
                request("retry", lease=job["lease"])
                continue
            request("result", lease=job["lease"], result=result)
        except (OSError, ValueError, KeyError):
            # A dropped reply might follow a successful write. Only the host
            # can decide if this item needs another attempt.
            time.sleep(10)


if __name__ == "__main__":
    if not sys.argv[2:]:
        run(sys.argv[1])
    elif sys.argv[2:] in (["status"], ["retry-failed"]):
        try:
            print(json.dumps(request(sys.argv[2].replace("-", "_")), indent=2))
        except (OSError, ValueError):
            sys.exit("Cannot reach the planner. Check matrix-server-agent-tools on the host.")
    else:
        sys.exit("Usage: planner status | retry-failed")
