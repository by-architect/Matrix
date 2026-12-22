# workspaces-script — the Python program behind anythingllm's `workspaces`.
#
# Waits for AnythingLLM to answer, creates missing workspaces and updates the
# rest. A slug that comes out different from its name is an error.
# Inside this Nix string, '' is written ''' and ${ is written ''${.
{ pkgs }:

pkgs.writeText "workspaces.py" ''
#!/usr/bin/env python3
"""Make AnythingLLM hold the workspaces this host's modules ask it for.

The modules that ask AnythingLLM anything name a workspace rather than a
model, because a workspace is where AnythingLLM keeps the model, the context
window and the documents. That made the workspaces hand-made state: three
names typed into a UI that nothing in the configuration could see, and a
typo in one of them is a module that gets a 404 for every message it ever
sends.

So they are declared here instead and reconciled on every start. Creating is
idempotent -- an existing workspace is updated in place, never recreated, so
its documents and threads survive.

The one trap worth knowing: AnythingLLM derives the *slug* from the name, and
the slug is what a module sends. They are usually the same; they are not when
the name has anything in it that slugifies differently, and a workspace called
"assistant" whose slug came out "asistant" answers nothing while looking
perfectly correct in the UI. So this checks the slug it actually got and fails
loudly rather than leaving that to be discovered from an empty room.
"""

import json
import sys
import time
import urllib.error
import urllib.request


def request(cfg, method, path, body=None, timeout=60):
    url = cfg["base"].rstrip("/") + path
    data = json.dumps(body).encode() if body is not None else None
    req = urllib.request.Request(
        url, data=data, method=method,
        headers={
            "Authorization": "Bearer " + cfg["apiKey"],
            "Content-Type": "application/json",
        },
    )
    try:
        with urllib.request.urlopen(req, timeout=timeout) as response:
            raw = response.read() or b"{}"
            return response.status, json.loads(raw)
    except urllib.error.HTTPError as error:
        return error.code, {"_body": error.read().decode(errors="replace")[:300]}
    except (urllib.error.URLError, OSError) as error:
        return None, {"_error": str(error)}


def wait_for_api(cfg, attempts=60, delay=5):
    """AnythingLLM answers /auth once it is up and the key is accepted."""
    for attempt in range(attempts):
        status, body = request(cfg, "GET", "/auth", timeout=10)
        if status == 200:
            return True
        if status == 403:
            raise SystemExit(
                "AnythingLLM refused the API key. Generate one under Settings "
                "-> Tools -> Developer API and set anythingllm.apiKey."
            )
        time.sleep(delay)
    raise SystemExit(f"AnythingLLM did not answer after {attempts * delay}s")


def existing(cfg):
    status, body = request(cfg, "GET", "/workspaces")
    if status != 200:
        raise SystemExit(f"could not list workspaces: {status} {body}")
    return {w["slug"]: w for w in body.get("workspaces", [])}


def settings_for(spec):
    """Only what was actually asked for, so nothing unset is overwritten."""
    payload = {
        "chatMode": spec["chatMode"],
        "openAiHistory": spec["historyMessages"],
    }
    if spec.get("model"):
        payload["chatModel"] = spec["model"]
    if spec.get("prompt"):
        payload["openAiPrompt"] = spec["prompt"]
    if spec.get("temperature") is not None:
        payload["openAiTemp"] = spec["temperature"]
    if spec.get("agentProvider"):
        payload["agentProvider"] = spec["agentProvider"]
    if spec.get("agentModel"):
        payload["agentModel"] = spec["agentModel"]
    return payload


def reconcile(cfg):
    have = existing(cfg)
    failures = []

    for slug, spec in sorted(cfg["workspaces"].items()):
        if slug not in have:
            status, body = request(cfg, "POST", "/workspace/new",
                                   {"name": slug, "chatMode": spec["chatMode"]})
            created = (body or {}).get("workspace") or {}
            got = created.get("slug")
            if status != 200 or not got:
                failures.append(f"{slug}: create failed ({status} {body})")
                continue
            if got != slug:
                # The trap this exists for. Left alone rather than deleted:
                # removing a workspace is not this program's business.
                failures.append(
                    f"{slug}: AnythingLLM slugified the name to {got!r}, so "
                    f"modules asking for {slug!r} would get a 404. Rename or "
                    f"remove it in the UI, or declare {got!r} instead."
                )
                continue
            print(f"created {slug}")

        status, body = request(cfg, "POST", f"/workspace/{slug}/update",
                               settings_for(spec))
        if status != 200:
            failures.append(f"{slug}: update failed ({status} {body})")
            continue

        after = (body or {}).get("workspace") or {}
        print(f"{slug}: chatMode={after.get('chatMode')} "
              f"history={after.get('openAiHistory')} "
              f"model={after.get('chatModel')} "
              f"agent={after.get('agentProvider')}/{after.get('agentModel')}")

    if failures:
        for failure in failures:
            print("error: " + failure, file=sys.stderr)
        raise SystemExit(1)


def main():
    with open(sys.argv[1], encoding="utf-8") as handle:
        cfg = json.load(handle)

    if not cfg["workspaces"]:
        print("no workspaces declared; nothing to do")
        return
    if not cfg["apiKey"]:
        raise SystemExit("anythingllm.apiKey is empty; cannot reconcile workspaces")

    wait_for_api(cfg)
    reconcile(cfg)


if __name__ == "__main__":
    main()
''
