# pair-script — the Python behind matrix-server-kdeconnect-pair (autoPair).
#
# Watches the kdeconnect daemon over D-Bus and pairs with every phone and
# tablet that is allowed: it accepts the pairing a phone asks for, and asks a
# phone that is in reach but not paired. Inside this Nix string '' is written
# ''' and ${ as ''${.
{ pkgs }:

pkgs.writeText "pair.py" ''
#!/usr/bin/env python3
"""Pair a headless KDE Connect daemon with every allowed phone and tablet.

A phone asks to pair from its KDE Connect app; the daemon then waits 30
seconds for someone to accept, and on a server nobody would. This accepts
for it, at once, when the phone is of an allowed type (KDE Connect on Android
says "phone" or "tablet") and every address it is linked from is in an
allowed network (by default the tailnet, which only the owner's machines are
on). A request from anywhere else is left to time out, and said so in the log.

It also asks: a phone in reach that is not paired is sent a pairing request,
at most once per --request-every-hours, so a phone the server calls (its
customDevices) only needs "Accept" tapped on it.

A phone paired this way gets only the plugins in --plugins, so it can text
through this machine but not push files to it, read its clipboard, or have
its own notifications and contacts kept here. A phone paired by hand is left
as it is.

The daemon is read with plain D-Bus messages, no introspection: a device's
object appears and goes with the device, and kdeconnectd lists its daemon
interface twice, which trips proxy objects (see sms-script.nix).
"""

import argparse
import asyncio
import ipaddress
import json
import os
import sys
import time

try:
    from dbus_next import BusType, Message, MessageType
    from dbus_next.aio import MessageBus
except ImportError:
    sys.exit("dbus-next is not available; this must run from the Nix wrapper")

SERVICE = "org.kde.kdeconnect"
DAEMON_PATH = "/modules/kdeconnect"
DEVICES_PATH = DAEMON_PATH + "/devices"
DAEMON_IFACE = "org.kde.kdeconnect.daemon"
DEVICE_IFACE = "org.kde.kdeconnect.device"
BUS = "org.freedesktop.DBus"


def log(text):
    print(text, flush=True)


class DBusCallError(Exception):
    pass


