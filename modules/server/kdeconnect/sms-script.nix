# sms-script — the Python behind the `kdeconnect-sms` command.
#
# Talks to the kdeconnect daemon over D-Bus: pair with the phone, list
# devices, read and send SMS, and `export` this machine's identity for
# the vault. Inside this Nix string '' is written ''' and ${ as ''${.
{ pkgs }:

pkgs.writeText "sms.py" ''
#!/usr/bin/env python3
"""Talk to a headless KDE Connect daemon over D-Bus.

This is the phone half of the SMS bridge, and for now also the tool for
working out what the phone half actually returns.

Nothing here assumes a method name, a property name or an object path. Every
one of those has changed between KDE Connect releases, and a wrong guess
surfaces as an opaque AttributeError naming nothing useful. So the interface
is introspected first and the real names are used — and when something
genuinely is missing, the error says what *was* found.

That matters most for the SMS payload itself: KDE Connect sends each message
as a `ConversationMessage` marshalled as a Qt struct, positional fields whose
order is a C++ implementation detail. `dump` and `listen` print it verbatim
with signatures, so the bridge's parser can be written against what this
machine actually speaks.

Subcommands:

  introspect  dump an object's interfaces, methods, signals and properties
  devices     list devices and their pairing state
  pair        pair with the phone, entirely over D-Bus — no desktop needed
  unpair      forget the pairing
  paths       locate the SMS interface on a device and show its signatures
  dump        print existing conversations verbatim
  listen      print conversation signals as they arrive
  send        send an SMS
"""

import argparse
import asyncio
import os
import sys

try:
    from dbus_next import BusType, Message, MessageType, Variant
    from dbus_next.aio import MessageBus
except ImportError:
    sys.exit("dbus-next is not available; this must run from the Nix wrapper")

SERVICE = "org.kde.kdeconnect"
DAEMON_PATH = "/modules/kdeconnect"
DEVICES_PATH = f"{DAEMON_PATH}/devices"
DEVICE_IFACE = "org.kde.kdeconnect.device"
CONVERSATIONS_IFACE = "org.kde.kdeconnect.device.conversations"

# Any one of these marks an interface as the messaging API. Matched on
# capability rather than on an interface name, because the shape differs
# sharply between builds: some expose a separate
# `org.kde.kdeconnect.device.conversations` object, while this one puts
# everything on `org.kde.kdeconnect.device.sms` with different method names
# and no activeConversations() at all.
MESSAGING_METHODS = {
    "requestAllConversations",
    "requestAllConversationThreads",
    "activeConversations",
    "requestConversation",
    "sendSms",
}


def device_path(device_id):
    return f"{DEVICES_PATH}/{device_id}"


def snake(name):
    """camelCase -> snake_case, the way dbus-next names its proxy members."""
    return "".join("_" + c.lower() if c.isupper() else c for c in name).lstrip("_")


# --------------------------------------------------------------------------- bus


async def connect():
    """Connect to the bus the kdeconnect service unit runs.

    Not the session bus: this daemon runs headless under its own private bus
    with a fixed socket, because there is no login session on a server to
    provide one.
    """
    address = os.environ.get("DBUS_SESSION_BUS_ADDRESS")
    if address:
        return await MessageBus(bus_address=address).connect()
    return await MessageBus(bus_type=BusType.SESSION).connect()


