"""The shared T3 web app's machine and project picker. Never accept a command line."""
from concurrent.futures import ThreadPoolExecutor
from http.client import HTTPConnection, HTTPException
from http.server import BaseHTTPRequestHandler
import json
from pathlib import Path
import socketserver
import subprocess
import sys
import threading
import time
from urllib.parse import urlsplit


def authorized(session):
    return (session.get("authenticated") is True
            and session.get("sessionMethod") == "browser-session-cookie"
            and {"access:write", "terminal:operate"}.issubset(session.get("permissions", [])))


def check_browser(config, headers):
    origin = "http://" + headers.get("Host", "")
    if (origin not in config["origins"] or headers.get("Origin") != origin
            or headers.get("Content-Type") != "application/json" or not headers.get("Cookie")):
        return False
    conn = HTTPConnection("127.0.0.1", config["port"], timeout=5)
    try:
        conn.request("GET", "/api/auth/session", headers={"Cookie": headers["Cookie"],
                                                          "Host": headers["Host"]})
        response = conn.getresponse()
        return response.status == 200 and authorized(json.load(response))
    finally:
        conn.close()


def invoke(host, action, *args):
    result = subprocess.run(["matrix-project-shell", action, "--host", host, "--", *args],
                            stdin=subprocess.DEVNULL, stdout=subprocess.PIPE, check=True,
                            timeout={"connect": 360, "health": 120}.get(action, 20))
    return json.loads(result.stdout)


def reaches(config, host, port, expected):
    # Compare the public T3 descriptor with the ID read inside the sandbox.
    # Neither a pairing code nor cookies are needed for this check.
    if (host not in config["projectHosts"] or type(port) is not int or port not in range(18000, 20000)
            or not isinstance(expected, str) or not expected):
        return False
    conn = HTTPConnection(host + "." + config["domain"], port, timeout=4)
    try:
        conn.request("GET", "/.well-known/t3/environment")
        response = conn.getresponse()
        if response.status != 200:
            return False
        descriptor = json.loads(response.read(65536))
        return isinstance(descriptor, dict) and descriptor.get("environmentId") == expected
    except (ValueError, OSError, HTTPException):
        return False
    finally:
        conn.close()


class Monitor:
    """One background check per machine, shared by all browsers."""
    def __init__(self, config, host):
        self.config, self.host = config, host
        self.results = {}
        self.wake = threading.Event()

    def refresh(self):
        results = {}
        for row in invoke(self.host, "health"):
            reachable = reaches(self.config, self.host, row.get("port"), row.get("environmentId"))
            results[row["path"], row["name"]] = {
                "t3": reachable,
                "environmentId": row["environmentId"] if reachable else None,
                "github": row.get("github"),
                "gitlab": row.get("gitlab"),
                "android": row.get("android", "unavailable"),
            }
        self.results = results

    def run(self):
        while True:
            self.wake.clear()
            try:
                self.refresh()
                failed = sum(not v["t3"] or v["github"] is False or v["gitlab"] is False or
                             v["android"] not in ("ready", "no device", "off") for v in self.results.values())
                print(f"{self.host} — {len(self.results)} active, {failed} need attention", flush=True)
                interval = 60 if failed else 300
            except (OSError, ValueError, KeyError, TypeError, AttributeError, subprocess.SubprocessError):
                self.results = {}
                print(f"{self.host} — unable to verify project shells, retrying", flush=True)
                interval = 60
            # Multiple tabs cannot trigger a flood of provider checks.
            time.sleep(30)
            self.wake.wait(interval - 30)

    def report(self, row):
        if row["online"]:
            row["checks"] = self.results.get((row["path"], row["name"]))
            if row["checks"] is None:
                self.wake.set()


def machine(host, live=False):
    try:
        rows = invoke(host, "live" if live else "catalog")
        if not isinstance(rows, list) or any(row["host"] != host for row in rows):
            raise ValueError("Wrong machine")
        # An owner can still be on the previous launcher during a rolling
        # update. Never offer or automatically pair its old branch entries.
        return {"host": host, "folders": [row for row in rows if "/" not in row["path"]]}
    except (OSError, ValueError, KeyError, TypeError, subprocess.SubprocessError):
        return {"host": host, "folders": [], "offline": True}


def request(config, body, monitors=None):
    hosts = config["projectHosts"]
    if body in ({"action": "list"}, {"action": "running"}):
        with ThreadPoolExecutor(max_workers=len(hosts)) as pool:
            machines = list(pool.map(lambda host: machine(host, body["action"] == "running"), hosts))
        if monitors:
            for item in machines:
                for row in item["folders"]:
                    monitors[item["host"]].report(row)
        return machines
    action, host, path = body.get("action"), body.get("host"), body.get("path")
    if action not in ("connect", "pair-running") or host not in hosts or not isinstance(path, str):
        raise ValueError("Unknown selection")
    # Resolve only entries reported by that machine. Its launcher rechecks the
    # filesystem (including symlinks) before touching the sandbox.
    row = next((row for row in machine(host)["folders"] if row["path"] == path), None)
    if not row or row.get("restart") or (action == "pair-running" and not row["online"]):
        raise ValueError("Missing selection")
    pairing = invoke(host, action, path)
    url = urlsplit(pairing["host"])
    if (url.scheme != "http" or url.hostname != host + "." + config["domain"]
            or url.username is not None or url.port not in range(18000, 20000)
            or url.path or url.query or url.fragment or not pairing["pairingCode"]):
        raise ValueError("Unexpected environment address")
    expected = pairing["expectedEnvironmentId"]
    if not reaches(config, host, url.port, expected):
        raise ValueError("The selected T3 environment is not reachable")
    if monitors and action == "connect":
        monitors[host].wake.set()
    return {"host": pairing["host"], "pairingCode": pairing["pairingCode"],
            "expectedEnvironmentId": expected}


class Handler(BaseHTTPRequestHandler):
    def log_message(self, *args):
        pass  # No session data or pairing links in the journal.

    def reply(self, status, data):
        content = json.dumps(data).encode()
        self.send_response(status)
        self.send_header("Content-Type", "application/json")
        self.send_header("Cache-Control", "no-store")
        self.send_header("Content-Length", str(len(content)))
        self.end_headers()
        self.wfile.write(content)

    def do_POST(self):
        if not self.server.slots.acquire(blocking=False):
            return self.reply(503, {})
        try:
            config = self.server.config
            if self.path != "/matrix-shells" or not check_browser(config, self.headers):
                return self.reply(403, {})
            size = int(self.headers.get("Content-Length", 0))
            if not 0 < size <= 4096:
                return self.reply(400, {})
            body = json.loads(self.rfile.read(size))
            if not isinstance(body, dict):
                return self.reply(400, {})
            self.reply(200, request(config, body, self.server.monitors))
        except (ValueError, KeyError, TypeError, HTTPException, OSError, subprocess.SubprocessError):
            self.reply(502, {})
        finally:
            self.server.slots.release()


if __name__ == "__main__":
    socket = Path("projects.sock")
    socket.unlink(missing_ok=True)
    with socketserver.ThreadingUnixStreamServer(str(socket), Handler) as server:
        server.config = json.loads(Path(sys.argv[1]).read_text())
        server.slots = threading.BoundedSemaphore(6)
        server.monitors = {host: Monitor(server.config, host) for host in server.config["projectHosts"]}
        for monitor in server.monitors.values():
            threading.Thread(target=monitor.run, daemon=True).start()
        server.serve_forever()
