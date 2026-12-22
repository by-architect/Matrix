"""Manage Nextcloud tasks and Synapse mail in the project-manager shell."""

import argparse
import json
import socket
import sys

SOCKETS = {
    "synapse": "/sandbox/.synapse/mail.sock",
    "tasks": "/sandbox/.nextcloud/tasks.sock",
}


def mail_arguments(mail):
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


def task_arguments(tasks):
    actions = tasks.add_subparsers(dest="op", required=True)
    listing = actions.add_parser("list", help="List open tasks, with their IDs")
    listing.add_argument("--text", help="Words in the title")
    listing.add_argument("--tag", help="Only tasks with this tag")
    listing.add_argument("--due-before", help="Due on or before YYYY-MM-DD")
    listing.add_argument("--include-done", action="store_true", help="Also show completed tasks")
    add = actions.add_parser("add", help="Add a task")
    add.add_argument("title")
    for command in (listing, add):
        command.add_argument("--list", help="Task list name (new tasks default to Main)")
    edit = actions.add_parser("edit", help="Change only the fields you specify")
    edit.add_argument("--title", help="New title")
    edit.add_argument("--reopen", action="store_true", help="Reopen a completed task")
    for command in (add, edit):
        command.add_argument("--due", help="YYYY-MM-DD, YYYY-MM-DD HH:MM or tomorrow"
                             + (" (none clears the date)" if command is edit else ""))
        command.add_argument("--priority", choices=("high", "medium", "low", "none"))
        command.add_argument("--notes", help="Task description")
        command.add_argument("--tags", help="Comma-separated tags, replacing any existing tags")
    done = actions.add_parser("done", help="Mark a task complete")
    for command in (edit, done):
        command.add_argument("task", help="ID from matrix tasks list or an unambiguous title")


def arguments(argv):
    parser = argparse.ArgumentParser(prog="matrix", description=__doc__)
    services = parser.add_subparsers(dest="service", required=True)
    mail_arguments(services.add_parser("synapse", help="Use Synapse mailbox rooms"))
    task_arguments(services.add_parser("tasks", help="Manage Nextcloud tasks"))
    query = {key: value for key, value in vars(parser.parse_args(argv)).items() if value is not None}
    if query.get("body") == "-":
        query["body"] = sys.stdin.read()
    return query.pop("service"), query


def request(service, query):
    data = json.dumps(query, ensure_ascii=False).encode() + b"\n"
    if len(data) > 65536:
        raise ValueError("Request exceeds 64 KiB.")
    with socket.socket(socket.AF_UNIX) as connection:
        connection.settimeout(135)
        connection.connect(SOCKETS[service])
        connection.sendall(data)
        with connection.makefile("rb") as stream:
            line = stream.readline()
    if not line:
        raise ConnectionError("Connection closed.")
    return json.loads(line)


def main(argv):
    service, query = arguments(argv)
    try:
        result = request(service, query)
    except OSError:
        if service == "tasks":
            sys.exit("Check the matrix-nextcloud-tasks service and the connection to mjolnir. "
                     "Check Nextcloud for changes before retrying.")
        sys.exit("Check the matrix-synapse-mail service and the connection to mjolnir. "
                 "Check the mailbox before resending.")
    except ValueError as error:
        sys.exit(str(error))
    # Mail and tasks are untrusted text. Keep terminal controls out of the output.
    text = result.get("error") or result["output"]
    output = "".join(c for c in text if c.isprintable() or c in "\n\t")
    if "error" in result:
        sys.exit(output)
    print(output)


if __name__ == "__main__":
    main(sys.argv[1:])
