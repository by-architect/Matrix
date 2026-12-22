# mail-fetch-script — the Python program behind mail-fetch.nix.
#
# Pulls new mail over IMAP and hands it to Postmoogle over SMTP, keeping its
# place in a SQLite file. `--watch` stays connected and waits for the server
# to push new mail (IMAP IDLE); `--print-setup` prints the `!pm` commands;
# `--tidy` saves what the mail archive lacks and moves junk to Trash.
# Inside this Nix string, '' is written ''' and ${ is written ''${.
{ pkgs }:

pkgs.writeText "mail-fetch.py" ''
#!/usr/bin/env python3
"""Pull mail from IMAP mailboxes and inject it into Postmoogle over SMTP.

Postmoogle is an SMTP *server*: it expects mail to arrive by the internet
connecting in to port 25, which needs a public IP and an MX record. This turns
that around. Nothing connects in; this reaches out to the provider over IMAP,
pulls messages down, and hands them to Postmoogle on localhost as if they had
just been delivered. Postmoogle does not know the difference, so it does the
part it is good at — threading, attachments, room-per-mailbox — with no
inbound port anywhere.

State lives in a SQLite file so a run can be interrupted at any point and the
next one picks up exactly where it stopped. That matters most on the first
run, which walks the entire history of a mailbox.

With --watch it does not poll at all: each folder keeps one connection open
in IMAP IDLE, the server says the moment a message arrives, and it is handed
over within a second or two. That needs imaplib's idle(), new in Python 3.14.

Only the standard library is used, so the Nix side needs a bare python3 with
no package set.
"""

import argparse
import collections
import email
import email.policy
import email.utils
import imaplib
import json
import logging
import os
import re
import smtplib
import sqlite3
import sys
import threading
import time
import urllib.parse

log = logging.getLogger("mail-fetch")

# Postmoogle refuses a sender in a domain it serves unless that sender logs in
# ("530 authentication required"), because anyone can claim to be
# you@gmail.com. Every fetched account is in such a domain, so all mail from
# Gmail or Disroot senders was refused. Those messages are handed over under
# this address instead; Postmoogle shows the sender from the From header.
NEUTRAL_SENDER = "mail-fetch@localhost"

# A plain address Postmoogle accepts. It refuses anything odd (and can ban the
# address that sent it), so anything else also goes as NEUTRAL_SENDER.
PLAIN_ADDRESS = re.compile(r"[A-Za-z0-9.!#$%&'*+/=?^_`{|}~-]+@[A-Za-z0-9-]+(\.[A-Za-z0-9-]+)+")

# imaplib caps a single literal at 10 KiB by default, which a mail with any
# attachment blows past instantly — the fetch then dies with "literal is too
# large". The limit exists to stop a hostile server exhausting memory; we are
# talking to Gmail and Disroot, so raise it to something a real message fits
# in and keep the guard for anything absurd.
imaplib._MAXLINE = 10 * 1024 * 1024

# How long one IMAP IDLE lasts before it is ended and started again. Servers
# drop an IDLE that runs too long (Gmail after about 10 minutes) and home
# routers forget a quiet connection, so a fresh one every few minutes keeps
# the line known-alive. Between two IDLEs a catch-up sync runs, which is the
# safety net for a push the server never sent.
IDLE_SECONDS = 4 * 60

# Pause before reconnecting after an error; doubles up to the maximum.
RETRY_SECONDS = 5
RETRY_MAX_SECONDS = 5 * 60

# Synapse limits how fast one account may post. A backlog of mail hits that
# limit, and Postmoogle passes Synapse's refusal on as "554 ... M_LIMIT_EXCEEDED:
# Too Many Requests". That means "slower", not "this message is bad", so the
# same message is offered again after a pause instead of being skipped (which
# lost five mails on 2026-10-02).
THROTTLE_SECONDS = 30
THROTTLE_TRIES = 20


# --------------------------------------------------------------------------- state


def open_state(path):
    # The watcher runs one thread per folder, each with its own connection;
    # the timeout makes a thread wait for another one's write, not fail.
    db = sqlite3.connect(path, timeout=60)
    db.executescript(
        """
        CREATE TABLE IF NOT EXISTS folder_state (
            account     TEXT    NOT NULL,
            folder      TEXT    NOT NULL,
            uidvalidity INTEGER NOT NULL,
            watermark   INTEGER NOT NULL DEFAULT 0,
            PRIMARY KEY (account, folder)
        );

        -- Messages deliberately given up on, so a permanent failure costs one
        -- log line rather than wedging the account forever. Kept rather than
        -- forgotten so `sqlite3 state.db 'select * from skipped'` can answer
        -- "why is that mail not in Matrix".
        CREATE TABLE IF NOT EXISTS skipped (
            account TEXT    NOT NULL,
            folder  TEXT    NOT NULL,
            uid     INTEGER NOT NULL,
            reason  TEXT    NOT NULL,
            at      INTEGER NOT NULL,
            PRIMARY KEY (account, folder, uid)
        );
        """
    )
    db.commit()
    return db


