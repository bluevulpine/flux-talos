"""Forward a WeatherFlow Tempest hub's UDP broadcasts to Home Assistant on another VLAN.

See README.md for why this exists.
"""

import json
import logging
import os
import socket
import time

LISTEN_IFACE = os.environ.get("LISTEN_IFACE", "")
LISTEN_PORT = int(os.environ.get("LISTEN_PORT", "50222"))
TARGET_HOST = os.environ["TARGET_HOST"]
TARGET_PORT = int(os.environ.get("TARGET_PORT", "50222"))
HUB_SN = os.environ["HUB_SN"]
RESOLVE_SECONDS = 300
REPORT_SECONDS = int(os.environ.get("REPORT_SECONDS", "3600"))
# The hub sends something every few seconds, so this much quiet means it is gone.
QUIET_SECONDS = float(os.environ.get("QUIET_SECONDS", "300"))

log = logging.getLogger("tempest-relay")


def from_our_hub(data):
    """True for a message from our hub, or from a sensor that reports through it."""
    try:
        msg = json.loads(data)
    except (ValueError, RecursionError):
        return False
    return isinstance(msg, dict) and HUB_SN in (msg.get("hub_sn"), msg.get("serial_number"))


class Target:
    """Home Assistant's address, looked up again regularly so that it can move."""

    def __init__(self):
        self.addr = None
        self.next_lookup = 0.0

    def get(self):
        now = time.monotonic()
        if now >= self.next_lookup:
            self.next_lookup = now + (RESOLVE_SECONDS if self.addr else 10)
            try:
                info = socket.getaddrinfo(TARGET_HOST, TARGET_PORT, socket.AF_INET, socket.SOCK_DGRAM)
                addr = info[0][4]
            except OSError as err:
                log.warning("cannot resolve %s: %s (keeping %s)", TARGET_HOST, err, self.addr)
            else:
                if addr != self.addr:
                    log.info("forwarding to %s:%d", *addr)
                self.addr = addr
        return self.addr


def main():
    logging.basicConfig(level=logging.INFO, format="%(asctime)s %(levelname)s %(message)s")
    rx = socket.socket(socket.AF_INET, socket.SOCK_DGRAM)
    if LISTEN_IFACE:
        # Hear the IoT VLAN only, never the cluster network.
        rx.setsockopt(socket.SOL_SOCKET, socket.SO_BINDTODEVICE, LISTEN_IFACE.encode())
    rx.bind(("", LISTEN_PORT))
    rx.settimeout(min(QUIET_SECONDS, 30))
    tx = socket.socket(socket.AF_INET, socket.SOCK_DGRAM)
    log.info("listening on %s port %d for hub %s", LISTEN_IFACE or "all interfaces", LISTEN_PORT, HUB_SN)

    target = Target()
    sent = ignored = failed = 0
    last_heard = last_report = time.monotonic()
    quiet = False
    first = True
    while True:
        try:
            data, source = rx.recvfrom(65535)
        except TimeoutError:
            data = None
        now = time.monotonic()
        if data is not None and from_our_hub(data):
            last_heard = now
            if first or quiet:
                log.info("hearing the hub at %s", source[0])
                first = quiet = False
            addr = target.get()
            try:
                if addr is None:
                    raise OSError("no address for the target")
                tx.sendto(data, addr)
                sent += 1
            except OSError as err:
                failed += 1
                if failed == 1:
                    log.warning("send failed: %s", err)
        elif data is not None:
            ignored += 1
        if not quiet and now - last_heard >= QUIET_SECONDS:
            quiet = True
            log.warning("nothing from the hub for %.0f s", now - last_heard)
        if now - last_report >= REPORT_SECONDS:
            log.info("sent %d, ignored %d, failed %d", sent, ignored, failed)
            sent = ignored = failed = 0
            last_report = now


if __name__ == "__main__":
    main()
