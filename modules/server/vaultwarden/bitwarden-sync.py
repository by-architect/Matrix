#!/usr/bin/env python3
# bitwarden-sync — keeps a copy of a Vaultwarden account in a bitwarden.com
# account: the backup of the vault on another company's servers. Run by
# bitwarden-sync.nix (a timer); not meant to be run by hand.
#
# How it works:
#   1. Each side has its own Bitwarden CLI folder (state/source, state/target),
#      so `bw` stays logged in to each between runs; only unlocking (the master
#      password) happens every time. The login is the account's API key when
#      there is one, else email and master password. bitwarden.com needs the
#      API key: a password login there asks for a code from a new device, or
#      the two-step login, and nobody is there to type it.
#   2. Vaultwarden's items and folders are read and fingerprinted. Nothing
#      changed since the last copy, and it is less than a day old: done,
#      without touching bitwarden.com.
#   3. Otherwise bitwarden.com's personal items are read and paired with
#      Vaultwarden's: first by the pairs kept from earlier runs (state/sync.json),
#      then by equal content. Missing folders are made; then each Vaultwarden
#      item missing there is created, each one that differs is changed, and
#      each bitwarden.com item with no Vaultwarden item is moved to its trash
#      (bitwarden.com keeps the trash 30 days). Folders Vaultwarden does not
#      have go last. bitwarden.com's organization items are never touched.
#   4. If Vaultwarden suddenly has less than half the items of the last copy,
#      nothing is changed and the run fails: that looks like a wrong account
#      or a broken vault, not like deleting most of the passwords.
#   Not copied: attachments and Sends (the CLI's export leaves them out too).
#
# Secrets never go on a command line (other users can read those): passwords
# and API keys go to `bw` in its environment, items on its stdin.
#
# Input: --credentials <file> (JSON, from systemd's LoadCredential):
#   { "source": { "email", "password", "clientId"?, "clientSecret"? },
#     "target": { "server", "email", "password", "clientId"?, "clientSecret"? } }
# --source-url <Vaultwarden's address here>, --state <folder>, --bw <bw program>.
import argparse
import base64
import hashlib
import json
import os
import subprocess
import sys
import time

DAY = 24 * 3600
# Fields that say where and when an item is, not what it holds; the folder is
# compared by name, as the two sides give folders different ids.
NOT_CONTENT = {
    "id", "organizationId", "collectionIds", "folderId", "revisionDate", "creationDate",
    "deletedDate", "archivedDate", "object", "attachments", "passwordHistory", "key", "edit",
    "viewPassword", "permissions", "organizationUseTotp", "passwordRevisionDate", "uriChecksum",
}
# What a new or changed item on bitwarden.com is sent without.
NOT_SENT = {
    "id", "organizationId", "collectionIds", "folderId", "revisionDate", "creationDate",
    "deletedDate", "archivedDate", "object", "attachments", "key", "edit", "viewPassword",
    "permissions", "organizationUseTotp",
}


class Failure(Exception):
    pass


def say(text):
    print(text, flush=True)