def read_watermark(db, account, folder, uidvalidity):
    row = db.execute(
        "SELECT uidvalidity, watermark FROM folder_state WHERE account = ? AND folder = ?",
        (account, folder),
    ).fetchone()

    if row is None:
        return 0

    stored_validity, watermark = row
    if stored_validity != uidvalidity:
        # UIDVALIDITY changing is the server saying "forget every UID you know,
        # they mean something else now". Rare, but silently trusting the old
        # watermark after it would skip every message below it forever.
        log.warning(
            "%s/%s: UIDVALIDITY changed %s -> %s, restarting from the beginning",
            account, folder, stored_validity, uidvalidity,
        )
        return 0

    return watermark


def write_watermark(db, account, folder, uidvalidity, watermark):
    db.execute(
        """
        INSERT INTO folder_state (account, folder, uidvalidity, watermark)
        VALUES (?, ?, ?, ?)
        ON CONFLICT (account, folder) DO UPDATE SET
            uidvalidity = excluded.uidvalidity,
            watermark   = excluded.watermark
        """,
        (account, folder, uidvalidity, watermark),
    )
    db.commit()


def record_skip(db, account, folder, uid, reason):
    db.execute(
        "INSERT OR REPLACE INTO skipped (account, folder, uid, reason, at) VALUES (?, ?, ?, ?, ?)",
        (account, folder, uid, reason, int(time.time())),
    )
    db.commit()


# --------------------------------------------------------------------------- archive


def archive_dir(cfg, account, folder):
    """The Maildir keeping one account's folder, or None with no archive."""
    root = cfg.get("archive")
    if not root:
        return None
    # "[Gmail]/Sent Mail" -> "Gmail_Sent_Mail": one plain folder name.
    safe = re.sub(r"[^\w.@+-]+", "_", folder).strip("_") or "folder"
    return os.path.join(root, account["address"], safe)


def archive_name(uidvalidity, uid):
    # Fixed per message, so saving one twice keeps one file. ":2,S" is how a
    # Maildir says "already read", so a mail program opening the archive does
    # not show years of mail as new.
    return f"{uidvalidity}-{uid}.mail-fetch:2,S"


def is_archived(cfg, account, folder, uidvalidity, uid):
    directory = archive_dir(cfg, account, folder)
    return directory is not None and os.path.exists(
        os.path.join(directory, "cur", archive_name(uidvalidity, uid))
    )


def archive_message(cfg, account, folder, uidvalidity, uid, raw):
    """Save one message as a mail file. True when a file was written.

    The Maildir way: written under tmp/ and then renamed into cur/, so no
    reader ever sees half a message.
    """
    directory = archive_dir(cfg, account, folder)
    if directory is None:
        return False
    final = os.path.join(directory, "cur", archive_name(uidvalidity, uid))
    if os.path.exists(final):
        return False
    for sub in ("cur", "new", "tmp"):
        os.makedirs(os.path.join(directory, sub), exist_ok=True)
    partial = os.path.join(directory, "tmp", f"{uidvalidity}-{uid}.{os.getpid()}")
    with open(partial, "wb") as out:
        out.write(raw)
        out.flush()
        os.fsync(out.fileno())
    os.rename(partial, final)
    return True


# --------------------------------------------------------------------------- imap


class SetupIncomplete(Exception):
    """Postmoogle rejected the recipient — the mailbox does not exist yet."""


class Throttled(Exception):
    """Synapse kept refusing the bot's posts as too fast; try again later."""


class PostmoogleUnreachable(Exception):
    """Nothing is listening on Postmoogle's SMTP port.

    Aborts the whole run rather than one account: every account delivers to
    the same socket, so carrying on just repeats the identical error once per
    mailbox and buries the one line that says what is wrong.
    """


