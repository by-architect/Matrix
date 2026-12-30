"""Follow the Inbox and Sent folders of the selected mailboxes over IMAP.

Reads the text of incoming mail and only the headers in Sent. Folders stay
read-only, so nothing is marked as read.
A reply counts wherever it was written, once the mail server has it in Sent.
"""

import asyncio
from collections import Counter
from concurrent.futures import ThreadPoolExecutor
from email import message_from_bytes, policy
from email.utils import parseaddr
from html.parser import HTMLParser
import imaplib
import logging
import re
import socket
import time
from urllib.parse import quote

log = logging.getLogger("social")

FETCH = ("(INTERNALDATE BODY.PEEK[HEADER.FIELDS (FROM SUBJECT MESSAGE-ID IN-REPLY-TO REFERENCES "
         "LIST-ID LIST-UNSUBSCRIBE PRECEDENCE AUTO-SUBMITTED)])")
# Read enough for the text without downloading a whole large attachment.
BODY = "(BODY.PEEK[]<0.262144>)"
MONTHS = "Jan Feb Mar Apr May Jun Jul Aug Sep Oct Nov Dec".split()
ROBOT = re.compile(r"(^|[-+._])((no|do-?not)[-_.]?reply|mailer-daemon|postmaster|bounces?|notifications?)([-+._]|$)")
COFFEE_MESSAGE = re.compile(
    r"\b(?:sent you a|left you a|you have a|you received a) (?:new )?(?:direct |private )?message\b"
    r"|\b(?:messaged you|replied to your message)\b"
    r"|\bnew (?:direct |private )?messages?(?:$|[!:.]| (?:from|on|via)\b)", re.I)


class MailLoginRefused(Exception):
    pass


def selected(accounts, names):
    """The accounts to follow, by address. Each name is an alias, an address or the part before @."""
    wanted = {}
    for name in map(str.casefold, names):
        usable = {alias: account for alias, account in accounts.items() if account.get("host")}
        found = ([a for alias, a in usable.items() if alias.casefold() == name]
                 or [a for a in usable.values() if a["address"].casefold() == name]
                 or [a for a in usable.values() if a["address"].partition("@")[0].casefold() == name])
        if not found:
            log.warning("No mailbox matches %r. Check services.social.mailboxes", name)
        wanted.update((account["address"].casefold(), account) for account in found)
    return wanted


def message_ids(*headers):
    # The first reference started the conversation. The last ones are the
    # nearest, so a very long thread can lose its middle.
    ids = re.findall(r"<[^<>\s]+>", " ".join(headers))
    return ids[:1] + ids[1:][-50:]


def automatic(headers, sender):
    """Newsletters, receipts and other mail that no person waits on. Uses headers only."""
    # Buy Me a Coffee forwards personal messages through an automated sender.
    # The supporter and membership feeds only include notes on payments.
    if (sender.endswith(("@buymeacoffee.com", ".buymeacoffee.com"))
            and COFFEE_MESSAGE.search(text(headers, "Subject"))):
        return False
    return bool(text(headers, "List-Id") or text(headers, "List-Unsubscribe")
                or (text(headers, "Auto-Submitted") or "no").casefold() != "no"
                or text(headers, "Precedence").casefold() in ("bulk", "list", "junk")
                or ROBOT.search(sender.partition("@")[0]))


def link(account, message_id):
    """For standalone installations without a Matrix session."""
    if not message_id:
        return ""
    ident = quote(message_id.strip("<>"), safe="@")
    if account["host"].casefold() in ("imap.gmail.com", "imap.googlemail.com"):
        return "https://mail.google.com/mail/#search/rfc822msgid:" + ident
    return "mid:" + ident  # Opens the message in mail programs such as Thunderbird.


class MailText(HTMLParser):
    """Read HTML-only mail as text, without fetching any of its resources."""

    HIDDEN = {"head", "script", "style", "template"}
    BLOCK = {"div", "p", "li", "tr", "blockquote", "h1", "h2", "h3", "h4", "h5", "h6", "pre"}

    def __init__(self):
        super().__init__()
        self.parts = []
        self.hidden = 0

    def handle_starttag(self, tag, attrs):
        if tag in self.HIDDEN:
            self.hidden += 1
        if tag == "br" or tag in self.BLOCK:
            self.parts.append("\n")

    def handle_endtag(self, tag):
        if tag in self.HIDDEN and self.hidden:
            self.hidden -= 1
        if tag in self.BLOCK:
            self.parts.append("\n")
        if tag in ("td", "th"):
            self.parts.append(" ")

    def handle_data(self, data):
        if not self.hidden:
            self.parts.append(re.sub(r"\s+", " ", data))