async def ensure_daemon(bus):
    """Fail clearly when the daemon is not running.

    Without this, the first method call asks the bus for a name nobody owns,
    and a bus with activation configured answers by *starting* kdeconnectd —
    outside the service unit, so without QT_QPA_PLATFORM, so it aborts trying
    to open an X display. What you see is a Qt crash and a core dump from what
    is visibly a Python script, which points nowhere near the real problem.
    """
    introspection = await bus.introspect("org.freedesktop.DBus", "/org/freedesktop/DBus")
    obj = bus.get_proxy_object("org.freedesktop.DBus", "/org/freedesktop/DBus", introspection)
    names = await obj.get_interface("org.freedesktop.DBus").call_list_names()

    if SERVICE not in names:
        # Listing what *is* there distinguishes the two ways this fails: a bus
        # with nothing on it means the daemon is down, while a bus holding
        # other names means the daemon is alive but on a different bus than
        # this client found.
        owned = sorted(n for n in names if not n.startswith(":"))
        raise SystemExit(
            f"{SERVICE} is not on the bus at "
            f"{os.environ.get('DBUS_SESSION_BUS_ADDRESS', '<default session bus>')}\n"
            f"names present: {owned or 'none'}\n\n"
            f"  systemctl status matrix-server-kdeconnect\n"
            f"  journalctl -u matrix-server-kdeconnect -n 50 --no-pager"
        )


# --------------------------------------------------------------------------- introspection


async def members(bus, path, iface, kind):
    """Every method/signal/property of an interface, across duplicate records.

    kdeconnectd exports `org.kde.kdeconnect.daemon` **twice** — once carrying
    only sendSimpleNotification, once carrying the real API. A client that
    takes the first record it sees gets the wrong one, which is what
    "'ProxyInterface' object has no attribute 'call_devices'" actually meant.
    Both records are merged here so the search sees everything the object
    really offers.
    """
    xml = await bus.introspect(SERVICE, path)
    found = []
    for record in xml.interfaces:
        if record.name == iface:
            found.extend(getattr(record, kind))
    return found


async def raw_call(bus, path, iface, member, signature="", body=None,
                   destination=SERVICE):
    """Send a method call as a message, rather than through a proxy.

    Proxies cannot express either of the shapes this daemon actually has: a
    name exported by two interface records, and one method name exported at
    three different signatures (`devices()`, `devices(b)`, `devices(bb)`).
    D-Bus itself has no overloading — the wire only ever carries a member name
    plus a signature — so building the message directly is both simpler and
    the only thing that can address the right one.
    """
    reply = await bus.call(Message(
        destination=destination, path=path, interface=iface,
        member=member, signature=signature, body=list(body or []),
    ))

    if reply is None:
        return []
    if reply.message_type == MessageType.ERROR:
        raise SystemExit(f"{iface}.{member} failed: {reply.error_name}: {reply.body}")
    return reply.body


async def call_any(bus, path, iface, candidates, *args):
    """Call the first candidate that exists, at the overload matching `args`.

    Selection is by argument count as well as name, so passing nothing picks
    `devices()` and passing two booleans picks `devices(bb)` rather than
    whichever one a proxy happened to bind.
    """
    available = await members(bus, path, iface, "methods")

    for name in candidates:
        overloads = [m for m in available if m.name == name]
        exact = [m for m in overloads if len(m.in_args) == len(args)]
        if not exact:
            continue
        chosen = exact[0]
        signature = "".join(a.signature for a in chosen.in_args)
        return await raw_call(bus, path, iface, name, signature, args), name

    raise SystemExit(
        f"none of {list(candidates)} on {iface} take {len(args)} argument(s).\n"
        f"available: {sorted({m.name + '(' + '''.join(a.signature for a in m.in_args) + ')' for m in available})}"
    )


async def get_any(bus, path, iface, candidates, default=None):
    """Read the first candidate property that exists.

    Through org.freedesktop.DBus.Properties rather than a proxy getter, for
    the same duplicate-interface reason: Properties.Get takes the interface
    name as an argument, so there is nothing to disambiguate.
    """
    available = {p.name for p in await members(bus, path, iface, "properties")}

    for name in candidates:
        if name in available:
            body = await raw_call(
                bus, path, "org.freedesktop.DBus.Properties", "Get", "ss", [iface, name]
            )
            value = body[0]
            return value.value if isinstance(value, Variant) else value
    return default


async def find_iface(bus, path, iface):
    """True when `path` implements `iface` at all."""
    xml = await bus.introspect(SERVICE, path)
    return any(record.name == iface for record in xml.interfaces)