def imap_connect(account):
    imap_cfg = account["imap"]
    host, port = imap_cfg["host"], int(imap_cfg["port"])

    # The timeout stops a dead connection from hanging a read forever; IDLE
    # sets its own, longer wait while it listens.
    if imap_cfg.get("ssl", True):
        conn = imaplib.IMAP4_SSL(host, port, timeout=120)
    else:
        conn = imaplib.IMAP4(host, port, timeout=120)
        conn.starttls()

    conn.login(imap_cfg.get("username") or account["address"], imap_cfg["password"])
    return conn


def select_folder(conn, folder, readonly=True):
    """Select (read-only unless asked), and return the folder's UIDVALIDITY.

    readonly is not a detail: it stops the server setting \\Recent and any
    flags as a side effect of selecting, which is half of leaving the mailbox
    untouched. BODY.PEEK in the fetch is the other half. Only the cleanup,
    which moves junk to Trash, selects for writing.
    """
    typ, data = conn.select(f'"{folder}"', readonly=readonly)
    if typ != "OK":
        raise RuntimeError(f"cannot select {folder!r}: {data!r}")

    typ, data = conn.status(f'"{folder}"', "(UIDVALIDITY)")
    if typ != "OK":
        raise RuntimeError(f"cannot read UIDVALIDITY for {folder!r}: {data!r}")

    # b'"INBOX" (UIDVALIDITY 1234)'
    text = data[0].decode("ascii", "replace")
    return int(text.rsplit("UIDVALIDITY", 1)[1].strip(" )"))


def uids_above(conn, watermark):
    """UIDs greater than the watermark, ascending.

    `UID SEARCH UID n:*` has a trap: when no message has a UID >= n, servers
    are required to return the highest existing UID anyway, because `*` means
    "the largest UID in the mailbox" and n:* is a range that always contains
    it. Taking the result at face value re-delivers the newest message on
    every single run, so the result is filtered rather than trusted.
    """
    typ, data = conn.uid("SEARCH", None, f"UID {watermark + 1}:*")
    if typ != "OK":
        raise RuntimeError(f"UID SEARCH failed: {data!r}")

    if not data or not data[0]:
        return []

    return sorted(uid for uid in (int(x) for x in data[0].split()) if uid > watermark)


def fetch_message(conn, uid):
    """Fetch one message without marking it read.

    BODY.PEEK[] is BODY[] minus the \\Seen side effect. Plain BODY[] would
    mark every message in the mailbox read as it was mirrored, which would
    wipe the unread state out of the phone's mail app.
    """
    typ, data = conn.uid("FETCH", str(uid), "(BODY.PEEK[])")
    if typ != "OK":
        raise RuntimeError(f"FETCH of UID {uid} failed: {data!r}")

    for part in data:
        if isinstance(part, tuple) and len(part) == 2:
            return part[1]

    return None


# --------------------------------------------------------------------------- smtp


def envelope_sender(raw, local_domains):
    """The address to use as SMTP MAIL FROM.

    Postmoogle reads the real sender out of the headers; this only has to be
    an address Postmoogle accepts without a login, so the real sender is used
    unless it is odd or in one of Postmoogle's own domains.
    """
    try:
        msg = email.message_from_bytes(raw, policy=email.policy.default)
        _, addr = email.utils.parseaddr(msg.get("From", ""))
        if PLAIN_ADDRESS.fullmatch(addr) and addr.rsplit("@", 1)[1].lower() not in local_domains:
            return addr
    except Exception:  # a malformed header must not stop the message
        pass

    return NEUTRAL_SENDER


def deliver(smtp_cfg, sender, recipient, raw):
    try:
        smtp = smtplib.SMTP(smtp_cfg["host"], int(smtp_cfg["port"]), timeout=120)
    except OSError as exc:
        raise PostmoogleUnreachable(
            f"nothing listening on {smtp_cfg['host']}:{smtp_cfg['port']} ({exc}). "
            f"Postmoogle publishes that port, so this usually means its container "
            f"is not running: check `docker ps | grep postmoogle` and "
            f"`systemctl status docker-matrix-server-synapse-postmoogle`."
        ) from exc

    with smtp:
        try:
            smtp.sendmail(sender, [recipient], raw)
        except smtplib.SMTPRecipientsRefused as exc:
            # The recipient being refused is not about this message — it means
            # no room has claimed this mailbox yet (`!pm mailbox <name>`).
            # Every later message would be refused identically, so this stops
            # the account instead of burning through the whole backlog.
            raise SetupIncomplete(
                f"Postmoogle refused {recipient}: {exc.recipients}. "
                f"No room owns this mailbox yet: leave bridges.postmoogle.setupRooms on "
                f"(the bot makes the room), or run `!pm mailbox` in the room that should own it."
            ) from exc