class Vault:
    """One account, through `bw` with its own data folder."""

    def __init__(self, label, bw, folder, server, account):
        self.label = label
        self.bw = bw
        self.folder = folder
        self.server = server.rstrip("/")
        self.email = (account.get("email") or "").strip()
        self.password = account.get("password") or ""
        self.client_id = account.get("clientId") or ""
        self.client_secret = account.get("clientSecret") or ""
        self.session = ""
        if not self.email or not self.password:
            raise Failure(f"{label}: the credentials have no email or master password")
        os.makedirs(folder, mode=0o700, exist_ok=True)

    def run(self, *args, stdin=None, tries=1):
        env = dict(os.environ)
        env.update({
            "BITWARDENCLI_APPDATA_DIR": self.folder,
            "BW_NOINTERACTION": "true",
            "BW_PASSWORD": self.password,
            "NODE_NO_WARNINGS": "1",
        })
        if self.client_id:
            env["BW_CLIENTID"] = self.client_id
            env["BW_CLIENTSECRET"] = self.client_secret
        if self.session:
            env["BW_SESSION"] = self.session
        wait = 5
        for attempt in range(1, tries + 1):
            done = subprocess.run([self.bw, *args, "--nointeraction"], env=env, input=stdin,
                                  capture_output=True, text=True)
            if done.returncode == 0:
                return done.stdout
            why = (done.stderr.strip() or done.stdout.strip() or f"exit {done.returncode}").splitlines()[-1]
            if attempt == tries:
                raise Failure(f"{self.label}: bw {args[0]} {args[1] if len(args) > 1 else ''} failed: {why}")
            say(f"{self.label}: bw {args[0]} failed ({why}); again in {wait}s")
            time.sleep(wait)
            wait *= 4
        return ""

    def open(self):
        status = json.loads(self.run("status"))
        here = (status.get("serverUrl") or "").rstrip("/")
        who = (status.get("userEmail") or "").lower()
        if here != self.server or (status.get("status") != "unauthenticated" and who != self.email.lower()):
            if status.get("status") != "unauthenticated":
                self.run("logout")
            self.run("config", "server", self.server)
            status = {"status": "unauthenticated"}
        if status.get("status") == "unauthenticated":
            if self.client_id:
                self.run("login", "--apikey")
            else:
                self.run("login", self.email, "--passwordenv", "BW_PASSWORD")
        self.session = self.run("unlock", "--passwordenv", "BW_PASSWORD", "--raw").strip()
        if not self.session:
            raise Failure(f"{self.label}: unlocking gave no session")
        self.run("sync", tries=3)

    def close(self):
        if self.session:
            try:
                self.run("lock")
            except Failure:
                pass
            self.session = ""

    def items(self):
        return json.loads(self.run("list", "items"))

    def folders(self):
        return {f["id"]: f.get("name") or "" for f in json.loads(self.run("list", "folders")) if f.get("id")}

    def create(self, kind, body):
        return json.loads(self.run("create", kind, stdin=encode(body), tries=3))

    def edit(self, kind, ident, body):
        return json.loads(self.run("edit", kind, ident, stdin=encode(body), tries=3))

    def delete(self, kind, ident):
        self.run("delete", kind, ident, tries=3)


def encode(body):
    return base64.b64encode(json.dumps(body).encode()).decode()


def clean(value):
    if isinstance(value, dict):
        out = {}
        for key, inner in value.items():
            if key in NOT_CONTENT:
                continue
            inner = clean(inner)
            if inner in (None, "", [], {}):
                continue
            out[key] = inner
        return out
    if isinstance(value, list):
        return [clean(inner) for inner in value]
    return value


def fingerprint(item, folders):
    content = clean(item)
    content["folder"] = folders.get(item.get("folderId")) or ""
    return hashlib.sha256(json.dumps(content, sort_keys=True).encode()).hexdigest()


def body(item, folder_id):
    out = {key: value for key, value in item.items() if key not in NOT_SENT}
    out.update({"organizationId": None, "collectionIds": None, "folderId": folder_id})
    return out


def load(path):
    try:
        with open(path) as f:
            return json.load(f)
    except (OSError, ValueError):
        return {}


def save(path, data):
    with open(path + ".new", "w") as f:
        json.dump(data, f)
    os.replace(path + ".new", path)