async def list_device_ids(bus):
    """Device ids, taken from the object tree rather than from a method call.

    The daemon's own listing method has been `devices()`, `devices(bool,bool)`
    and other shapes across releases — guessing wrong is what produced
    "'ProxyInterface' object has no attribute 'call_devices'". The objects
    under the devices path carry the same information and cost nothing to
    enumerate, so this works whichever method this build happens to have.
    """
    xml = await bus.introspect(SERVICE, DEVICES_PATH)
    return [node.name for node in xml.nodes if node.name]


# --------------------------------------------------------------------------- rendering


def render(value, indent=0):
    """Print a D-Bus value with its structure and signatures intact.

    The point is fidelity, not prettiness: a struct must stay visibly a struct
    with its fields in order, because that order is exactly what has to be
    read off to write the parser.
    """
    pad = "  " * indent

    if isinstance(value, Variant):
        print(f"{pad}variant<{value.signature}>:")
        render(value.value, indent + 1)
    elif isinstance(value, dict):
        print(f"{pad}dict ({len(value)} entries)")
        for key, item in value.items():
            print(f"{pad}  key {key!r}:")
            render(item, indent + 2)
    elif isinstance(value, (list, tuple)):
        print(f"{pad}struct/array ({len(value)} items)")
        for index, item in enumerate(value):
            print(f"{pad}  [{index}]")
            render(item, indent + 2)
    else:
        shown = repr(value)
        if len(shown) > 200:
            shown = shown[:200] + f"... ({len(shown)} chars total)"
        print(f"{pad}{type(value).__name__}: {shown}")


def print_interface(iface):
    print(f"  interface {iface.name}")
    for m in iface.methods:
        args = ", ".join(f"{a.name or '_'}:{a.signature}" for a in m.in_args)
        out = ", ".join(a.signature for a in m.out_args)
        print(f"    method {m.name}({args}) -> {out or 'void'}")
    for s in iface.signals:
        args = ", ".join(f"{a.name or '_'}:{a.signature}" for a in s.args)
        print(f"    signal {s.name}({args})")
    for p in iface.properties:
        print(f"    property {p.name}: {p.signature} ({p.access})")


# --------------------------------------------------------------------------- commands


async def cmd_introspect(bus, args):
    path = args.path or DAEMON_PATH
    xml = await bus.introspect(SERVICE, path)

    print(f"object {path}")
    if xml.nodes:
        print("  child nodes:")
        for node in xml.nodes:
            print(f"    {node.name}")
    for iface in xml.interfaces:
        if iface.name.startswith("org.freedesktop.DBus"):
            continue
        print_interface(iface)
    return 0


async def cmd_devices(bus, args):
    ids = await list_device_ids(bus)
    if not ids:
        print("no devices known to this daemon at all.")
        print()
        print("The daemon is running, so this is discovery, not pairing:")
        print("  - open the KDE Connect app on the phone (Android only")
        print("    listens while it is running or recently active)")
        print("  - check the phone is reachable:  nc -vz <ip> 1716")
        print("  - Tailscale carries no UDP broadcast, so the phone must be")
        print("    in customDevices — it is, if the unit logged")
        print("    'set customDevices=' at start")
        return 1

    for device_id in ids:
        try:
            path = device_path(device_id)
            name = await get_any(bus, path, DEVICE_IFACE, ["name"], "?")
            reachable = await get_any(bus, path, DEVICE_IFACE, ["isReachable", "reachable"])
            trusted = await get_any(bus, path, DEVICE_IFACE,
                                    ["isTrusted", "isPaired", "trusted"])
        except SystemExit:
            raise
        except Exception as exc:
            print(f"{device_id}: cannot read properties ({exc})")
            continue

        state = "paired" if trusted else "NOT PAIRED"
        here = "reachable" if reachable else "not reachable"
        print(f"{device_id}  {name!r}  {state}, {here}")

    return 0