def throttled(exc):
    """True when an SMTP refusal only means "too fast, try again later"."""
    text = exc.smtp_error if isinstance(exc.smtp_error, bytes) else str(exc.smtp_error).encode()
    return 400 <= exc.smtp_code < 500 or b"M_LIMIT_EXCEEDED" in text or b"Too Many Requests" in text


def deliver_patiently(smtp_cfg, sender, recipient, raw, label):
    """deliver(), offering the message again while Synapse says "too fast"."""
    for attempt in range(1, THROTTLE_TRIES + 1):
        try:
            deliver(smtp_cfg, sender, recipient, raw)
            return
        except smtplib.SMTPDataError as exc:
            if not throttled(exc):
                raise
            if attempt == THROTTLE_TRIES:
                raise Throttled(f"{label}: {exc}") from exc
            log.info("%s: Matrix says too fast; trying again in %ds", label, THROTTLE_SECONDS)
            time.sleep(THROTTLE_SECONDS)


def retry_throttled_skips(db, cfg, name, folder, conn, uidvalidity, recipient, local_domains):
    """Deliver the messages once skipped only for being too fast.

    Before a throttle was told apart from a bad message, it was recorded as
    a skip like one. Each is offered once more, then its record goes. Skips
    from before a UIDVALIDITY change name other messages now, so those are
    just dropped.
    """
    rows = db.execute(
        "SELECT uid FROM skipped WHERE account = ? AND folder = ? "
        "AND (reason LIKE '%M_LIMIT_EXCEEDED%' OR reason LIKE '%Too Many Requests%') ORDER BY uid",
        (name, folder),
    ).fetchall()
    if not rows:
        return

    state = db.execute(
        "SELECT uidvalidity FROM folder_state WHERE account = ? AND folder = ?",
        (name, folder),
    ).fetchone()
    same_folder = state is not None and state[0] == uidvalidity

    for (uid,) in rows:
        if same_folder:
            raw = fetch_message(conn, uid)
            if raw is not None:
                label = f"{name}/{folder} UID {uid}"
                try:
                    deliver_patiently(cfg["postmoogle"], envelope_sender(raw, local_domains), recipient, raw, label)
                    log.info("%s: delivered now (skipped earlier for being too fast)", label)
                except smtplib.SMTPDataError as exc:
                    log.warning("%s rejected on DATA: %s", label, exc)
                    record_skip(db, name, folder, uid, f"DATA rejected: {exc}")
                    continue
        db.execute(
            "DELETE FROM skipped WHERE account = ? AND folder = ? AND uid = ?",
            (name, folder, uid),
        )
        db.commit()


# --------------------------------------------------------------------------- sync


def sync_folder(db, cfg, name, account, folder):
    conn = imap_connect(account)
    try:
        uidvalidity = select_folder(conn, folder)
        return sync_selected(db, cfg, name, account, folder, conn, uidvalidity)
    finally:
        try:
            conn.logout()
        except Exception:
            pass