def body_text(raw):
    try:
        message = message_from_bytes(raw, policy=policy.default)
        for subtype in ("plain", "html"):
            part = message.get_body(preferencelist=(subtype,))
            if part is None:
                continue
            data = part.get_payload(decode=True)
            try:
                body = data.decode(part.get_content_charset() or "utf-8", "replace")
            except LookupError:
                body = data.decode("utf-8", "replace")
            if not body.strip():
                continue
            if subtype == "plain":
                return body.replace("\r\n", "\n").replace("\r", "\n").strip()
            parser = MailText()
            parser.feed(body)
            parser.close()
            return "\n".join(line.strip() for line in "".join(parser.parts).splitlines() if line.strip())
    except Exception:  # A broken MIME part must not block the rest of the Inbox.
        log.warning("Could not read a mail body")
    return ""


class Mailbox:
    """One IMAP connection. Its methods block, so they run in the mailbox's own thread."""

    def __init__(self, account):
        host, port = account["host"], int(account["port"])
        # The timeout stops a dead connection from hanging a read forever.
        if account.get("ssl", True):
            self.conn = imaplib.IMAP4_SSL(host, port, timeout=120)
        else:
            self.conn = imaplib.IMAP4(host, port, timeout=120)
        try:
            if not account.get("ssl", True):
                self.conn.starttls()
            self.login(account)
            self.sent = self.sent_folder()
        except BaseException:
            self.close()
            raise

    def login(self, account):
        try:
            self.conn.login(account["address"], account["password"])
        except imaplib.IMAP4.abort:
            raise
        except imaplib.IMAP4.error:
            raise MailLoginRefused from None

    def ask(self, result):
        kind, data = result
        if kind != "OK":
            raise imaplib.IMAP4.error("The mail server refused a command")
        return data

    def sent_folder(self):
        # Found by its mark, because Gmail names it in the account's language.
        named = None
        for line in self.ask(self.conn.list()):
            match = isinstance(line, bytes) and re.match(rb'\(([^)]*)\) (?:"[^"]*"|NIL) (.+)$', line)
            if not match:
                continue
            name = match[2].decode("utf-8", "replace").strip()
            name = name if name.startswith('"') else f'"{name}"'
            if b"\\sent" in match[1].lower().split():
                return name
            if name.strip('"').casefold() in ("sent", "inbox.sent"):
                named = name
        return named

    def read(self, folder, cursor, start):
        """New messages as (UID, seconds, headers), and where to continue."""
        self.ask(self.conn.select(folder, readonly=True))
        data = self.ask(self.conn.status(folder, "(UIDVALIDITY)"))
        validity = re.search(rb"UIDVALIDITY (\d+)", data[0])[1].decode()
        known, _, last = (cursor or "").partition(":")
        if known == validity:
            last = int(last)
            query = f"UID {last + 1}:*"
        else:
            # First run, or the server renumbered the folder. The search
            # works in whole days of the server's zone, so start one early.
            last = 0
            day = time.gmtime(start - 86400)
            query = f"SINCE {day.tm_mday}-{MONTHS[day.tm_mon - 1]}-{day.tm_year}"
        data = self.ask(self.conn.uid("SEARCH", None, query))
        # "n:*" also returns the newest message when nothing is above n.
        uids = sorted(uid for uid in map(int, (data[0] or b"").split()) if uid > last)
        found = []
        for index in range(0, len(uids), 200):
            data = self.ask(self.conn.uid("FETCH", ",".join(map(str, uids[index:index + 200])), FETCH))
            for part, after in zip(data, [*data[1:], b""]):
                if not isinstance(part, tuple):
                    continue
                # Servers can put these before or after the headers.
                about = part[0] + (after if isinstance(after, bytes) else b"")
                uid, when = re.search(rb"UID (\d+)", about), imaplib.Internaldate2tuple(about)
                if uid and when and time.mktime(when) >= start:
                    found.append((int(uid[1]), int(time.mktime(when)),
                                  message_from_bytes(part[1], policy=policy.default)))
        return found, f"{validity}:{uids[-1]}" if uids else cursor

    def body(self, uid):
        """The Inbox is still selected. A message may since have been moved."""
        for part in self.ask(self.conn.uid("FETCH", str(uid), BODY)):
            if isinstance(part, tuple):
                return body_text(part[1])
        return ""

    def wait(self, seconds):
        """Until the Inbox gets a message, but no longer than this."""
        self.conn.untagged_responses.clear()
        with self.conn.idle(duration=seconds) as events:
            for kind, _ in events:
                if kind == "EXISTS":
                    return

    def close(self):
        # Ending the connection first also wakes a thread that waits for mail.
        for end in (lambda: self.conn.sock.shutdown(socket.SHUT_RDWR), self.conn.shutdown):
            try:
                end()
            except OSError:
                pass