async def cmd_pair(bus, args):
    path = device_path(args.device)

    if args.accept:
        _, used = await call_any(bus, path, DEVICE_IFACE, ["acceptPairing", "acceptPair"])
        print(f"accepted the phone's request ({used})")
    else:
        _, used = await call_any(bus, path, DEVICE_IFACE, ["requestPair", "requestPairing"])
        print(f"pairing requested ({used}) — accept it on the phone now")

    for _ in range(int(args.wait)):
        if await get_any(bus, path, DEVICE_IFACE, ["isTrusted", "isPaired", "trusted"]):
            print("paired.")
            return 0
        await asyncio.sleep(1)

    print(f"still not paired after {args.wait}s.")
    print("If the phone showed no prompt, it may be the one waiting on you:")
    print("  kdeconnect-sms pair --accept")
    return 1


async def cmd_unpair(bus, args):
    _, used = await call_any(bus, device_path(args.device), DEVICE_IFACE,
                             ["unpair", "requestUnpair"])
    print(f"unpaired ({used})")
    return 0


async def conversation_iface(bus, path):
    """The conversations-style interface at `path`, if any.

    Matched on capability rather than on a fixed name: an interface offering
    activeConversations *is* the one, whatever it is called. The name has been
    stable so far, but the object path it lives on has not, and this build
    exposes an `sms` node that does not carry it at all.
    """
    try:
        node = await bus.introspect(SERVICE, path)
    except Exception:
        return None, []

    found = []
    for record in node.interfaces:
        if record.name.startswith("org.freedesktop.DBus"):
            continue
        found.append(record.name)
        methods = {m.name for m in record.methods}
        if methods & MESSAGING_METHODS:
            return record.name, found
    return None, found


async def resolve_sms(bus, device_id):
    """Find the conversations API, returning (object path, interface name).

    Searches the device's plugin nodes and one level below them rather than
    trying a hardcoded path: `.../sms` is where the SMS plugin lives, but it
    is not necessarily where the conversations adaptor is registered.
    """
    base = device_path(device_id)
    node = await bus.introspect(SERVICE, base)

    paths = [base] + [f"{base}/{child.name}" for child in node.nodes]
    for path in list(paths):
        try:
            sub = await bus.introspect(SERVICE, path)
        except Exception:
            continue
        paths.extend(f"{path}/{child.name}" for child in sub.nodes)

    seen = {}
    for path in paths:
        iface, present = await conversation_iface(bus, path)
        if iface:
            return path, iface
        if present:
            seen[path] = present

    listing = "\n".join(f"  {p}\n    {ifaces}" for p, ifaces in sorted(seen.items()))
    raise SystemExit(
        f"no conversations interface anywhere under {base}.\n\n"
        f"what is actually exposed:\n{listing}\n\n"
        f"An `sms` node with no conversations interface usually means the KDE\n"
        f"Connect app has not been granted SMS permission on the phone — the\n"
        f"plugin loads either way, but only registers the messaging API once\n"
        f"it can actually read messages. Grant it in the app, then reconnect."
    )


async def cmd_paths(bus, args):
    path = device_path(args.device)
    xml = await bus.introspect(SERVICE, path)

    print(f"child nodes of {path}:")
    for node in xml.nodes:
        print(f"  {node.name}")
    print()

    sms_path, iface = await resolve_sms(bus, args.device)
    print(f"conversations interface: {iface}")
    print(f"                     at: {sms_path}")
    xml = await bus.introspect(SERVICE, sms_path)
    for record in xml.interfaces:
        if record.name == iface:
            print_interface(record)
    return 0