def sync_selected(db, cfg, name, account, folder, conn, uidvalidity):
    """Deliver what is new in the folder `conn` has selected.

    Returns how many messages are still queued after this batch.
    """
    recipient = f"{account['mailbox']}@{account['domain']}"
    local_domains = {domain.lower() for domain in cfg["postmoogle"]["domains"]}
    retry_throttled_skips(db, cfg, name, folder, conn, uidvalidity, recipient, local_domains)

    watermark = read_watermark(db, name, folder, uidvalidity)

    pending = uids_above(conn, watermark)
    if not pending:
        # Debug only: the watcher checks every few minutes per folder.
        log.debug("%s/%s: up to date at UID %d", name, folder, watermark)
        return 0

    batch = pending[: cfg["maxPerRun"]]
    log.info(
        "%s/%s: %d new message(s), delivering %d this run (UID %d..%d)",
        name, folder, len(pending), len(batch), batch[0], batch[-1],
    )

    delivered = 0

    for uid in batch:
        raw = fetch_message(conn, uid)

        if raw is not None and cfg.get("archive"):
            # Saved before it goes to Postmoogle, whatever happens there. A
            # failed save does not hold the mail back: the nightly tidy run
            # saves what the archive lacks, and only saved mail is ever
            # cleaned out of the mailbox.
            try:
                archive_message(cfg, account, folder, uidvalidity, uid, raw)
            except OSError as exc:
                log.error("%s/%s: UID %d not archived: %s", name, folder, uid, exc)

        if raw is None:
            # Vanished between SEARCH and FETCH — deleted on another
            # client. Nothing to deliver and nothing to retry.
            record_skip(db, name, folder, uid, "not returned by FETCH")
        elif len(raw) > cfg["maxMessageBytes"]:
            log.warning(
                "%s/%s: UID %d is %.1f MiB, over the %.1f MiB limit — skipping",
                name, folder, uid,
                len(raw) / 1048576, cfg["maxMessageBytes"] / 1048576,
            )
            record_skip(db, name, folder, uid, f"too large ({len(raw)} bytes)")
        else:
            try:
                deliver_patiently(
                    cfg["postmoogle"], envelope_sender(raw, local_domains), recipient, raw,
                    f"{name}/{folder} UID {uid}",
                )
                delivered += 1
            except (SetupIncomplete, PostmoogleUnreachable, Throttled):
                # Throttled: the watermark stays below this message, so it is
                # the first one offered next time.
                raise
            except smtplib.SMTPDataError as exc:
                # Postmoogle took the recipient but rejected this specific
                # message. Retrying forever would wedge the folder, so it
                # is recorded and stepped over.
                log.warning("%s/%s: UID %d rejected on DATA: %s", name, folder, uid, exc)
                record_skip(db, name, folder, uid, f"DATA rejected: {exc}")

        # Advanced per message rather than per batch: an interrupted run
        # then costs at most the message in flight, which matters when the
        # first run is walking years of history.
        watermark = uid
        write_watermark(db, name, folder, uidvalidity, watermark)

        if cfg["delayMs"]:
            time.sleep(cfg["delayMs"] / 1000)

    log.info(
        "%s/%s: delivered %d, now at UID %d, %d still queued",
        name, folder, delivered, watermark, len(pending) - len(batch),
    )
    return len(pending) - len(batch)


# --------------------------------------------------------------------------- watch


def watch_folder(cfg, name, account, folder):
    """Keep one folder in IMAP IDLE and deliver each message as it arrives.

    Runs forever in its own thread. Any error (network gone, server restart,
    Postmoogle down) closes the connection, waits, and starts again; the
    watermark makes sure nothing is lost or sent twice in between.
    """
    db = open_state(cfg["statePath"])  # SQLite connections stay in one thread
    wait = RETRY_SECONDS

    while True:
        conn = None
        try:
            conn = imap_connect(account)
            if "IDLE" not in conn.capabilities:
                raise RuntimeError("the server has no IMAP IDLE; set fetch.idle = false to poll it")
            uidvalidity = select_folder(conn, folder)
            log.info("%s/%s: connected, waiting for new mail", name, folder)

            while True:
                # Drain any backlog one batch at a time before listening.
                while sync_selected(db, cfg, name, account, folder, conn, uidvalidity) > 0:
                    pass
                wait = RETRY_SECONDS

                # Untagged replies pile up on a connection that lives for
                # days; nothing reads the old ones, so drop them.
                conn.untagged_responses.clear()

                with conn.idle(duration=IDLE_SECONDS) as idler:
                    for kind, _ in idler:
                        # EXISTS: the folder now has more messages.
                        if kind == "EXISTS":
                            break
        except SetupIncomplete as exc:
            # Waits for someone to make the room; no point retrying fast.
            log.error("%s/%s: %s", name, folder, exc)
            wait = RETRY_MAX_SECONDS
        except Throttled as exc:
            # Nothing lost: the same message is next once Matrix takes more.
            log.warning("%s; trying again in %ds", exc, RETRY_MAX_SECONDS)
            wait = RETRY_MAX_SECONDS
        except Exception as exc:
            log.error("%s/%s: %s; reconnecting in %ds", name, folder, exc, wait)
        finally:
            if conn is not None:
                try:
                    conn.logout()
                except Exception:
                    pass

        time.sleep(wait)
        wait = min(wait * 2, RETRY_MAX_SECONDS)


def watch(cfg, only_account=None):
    """Watch every folder of every account, one thread each."""
    threads = []
    for name, account in cfg["accounts"].items():
        if only_account and name != only_account:
            continue
        for folder in account["folders"]:
            thread = threading.Thread(
                target=watch_folder,
                args=(cfg, name, account, folder),
                name=f"{name}/{folder}",
                daemon=True,
            )
            thread.start()
            threads.append(thread)

    if not threads:
        log.error("no account to watch")
        return 1

    # The threads never return; if one dies of a bug, exit so systemd
    # restarts the whole service rather than leaving that mailbox silent.
    while all(thread.is_alive() for thread in threads):
        time.sleep(30)
    log.error("a watcher stopped unexpectedly; exiting so systemd restarts it")
    return 1