def sync(args):
    with open(args.credentials) as f:
        creds = json.load(f)
    target_account = creds.get("target") or {}
    source = Vault("Vaultwarden", args.bw, os.path.join(args.state, "source"), args.source_url,
                   creds.get("source") or {})
    target = Vault("bitwarden.com", args.bw, os.path.join(args.state, "target"),
                   target_account.get("server") or "https://vault.bitwarden.com", target_account)
    state_file = os.path.join(args.state, "sync.json")
    state = load(state_file)
    if state.get("target") != target.email.lower():
        state = {}   # another bitwarden.com account: its pairs mean nothing there

    try:
        source.open()
        src_items = [i for i in source.items() if not i.get("deletedDate")]
        src_folders = source.folders()
    finally:
        source.close()
    src_print = {i["id"]: fingerprint(i, src_folders) for i in src_items}
    vault_hash = hashlib.sha256(json.dumps(
        [sorted(src_print.values()), sorted(src_folders.values())]).encode()).hexdigest()
    now = int(time.time())
    if state.get("hash") == vault_hash and now - int(state.get("synced") or 0) < DAY:
        say(f"Nothing changed in Vaultwarden since the last copy ({len(src_items)} items).")
        return

    last = int(state.get("count") or 0)
    if last > 5 and len(src_items) < last / 2:
        raise Failure(f"Vaultwarden has {len(src_items)} items, the last copy had {last}: "
                      "nothing changed on bitwarden.com. If that many were really deleted, "
                      f"run `sudo rm {state_file}` on this machine and the next run copies it.")

    try:
        target.open()
        tgt_items = {i["id"]: i for i in target.items()
                     if not i.get("organizationId") and not i.get("deletedDate")}
        tgt_folders = target.folders()

        # Folders, by name.
        folder_by_name = {}
        for ident, name in tgt_folders.items():
            folder_by_name.setdefault(name, ident)
        made_folders = 0
        for name in sorted(set(src_folders.values()) - set(folder_by_name)):
            folder_by_name[name] = target.create("folder", {"name": name})["id"]
            made_folders += 1

        def folder_for(item):
            name = src_folders.get(item.get("folderId"))
            return folder_by_name.get(name) if name else None

        # Pairs: the ones kept, then equal content.
        tgt_print = {ident: fingerprint(item, tgt_folders) for ident, item in tgt_items.items()}
        pairs = {}
        used = set()
        for sid, tid in (state.get("pairs") or {}).items():
            if sid in src_print and tid in tgt_items and tid not in used:
                pairs[sid] = tid
                used.add(tid)
        free = {}
        for tid, print_ in tgt_print.items():
            if tid not in used:
                free.setdefault(print_, []).append(tid)
        for sid, print_ in src_print.items():
            if sid not in pairs and free.get(print_):
                tid = free[print_].pop()
                pairs[sid] = tid
                used.add(tid)

        src_by_id = {i["id"]: i for i in src_items}
        created = changed = 0
        for sid, item in src_by_id.items():
            if sid not in pairs:
                pairs[sid] = target.create("item", body(item, folder_for(item)))["id"]
                created += 1
            elif src_print[sid] != tgt_print[pairs[sid]]:
                target.edit("item", pairs[sid], body(item, folder_for(item)))
                changed += 1
        trashed = 0
        for tid in tgt_items:
            if tid not in used:
                target.delete("item", tid)
                trashed += 1
        wanted = set(src_folders.values())
        dropped_folders = 0
        for ident, name in tgt_folders.items():
            if name not in wanted:
                target.delete("folder", ident)
                dropped_folders += 1
    finally:
        target.close()

    save(state_file, {"target": target.email.lower(), "hash": vault_hash, "synced": now,
                      "count": len(src_items), "pairs": pairs})
    with_files = sum(1 for i in src_items if i.get("attachments"))
    say(f"bitwarden.com ({target.email}) now holds the {len(src_items)} items of Vaultwarden "
        f"({source.email}): {created} new, {changed} changed, {trashed} moved to its trash; "
        f"folders {made_folders} new, {dropped_folders} removed.")
    if with_files:
        say(f"{with_files} items have attachments, which are not copied.")


def main():
    parser = argparse.ArgumentParser(description="Copy a Vaultwarden account into a bitwarden.com account.")
    parser.add_argument("--credentials", required=True)
    parser.add_argument("--source-url", required=True)
    parser.add_argument("--state", required=True)
    parser.add_argument("--bw", default="bw")
    args = parser.parse_args()
    try:
        sync(args)
    except Failure as e:
        print(f"bitwarden-sync: {e}", file=sys.stderr, flush=True)
        sys.exit(1)


if __name__ == "__main__":
    main()