def text(headers, name):
    try:
        return " ".join(str(headers[name] or "").split())
    except Exception:  # A malformed header must not hold up the mailbox.
        return ""


async def receive(state, account, mine, skip_automatic, validity, uid, when, headers, sent, read_body, matrix):
    sender = parseaddr(text(headers, "From"))[1].casefold()
    if not sent and sender in mine:
        return "own"
    if not sent and skip_automatic and automatic(headers, sender):
        return "automatic"
    ids = message_ids(text(headers, "References"), text(headers, "In-Reply-To"), text(headers, "Message-ID"))
    address = account["address"]
    key = "mail/" + state.conversation(ids or [f"{address}/{validity}/{uid}"])
    stamp = when * 1000
    if sent:
        state.record(key, stamp, 1, True, None, None)
    elif state.needs_mail(key, stamp):
        own = message_ids(text(headers, "Message-ID"))
        ident = own[0] if own else ""
        title = f"{sender or 'Unknown sender'} · {text(headers, 'Subject') or '(no subject)'}"
        state.record(key, stamp, 0, False, title, "" if matrix else link(account, ident),
                     message=(address, ident), description=await read_body(uid))
    return "sent" if sent else "incoming"


async def check(run, box, state, account, mine, skip_automatic, rescan=False, matrix=False):
    prefix = f"mail/{account['address'].casefold()}/"
    # Replay both folders once to recover previously filtered message alerts
    # and fill in tasks made by the old header-only reader.
    rescan = rescan or state.cursor(prefix + "messages-since") != str(state.start)
    folders = []
    # The Inbox comes last and stays open for wait().
    for folder in filter(None, (box.sent, "INBOX")):
        key = prefix + ("inbox" if folder == "INBOX" else "sent")
        cursor = None if rescan else state.cursor(key)
        folders.append((key, folder != "INBOX", *await run(box.read, folder, cursor, state.start)))
    # Record questions before their answers.
    def read_body(uid):
        return run(box.body, uid)

    counts = Counter()
    for key, sent, messages, cursor in reversed(folders):
        for uid, when, headers in messages:
            kind = await receive(state, account, mine, skip_automatic, cursor.partition(":")[0],
                                 uid, when, headers, sent, read_body, matrix)
            counts[kind] += 1
        if cursor:
            state.save(key, cursor)
    if rescan:
        state.save(prefix + "messages-since", state.start)
        log.info("Mail recheck since installation found %d incoming and %d sent. Skipped %d automatic and %d from me",
                 counts["incoming"], counts["sent"], counts["automatic"], counts["own"])


async def watch(state, account, mine, skip_automatic, seconds, connect=Mailbox, *, wake=None, matrix=False):
    """Follow one mailbox until the connection fails."""
    loop = asyncio.get_running_loop()
    # Waiting for mail holds a thread. Don't take one from the shared pool.
    with_thread = ThreadPoolExecutor(1)

    def run(*call):
        return loop.run_in_executor(with_thread, *call)

    wake = wake or asyncio.Event()
    box = None
    try:
        while True:
            if box is None:
                box = await run(connect, account)
                if not box.sent:
                    log.warning("A mailbox has no Sent folder. Check its tasks by hand")
            rescan = wake.is_set()
            await check(run, box, state, account, mine, skip_automatic, rescan, matrix)
            if rescan:
                wake.clear()
            yield
            if wake.is_set():
                continue
            if "IDLE" not in box.conn.capabilities:
                try:
                    await asyncio.wait_for(wake.wait(), seconds)
                except TimeoutError:
                    pass
                continue
            # A manual check must also wake an idle IMAP connection. Only the
            # mailbox thread can issue commands, so interrupt its read first.
            idle = run(box.wait, seconds)
            request = asyncio.create_task(wake.wait())
            try:
                await asyncio.wait((idle, request), return_when=asyncio.FIRST_COMPLETED)
                if idle.done():
                    await idle
                else:
                    box.close()
                    box = None
            finally:
                request.cancel()
                idle.cancel()
    finally:
        if box:
            box.close()
        with_thread.shutdown(wait=False)