# --------------------------------------------------------------------------- tidy

MONTHS = "Jan Feb Mar Apr May Jun Jul Aug Sep Oct Nov Dec".split()

# Arrival time, sender and subject: all the rules need, without the bodies.
HEADER_FETCH = "(INTERNALDATE BODY.PEEK[HEADER.FIELDS (FROM SUBJECT)])"


def handled_uids(db, conn, name, folder, uidvalidity):
    """(UIDs at or below the watermark, ascending; the skipped ones among them).

    Everything the fetcher has dealt with: delivered to Matrix, or skipped
    (too large, refused) and so in Matrix only as a log line. Empty when
    nothing was handled under this UIDVALIDITY, so a renumbered folder is
    never touched by state that described another one.
    """
    row = db.execute(
        "SELECT uidvalidity, watermark FROM folder_state WHERE account = ? AND folder = ?",
        (name, folder),
    ).fetchone()
    if row is None or row[0] != uidvalidity or row[1] < 1:
        return [], set()
    typ, data = conn.uid("SEARCH", None, f"UID 1:{row[1]}")
    if typ != "OK":
        raise RuntimeError(f"UID SEARCH failed: {data!r}")
    skipped = {uid for (uid,) in db.execute(
        "SELECT uid FROM skipped WHERE account = ? AND folder = ?", (name, folder))}
    uids = (int(x) for x in ((data[0] or b"").split() if data else []))
    return sorted(uid for uid in uids if uid <= row[1]), skipped


def trash_folder(conn):
    """The mailbox's Trash, quoted for a command, or None.

    Found by the \\Trash mark the server gives it rather than by name: Gmail
    names it in the account's language ("[Gmail]/Çöp Kutusu").
    """
    typ, data = conn.list()
    if typ != "OK":
        return None
    for line in data:
        if not isinstance(line, bytes):
            continue
        m = re.match(rb'\((?P<flags>[^)]*)\) (?:"[^"]*"|NIL) (?P<name>.+)$', line)
        if m and b"\\trash" in m.group("flags").lower():
            folder = m.group("name").decode("utf-8", "replace").strip()
            return folder if folder.startswith('"') else f'"{folder}"'
    return None


def fetch_headers(conn, uids):
    """{uid: (arrival time, From, Subject)}, fetched 200 at a time."""
    found = {}
    for start in range(0, len(uids), 200):
        batch = uids[start:start + 200]
        typ, data = conn.uid("FETCH", ",".join(map(str, batch)), HEADER_FETCH)
        if typ != "OK":
            raise RuntimeError(f"header FETCH failed: {data!r}")
        for part in data:
            if not (isinstance(part, tuple) and len(part) == 2):
                continue
            uid = re.search(rb"UID (\d+)", part[0])
            when = imaplib.Internaldate2tuple(part[0])
            if uid is None or when is None:
                continue
            try:
                msg = email.message_from_bytes(part[1], policy=email.policy.default)
                sender, subject = str(msg.get("From", "")), str(msg.get("Subject", ""))
            except Exception:  # a broken header is just not matched
                sender, subject = "", ""
            found[int(uid.group(1))] = (time.mktime(when), sender, subject)
    return found


def compile_rules(cfg):
    return [
        {
            "name": rule["name"],
            "from": re.compile(rule["from"], re.IGNORECASE) if rule.get("from") else None,
            "subject": re.compile(rule["subject"], re.IGNORECASE) if rule.get("subject") else None,
            "keepDays": rule["keepDays"],
            "accounts": rule.get("accounts") or [],
        }
        for rule in (cfg.get("cleanup") or {}).get("rules", [])
    ]


def junk_rule(rules, name, arrived, sender, subject, now):
    """The first rule this message falls under and is old enough for, or None."""
    for rule in rules:
        if rule["accounts"] and name not in rule["accounts"]:
            continue
        if rule["from"] and not rule["from"].search(sender):
            continue
        if rule["subject"] and not rule["subject"].search(subject):
            continue
        if now - arrived < rule["keepDays"] * 86400:
            continue
        return rule["name"]
    return None