class Pairer:
    def __init__(self, args):
        self.types = set(args.types)
        self.networks = [ipaddress.ip_network(n, strict=False) for n in args.networks]
        self.plugins = None if args.plugins is None else set(args.plugins)
        self.request_every = args.request_every_hours * 3600
        self.sweep_seconds = args.sweep_seconds
        self.state_path = args.state
        self.state = self.load_state()
        self.bus = None
        self.wake = asyncio.Event()
        # Requests already logged as refused, so a phone that keeps asking
        # from outside is said once, not every sweep.
        self.refused = set()

    # ------------------------------------------------------------------ state

    def load_state(self):
        try:
            with open(self.state_path) as fh:
                state = json.load(fh)
        except (OSError, ValueError):
            state = {}
        state.setdefault("asked", {})
        state.setdefault("paired", {})
        return state

    def save_state(self):
        temporary = self.state_path + ".tmp"
        with open(temporary, "w") as fh:
            json.dump(self.state, fh, indent=2, sort_keys=True)
        os.replace(temporary, self.state_path)

    # -------------------------------------------------------------------- bus

    async def call(self, path, iface, member, signature="", body=None, destination=SERVICE):
        reply = await self.bus.call(Message(
            destination=destination, path=path, interface=iface,
            member=member, signature=signature, body=body or []))
        if reply.message_type == MessageType.ERROR:
            detail = reply.body[0] if reply.body else reply.error_name
            raise DBusCallError(f"{member}: {detail}")
        return reply.body

    def on_message(self, message):
        # Anything the match rules let through is a device or the daemon
        # changing; which one matters less than looking again.
        if message.message_type == MessageType.SIGNAL:
            self.wake.set()
        return None

    async def connect(self, address):
        if address:
            self.bus = await MessageBus(bus_address=address).connect()
        else:
            self.bus = await MessageBus(bus_type=BusType.SESSION).connect()
        self.bus.add_message_handler(self.on_message)
        for rule in (
            f"type='signal',sender='{SERVICE}',path='{DAEMON_PATH}',interface='{DAEMON_IFACE}'",
            f"type='signal',sender='{SERVICE}',interface='{DEVICE_IFACE}'",
            f"type='signal',sender='{BUS}',interface='{BUS}',member='NameOwnerChanged',arg0='{SERVICE}'",
        ):
            await self.call("/org/freedesktop/DBus", BUS, "AddMatch", "s", [rule], destination=BUS)

    # ------------------------------------------------------------------ rules

    def allowed(self, addresses):
        """Every address the device is linked from lies in an allowed network."""
        if not addresses:
            return False
        for address in addresses:
            try:
                ip = ipaddress.ip_address(address.split("%")[0])
            except ValueError:
                return False
            if not any(ip in network for network in self.networks):
                return False
        return True

    # ------------------------------------------------------------------ sweep

    async def sweep(self):
        try:
            ids = (await self.call(DAEMON_PATH, DAEMON_IFACE, "devices", "bb", [False, False]))[0]
        except DBusCallError as error:
            log(f"KDE Connect is not answering: {error}")
            return
        for device_id in ids:
            try:
                await self.consider(device_id)
            except DBusCallError as error:
                # Gone mid-read (it went out of reach): the next sweep decides.
                log(f"{device_id}: {error}")

    async def consider(self, device_id):
        path = f"{DEVICES_PATH}/{device_id}"
        props = (await self.call(path, "org.freedesktop.DBus.Properties", "GetAll", "s", [DEVICE_IFACE]))[0]
        value = lambda name, default=None: props[name].value if name in props else default
        name = value("name", device_id)
        kind = value("type", "unknown")
        addresses = list(value("reachableAddresses", []))
        label = f"{name} ({device_id[:8]}, {kind}, {', '.join(addresses) or 'not linked'})"

        if kind not in self.types:
            return

        if value("isPairRequestedByPeer", False):
            if self.allowed(addresses):
                await self.call(path, DEVICE_IFACE, "acceptPairing")
                self.state["paired"][device_id] = int(time.time())
                self.save_state()
                log(f"accepted the pairing {label} asked for")
            elif device_id not in self.refused:
                self.refused.add(device_id)
                log(f"not accepting the pairing {label} asked for: not from {', '.join(map(str, self.networks))}")
            return

        paired = value("isPaired", False)
        if (not paired and value("isReachable", False) and not value("isPairRequested", False)
                and self.request_every > 0 and self.allowed(addresses)):
            asked = self.state["asked"].get(device_id, 0)
            if time.time() - asked >= self.request_every:
                await self.call(path, DEVICE_IFACE, "requestPairing")
                self.state["asked"][device_id] = int(time.time())
                self.state["paired"][device_id] = int(time.time())
                self.save_state()
                log(f"asked {label} to pair: tap Accept on it")
            return

        if paired and self.plugins is not None and device_id in self.state["paired"]:
            await self.limit_plugins(path, label, value("supportedPlugins", []))

    async def limit_plugins(self, path, label, supported):
        """Only the plugins wanted, on a phone this paired."""
        for plugin in supported:
            wanted = plugin in self.plugins
            enabled = (await self.call(path, DEVICE_IFACE, "isPluginEnabled", "s", [plugin]))[0]
            if enabled != wanted:
                await self.call(path, DEVICE_IFACE, "setPluginEnabled", "sb", [plugin, wanted])
                log(f"{label}: {plugin} {'on' if wanted else 'off'}")

    # ------------------------------------------------------------------- loop

    async def run(self, address):
        await self.connect(address)
        log(f"pairing every {', '.join(sorted(self.types))} from {', '.join(map(str, self.networks))}")
        while True:
            self.wake.clear()
            await self.sweep()
            try:
                await asyncio.wait_for(self.wake.wait(), timeout=self.sweep_seconds)
                # A burst of signals (one pairing is several) settles first.
                await asyncio.sleep(0.3)
            except asyncio.TimeoutError:
                pass


def main():
    parser = argparse.ArgumentParser(description=__doc__.splitlines()[0])
    parser.add_argument("--types", nargs="+", default=["phone", "tablet"])
    parser.add_argument("--networks", nargs="+", default=["100.64.0.0/10", "fd7a:115c:a1e0::/48"])
    parser.add_argument("--plugins", nargs="*", default=None,
                        help="plugins left on for a phone this pairs; none given: leave them all")
    parser.add_argument("--request-every-hours", type=float, default=24)
    parser.add_argument("--sweep-seconds", type=float, default=10)
    parser.add_argument("--state", required=True)
    args = parser.parse_args()
    try:
        asyncio.run(Pairer(args).run(os.environ.get("DBUS_SESSION_BUS_ADDRESS")))
    except KeyboardInterrupt:
        pass


if __name__ == "__main__":
    main()
''
