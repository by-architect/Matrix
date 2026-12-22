"""Read and send mail in the Synapse mailbox rooms from an OpenShell sandbox."""

import argparse
import json
import socket
import sys

SOCKET = "/sandbox/.synapse/mail.sock"


def arguments(argv):
    parser = argparse.ArgumentParser(prog="matrix", description=__doc__)
    mail = parser.add_subparsers(required=True).add_parser("synapse", help="Use Synapse mailbox rooms")
    actions = mail.add_subparsers(dest="action", required=True)
    actions.add_parser("rooms", help="List mailbox addresses, unread counts and latest messages")
    messages = actions.add_parser("messages", help="List recent mail, including your replies")
    messages.add_argument("--unread", action="store_true", help="Show only unread mail")
    search = actions.add_parser("search", help="Search mail and replies")
    search.add_argument("words")
    for command in (messages, search):
        command.add_argument("--room", metavar="ADDRESS", help="Limit to one mailbox address")
    show = actions.add_parser("show", help="Read one message in full")
    thread = actions.add_parser("thread", help="Read the original mail and its latest replies")
    for command in (messages, search, thread):
        command.add_argument("--limit", type=int, default=20, help="Number of results or replies (1–100)")
    send = actions.add_parser("send", help="Send a new email through Postmoogle")
    send.add_argument("--from", dest="room", metavar="ADDRESS", required=True)
    send.add_argument("--to", required=True, help="Recipient addresses separated by commas")
    send.add_argument("--subject", required=True)
    reply = actions.add_parser("reply", help="Reply to an email in its Matrix thread")
    for command in (show, thread, reply):
        command.add_argument("message", help="Message reference such as m:abc234")
    for command in (send, reply):
        command.add_argument("--body", required=True, help="Email text or - to read from standard input")
    query = {key: value for key, value in vars(parser.parse_args(argv)).items() if value is not None}
    if query.get("body") == "-":
        query["body"] = sys.stdin.read()
    return query


def request(query):
    data = json.dumps(query, ensure_ascii=False).encode() + b"\n"
    if len(data) > 65536:
        raise ValueError("Mail request exceeds 64 KiB.")
    with socket.socket(socket.AF_UNIX) as connection:
        connection.settimeout(135)
        connection.connect(SOCKET)
        connection.sendall(data)
        with connection.makefile("rb") as stream:
            line = stream.readline()
    if not line:
        raise ConnectionError("Mailbox connection closed.")
    return json.loads(line)


def main(argv):
    query = arguments(argv)
    try:
        result = request(query)
    except OSError:
        sys.exit("Check the matrix-synapse-mail service and the connection to mjolnir. "
                 "Check the mailbox before resending.")
    except ValueError as error:
        sys.exit(str(error))
    # Mail is untrusted text. Keep terminal control sequences out of the output.
    text = result.get("error") or result["output"]
    output = "".join(c for c in text if c.isprintable() or c in "\n\t")
    if "error" in result:
        sys.exit(output)
    print(output)


if __name__ == "__main__":
    main(sys.argv[1:])