def move_to_trash(conn, uids, trash):
    """Move messages to Trash, 100 at a time: MOVE where the server has it,
    else copy, mark deleted and expunge."""
    for start in range(0, len(uids), 100):
        uidset = ",".join(map(str, uids[start:start + 100]))
        if "MOVE" in conn.capabilities:
            typ, data = conn.uid("MOVE", uidset, trash)
        else:
            typ, data = conn.uid("COPY", uidset, trash)
            if typ == "OK":
                typ, data = conn.uid("STORE", uidset, "+FLAGS.SILENT", r"(\Deleted)")
            if typ == "OK":
                typ, data = conn.expunge()
        if typ != "OK":
            raise RuntimeError(f"moving to {trash} failed: {data!r}")


def tidy_folder(db, cfg, name, account, folder, rules, dry_run):
    """Save what the archive lacks, then move this folder's junk to Trash.

    Only mail that reached Matrix and is saved in the archive is ever moved,
    so nothing leaves the mailbox that does not exist twice elsewhere. Trash
    keeps it 30 more days (Gmail empties it then).
    """
    conn = imap_connect(account)
    try:
        uidvalidity = select_folder(conn, folder, readonly=dry_run or not rules)
        uids, skipped = handled_uids(db, conn, name, folder, uidvalidity)
        if not uids:
            log.info("%s/%s: nothing delivered yet, nothing to tidy", name, folder)
            return

        # Skipped mail never reached Matrix, so the archive is its only copy:
        # saved like the rest, and never cleaned.
        if cfg.get("archive"):
            missing = [uid for uid in uids if not is_archived(cfg, account, folder, uidvalidity, uid)]
            if dry_run:
                log.info("%s/%s: %d message(s) not in the archive yet", name, folder, len(missing))
            elif missing:
                saved = 0
                for uid in missing:
                    raw = fetch_message(conn, uid)
                    if raw is not None and archive_message(cfg, account, folder, uidvalidity, uid, raw):
                        saved += 1
                log.info("%s/%s: archived %d older message(s)", name, folder, saved)

        if not rules:
            return

        # Narrow with the server's date search first (whole days, so one day
        # later than needed), then check each rule's age exactly.
        cutoff = time.localtime(time.time() - min(rule["keepDays"] for rule in rules) * 86400 + 86400)
        before = f"{cutoff.tm_mday}-{MONTHS[cutoff.tm_mon - 1]}-{cutoff.tm_year}"
        typ, data = conn.uid("SEARCH", None, f"BEFORE {before}")
        if typ != "OK":
            raise RuntimeError(f"UID SEARCH BEFORE failed: {data!r}")
        old = {int(x) for x in ((data[0] or b"").split() if data else [])}
        headers = fetch_headers(conn, [uid for uid in uids if uid in old and uid not in skipped])

        now = time.time()
        picked = {}
        for uid, (arrived, sender, subject) in sorted(headers.items()):
            rule = junk_rule(rules, name, arrived, sender, subject, now)
            if rule is None:
                continue
            if not dry_run and not is_archived(cfg, account, folder, uidvalidity, uid):
                continue  # not saved yet: the next night's run will be
            picked[uid] = (rule, subject)

        counts = collections.Counter(rule for rule, _ in picked.values())
        summary = ", ".join(f"{rule}: {n}" for rule, n in counts.most_common()) or "nothing matched"
        if dry_run:
            for uid, (rule, subject) in picked.items():
                log.info("%s/%s: would move UID %d (%s): %s", name, folder, uid, rule, subject)
            log.info("%s/%s: would move %d to Trash (%s)", name, folder, len(picked), summary)
            return
        if not picked:
            log.info("%s/%s: no junk to move", name, folder)
            return
        trash = trash_folder(conn)
        if trash is None:
            log.error("%s/%s: the server marks no Trash folder; nothing moved", name, folder)
            return
        move_to_trash(conn, sorted(picked), trash)
        log.info("%s/%s: moved %d to %s (%s)", name, folder, len(picked), trash, summary)
    finally:
        try:
            conn.logout()
        except Exception:
            pass


def tidy(cfg, only_account=None, dry_run=False):
    """Run tidy_folder over every folder of every account."""
    db = open_state(cfg["statePath"])
    rules = compile_rules(cfg)
    failed = False
    for name, account in cfg["accounts"].items():
        if only_account and name != only_account:
            continue
        for folder in account["folders"]:
            try:
                tidy_folder(db, cfg, name, account, folder, rules, dry_run)
            except Exception as exc:
                log.error("%s/%s: tidy stopped: %s", name, folder, exc)
                failed = True
    return 1 if failed else 0


# --------------------------------------------------------------------------- setup