async def collect(bus, path, iface, seconds):
    """Subscribe to every signal on `iface`, ask for the threads, and print.

    Signals are the only route on this build: there is no activeConversations()
    to read, so the conversation list arrives asynchronously or not at all. The
    match is on the interface rather than on named signals, so whatever this
    version emits is captured without having to know its name first.
    """
    await raw_call(
        bus, "/org/freedesktop/DBus", "org.freedesktop.DBus", "AddMatch", "s",
        [f"type='signal',interface='{iface}',path='{path}'"],
        destination="org.freedesktop.DBus",
    )

    received = []

    def handler(msg):
        if msg.message_type != MessageType.SIGNAL:
            return
        if msg.interface != iface or msg.path != path:
            return
        received.append(msg.member)
        print(f"\n===== {msg.member}  (signature {msg.signature!r}) =====")
        for item in msg.body:
            render(item)

    bus.add_message_handler(handler)

    known = {sig.name for sig in await members(bus, path, iface, "signals")}
    print(f"signals on {iface}: {sorted(known) or 'none declared'}")

    _, used = await call_any(
        bus, path, iface, ["requestAllConversations", "requestAllConversationThreads"]
    )
    print(f"called {used}()")

    # Some builds also expose a synchronous list; use it when it is there.
    if any(m.name == "activeConversations" and not m.in_args
           for m in await members(bus, path, iface, "methods")):
        body, _ = await call_any(bus, path, iface, ["activeConversations"])
        active = body[0] if body else []
        print(f"\nactiveConversations returned {len(active)} item(s)")
        for index, item in enumerate(active):
            print(f"===== conversation {index} =====")
            render(item)

    if seconds is None:
        print("\nlistening; send yourself a text. Ctrl-C to stop.")
        await asyncio.get_running_loop().create_future()

    print(f"\nwaiting {seconds}s for the phone to answer...")
    await asyncio.sleep(seconds)

    if received:
        print(f"\nreceived {len(received)} signal(s): {sorted(set(received))}")
    else:
        print("\nNothing arrived. Either there are no SMS threads, the phone")
        print("is not reachable, or KDE Connect on the phone has not been")
        print("granted SMS permission — the plugin loads without it, which is")
        print("why the interface exists but stays silent.")
    return 0


async def cmd_dump(bus, args):
    path, iface = await resolve_sms(bus, args.device)
    return await collect(bus, path, iface, args.wait)


async def cmd_listen(bus, args):
    path, iface = await resolve_sms(bus, args.device)
    return await collect(bus, path, iface, None)


async def cmd_send(bus, args):
    path, iface = await resolve_sms(bus, args.device)

    # addresses is `av` — a list of variants wrapping the address string, not
    # a list of bare strings. Three arguments selects sendSms(av,s,av) over
    # the four-argument overload that also takes a SIM subscription id.
    _, used = await call_any(
        bus, path, iface, ["sendSms", "sendWithoutConversation"],
        [Variant("s", args.to)], args.text, [],
    )
    print(f"called {used}()")
    print(f"handed to the phone for delivery to {args.to}")
    print("KDE Connect does not report back whether the network accepted it;")
    print("check the phone's messaging app to confirm it actually went out.")
    return 0


async def cmd_export(bus, args):
    """Print this machine's identity and trust store as JSON for the vault.

    Pairing is bilateral and the phone's half needs a human to accept it once.
    Everything on this side is files, though, so once that has happened the
    state can go into the vault and stop being machine state — after which any
    host installing the same certificate is the same device to the phone.
    """
    import json

    config_dir = os.environ.get("KDECONNECT_CONFIG_DIR")
    if not config_dir:
        raise SystemExit(
            "KDECONNECT_CONFIG_DIR is not set; run this through the "
            "kdeconnect-sms wrapper rather than directly."
        )

    base = os.path.join(config_dir, "kdeconnect")
    files = {
        "certificate": "certificate.pem",
        "privateKey": "privateKey.pem",
        "config": "config",
        "trustedDevices": "trusted_devices",
    }

    out = {}
    for key, name in files.items():
        path = os.path.join(base, name)
        try:
            with open(path) as fh:
                out[key] = fh.read().rstrip("\n").split("\n")
        except FileNotFoundError:
            raise SystemExit(f"{path} does not exist — has the daemon ever run?")

    if not out["trustedDevices"] or out["trustedDevices"] == [""]:
        print("warning: trusted_devices is empty — nothing is paired yet\n",
              file=sys.stderr)

    print(json.dumps(out, indent=4, ensure_ascii=False))
    print(
        "\nKeep this in the vault, and set the host's services.kdeconnect.identity\n"
        "from it in its host file.",
        file=sys.stderr,
    )
    return 0


