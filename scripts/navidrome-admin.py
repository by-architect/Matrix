"""Reconcile the shared login using Navidrome's CLI after its database migrations."""

import hashlib
import http.client
import json
import os
from pathlib import Path
import secrets
import select
import subprocess
import sys
import termios
import time
from urllib.parse import urlencode


class SetupError(Exception):
    pass


def wait_ready(port):
    deadline = time.monotonic() + 60
    while time.monotonic() < deadline:
        conn = http.client.HTTPConnection("127.0.0.1", port, timeout=2)
        try:
            conn.request("GET", "/ping")
            if conn.getresponse().status == 200:
                return
        except (OSError, http.client.HTTPException):
            pass
        finally:
            conn.close()
        time.sleep(1)
    raise SetupError("Navidrome did not become ready.")


def check_login(port, username, password):
    # Test the same salted-token login as an OpenSubsonic player. Only the
    # local CLI receives the password, even if another process takes the port.
    salt = secrets.token_hex(16)
    token = hashlib.md5((password + salt).encode(), usedforsecurity=False).hexdigest()
    data = urlencode(dict(u=username, username=username, s=salt, t=token,
                          v="1.16.1", c="matrix-setup", f="json"))
    conn = http.client.HTTPConnection("127.0.0.1", port, timeout=10)
    try:
        conn.request("POST", "/rest/getUser.view", data,
                     {"Content-Type": "application/x-www-form-urlencoded"})
        response = conn.getresponse()
        if response.status != 200:
            raise SetupError("Could not verify the Navidrome login.")
        result = json.loads(response.read(65536))["subsonic-response"]
    finally:
        conn.close()
    if result.get("status") == "failed" and result.get("error", {}).get("code") == 40:
        return False
    user = result.get("user", {})
    if (result.get("status") != "ok" or user.get("username") != username
            or user.get("adminRole") is not True or user.get("streamRole") is not True):
        raise SetupError("Expected the named Navidrome administrator with streaming access.")
    return True


def answer_prompt(proc, master, slave, prompt, line):
    output = b""
    deadline = time.monotonic() + 10
    while prompt not in output:
        ready, _, _ = select.select([proc.stdout], [], [], max(0, deadline - time.monotonic()))
        if not ready or not (chunk := os.read(proc.stdout.fileno(), 4096)):
            raise SetupError("Navidrome did not issue the expected password prompt.")
        output = (output + chunk)[-8192:]
    while termios.tcgetattr(slave)[3] & termios.ECHO:
        if time.monotonic() >= deadline or proc.poll() is not None:
            raise SetupError("Navidrome did not disable password echo.")
        time.sleep(0.01)
    if os.write(master, line) != len(line):
        raise SetupError("Incomplete input to Navidrome's password prompt.")


def set_password(command, password):
    # Navidrome reads and confirms the password using x/term.ReadPassword.
    # Wait for each hidden prompt. Some terminals flush typeahead on entry.
    line = password.encode() + b"\n"
    if not password or len(line) > 4096 or not password.isprintable():
        raise SetupError("The password cannot be entered through Navidrome's password prompt.")
    master, slave = os.openpty()
    try:
        with subprocess.Popen(command, stdin=slave, stdout=subprocess.PIPE, stderr=subprocess.DEVNULL,
                              start_new_session=True) as proc:
            try:
                for prompt in (b"Enter new password", b"Confirm new password"):
                    answer_prompt(proc, master, slave, prompt, line)
                if proc.wait(timeout=20) != 0:
                    raise SetupError("Navidrome could not save the administrator.")
            finally:
                if proc.poll() is None:
                    proc.kill()
    finally:
        os.close(master)
        os.close(slave)


def account(command, name):
    result = subprocess.run([*command, "user", "list", "--format", "json"],
                            capture_output=True, timeout=15, check=True)
    users = json.loads(result.stdout)
    matches = [u for u in users if u["username"].lower() == name.lower()]
    if not matches:
        return None
    if len(matches) != 1 or matches[0]["admin"] is not True:
        raise SetupError("The shared name conflicts with another account. No user was promoted.")
    return matches[0]


def configure(command, login, state, port=4533):
    wait_ready(port)
    record = state / "account"
    saved = json.loads(record.read_text()) if record.exists() else {}
    if login is None:
        # The vault copy lives in /run. On boot trust only the administrator
        # already verified in this database, never an arbitrary first user.
        existing = account(command, saved["username"]) if saved else None
        if not existing or existing["id"] != saved["id"]:
            raise SetupError("Run matrix vault pull before configuring the music administrator.")
        return
    name, password = login["user"], login["password"]
    if not name.strip() or not name.isprintable() or not password:
        raise SetupError("Check login-server-admin in the Matrix vault.")
    existing = account(command, name)
    verified = existing is not None and check_login(port, existing["username"], password)
    if existing is None:
        set_password([*command, "user", "create", "--admin", "--username=" + name], password)
        existing = account(command, name)
        if not existing:
            raise SetupError("Navidrome did not create the administrator.")
    elif not verified:
        # A rate-limited request also returns code 40. Do not reset an
        # already synchronized account in response to a transient denial.
        if saved.get("id") == existing["id"] and saved.get("updated") == login.get("updated"):
            raise SetupError("Navidrome denied the saved login. Check the vault and login rate limit.")
        set_password([*command, "user", "edit", "--user=" + existing["username"], "--set-password"], password)
    if not verified and not check_login(port, existing["username"], password):
        raise SetupError("Navidrome rejected the configured administrator.")
    data = {"username": existing["username"], "id": existing["id"], "updated": login.get("updated")}
    if data != saved:
        temporary = record.with_suffix(".new")
        temporary.write_text(json.dumps(data))
        temporary.replace(record)


if __name__ == "__main__":
    try:
        credentials = Path(os.environ["CREDENTIALS_DIRECTORY"]) / "login"
        configure(sys.argv[1:], json.loads(credentials.read_text()), Path(os.environ["STATE_DIRECTORY"]))
    except SetupError as error:
        sys.exit(str(error))
    except (OSError, ValueError, TypeError, KeyError, AttributeError, subprocess.SubprocessError,
            http.client.HTTPException, termios.error):
        # Exceptions and CLI output can include arguments, replies or credentials.
        sys.exit("Could not configure the Navidrome administrator. Check Navidrome and the vault login.")