def print_setup(cfg):
    """Print the !pm commands to run in each room.

    Postmoogle keeps mailbox configuration in Matrix account data, set by
    talking to the bot — there is no config file for it and nothing Nix can
    declare. That is a lot of exact strings to retype per account, so they are
    generated here instead. With bridges.postmoogle.setupRooms (on by default)
    the bot makes these rooms by itself and none of this is needed.
    """
    print("(Not needed with bridges.postmoogle.setupRooms: the bot makes these rooms itself.)")
    for name, account in cfg["accounts"].items():
        address = f"{account['mailbox']}@{account['domain']}"
        print(f"\n=== {name} ({account['address']}) ===")
        print("Create a room, invite the postmoogle bot, then send:\n")
        # Domain first: `!pm mailbox` reports the address it just claimed by
        # combining the name with the room's current domain, which defaults to
        # the first one Postmoogle serves. Setting the mailbox first on a
        # multi-domain server therefore claims it under the wrong domain and
        # reports an address that is not the one being delivered to.
        print(f"  !pm domain {account['domain']}")
        print(f"  !pm mailbox {account['mailbox']}")

        smtp = account.get("smtp")
        if smtp and smtp.get("host"):
            user = urllib.parse.quote(smtp.get("username") or account["address"], safe="")
            password = urllib.parse.quote(smtp["password"], safe="")
            print(f"  !pm relay smtp://{user}:{password}@{smtp['host']}:{smtp['port']}")

        # Every one of these checks is about proving the connecting host is
        # allowed to send for the envelope domain. Nothing here connects from
        # the internet — the mail is handed over the loopback after the
        # provider already accepted and filtered it — so an SPF lookup for
        # gmail.com against a local socket fails by definition, and with it
        # every message. They have to be off for injected mail to land.
        for check in ("spf", "dkim", "mx", "smtp", "rbl"):
            print(f"  !pm spamcheck:{check} false")

        print(f"\n  -> the room now owns {address}")

    print(
        "\nAlso once, as the Postmoogle admin:\n"
        "\n  !pm greylist 0\n"
        "\nGreylisting defers a first delivery from an unknown host and waits\n"
        "for the retry. The retry does come — the fetcher tries again next\n"
        "run — but it delays every single message for no benefit here.\n"
    )


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--config", required=True, help="path to the generated JSON config")
    parser.add_argument("--account", help="sync only this account")
    parser.add_argument(
        "--watch",
        action="store_true",
        help="stay connected and deliver new mail as it arrives (IMAP IDLE)",
    )
    parser.add_argument(
        "--print-setup",
        action="store_true",
        help="print the !pm commands to run in each room, then exit",
    )
    parser.add_argument(
        "--tidy",
        action="store_true",
        help="save what the mail archive lacks, then move junk to Trash, then exit",
    )
    parser.add_argument(
        "--dry-run",
        action="store_true",
        help="with --tidy: only say what it would save and move",
    )
    args = parser.parse_args()

    logging.basicConfig(format="%(levelname)s %(message)s", level=logging.INFO, stream=sys.stdout)

    cfg = json.load(open(args.config))

    if args.print_setup:
        print_setup(cfg)
        return 0

    if args.watch:
        return watch(cfg, args.account)

    if args.tidy:
        dry_run = args.dry_run or bool((cfg.get("cleanup") or {}).get("dryRun"))
        return tidy(cfg, args.account, dry_run)

    db = open_state(cfg["statePath"])

    remaining = 0
    failed = []

    for name, account in cfg["accounts"].items():
        if args.account and name != args.account:
            continue

        for folder in account["folders"]:
            try:
                remaining += sync_folder(db, cfg, name, account, folder)
            except PostmoogleUnreachable as exc:
                # Same socket for every account, so there is nothing to gain
                # from trying the rest. No watermark moved; the next run picks
                # all of it up once Postmoogle is back.
                log.error("%s", exc)
                log.error("aborting this run; no mail was lost, it retries next tick")
                return 1
            except SetupIncomplete as exc:
                # Not an error in the sense of something broken — the Matrix
                # side just is not set up yet. Say exactly what to do and
                # leave the watermark alone so nothing is lost.
                log.error("%s/%s: %s", name, folder, exc)
                failed.append(name)
            except Exception as exc:
                log.error("%s/%s: %s", name, folder, exc)
                failed.append(name)

    if remaining:
        log.info("%d message(s) still queued; the next run continues from here", remaining)

    # Non-zero so `systemctl status` and the journal show a failed run rather
    # than a green unit that quietly did nothing.
    return 1 if failed else 0


if __name__ == "__main__":
    sys.exit(main())
''