# --------------------------------------------------------------------------- main

COMMANDS = {
    "introspect": cmd_introspect,
    "export": cmd_export,
    "devices": cmd_devices,
    "pair": cmd_pair,
    "unpair": cmd_unpair,
    "paths": cmd_paths,
    "dump": cmd_dump,
    "listen": cmd_listen,
    "send": cmd_send,
}

NEEDS_DEVICE = {"pair", "unpair", "paths", "dump", "listen", "send"}


async def run(args):
    # export only reads files, so it must work when the daemon is down — that
    # is exactly when you want to inspect what pairing state exists on disk.
    if args.command == "export":
        return await cmd_export(None, args)

    bus = await connect()
    await ensure_daemon(bus)

    if args.command in NEEDS_DEVICE and not args.device:
        ids = await list_device_ids(bus)
        if len(ids) != 1:
            raise SystemExit(
                f"expected exactly one device, found {len(ids)}: {ids}\n"
                f"Pass --device explicitly; `devices` lists them."
            )
        args.device = ids[0]
        print(f"using device {args.device}\n")

    return await COMMANDS[args.command](bus, args)


def main():
    parser = argparse.ArgumentParser(
        description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter
    )
    parser.add_argument("--device", help="KDE Connect device id (default: the only one)")

    # --device again on every subcommand that takes one, so both
    # `kdeconnect-sms --device X pair` and the far more natural
    # `kdeconnect-sms pair --device X` work. SUPPRESS is the point: without
    # it, the subparser's absent default would overwrite a value given before
    # the subcommand with None.
    device_opt = argparse.ArgumentParser(add_help=False)
    device_opt.add_argument("--device", default=argparse.SUPPRESS,
                            help="KDE Connect device id (default: the only one)")

    sub = parser.add_subparsers(dest="command", required=True)

    introspect = sub.add_parser("introspect", help="dump an object's D-Bus interface")
    introspect.add_argument("--path", help=f"object path (default {DAEMON_PATH})")

    sub.add_parser("devices", help="list devices and their pairing state")
    sub.add_parser("export", help="print identity and trust store as JSON for the vault")

    pair = sub.add_parser("pair", help="pair with the phone (no GUI needed)",
                          parents=[device_opt])
    pair.add_argument("--accept", action="store_true",
                      help="accept a request the phone already sent, rather than sending one")
    pair.add_argument("--wait", type=float, default=60,
                      help="seconds to wait for pairing to complete (default 60)")

    sub.add_parser("unpair", help="forget the pairing", parents=[device_opt])
    sub.add_parser("paths", help="locate the SMS interface and show its signatures", parents=[device_opt])

    dump = sub.add_parser("dump", help="print conversations verbatim",
                          parents=[device_opt])
    dump.add_argument("--wait", type=float, default=5.0,
                      help="seconds to wait for the phone to answer (default 5)")

    sub.add_parser("listen", help="print conversation signals as they arrive", parents=[device_opt])

    send = sub.add_parser("send", help="send an SMS", parents=[device_opt])
    send.add_argument("--to", required=True, help="destination phone number")
    send.add_argument("--text", required=True, help="message body")

    args = parser.parse_args()
    # SUPPRESS means the attribute is absent rather than None when unset.
    if not hasattr(args, "device"):
        args.device = None

    try:
        return asyncio.run(run(args))
    except KeyboardInterrupt:
        return 0
    except SystemExit:
        raise
    except Exception as exc:
        print(f"error: {type(exc).__name__}: {exc}", file=sys.stderr)
        return 1


if __name__ == "__main__":
    sys.exit(main())
''
