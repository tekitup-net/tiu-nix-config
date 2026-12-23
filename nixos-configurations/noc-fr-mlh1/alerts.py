"""Tell Discord when a router, a BGP session, a link or the website goes down, and when it is back."""

import json
import os
import re
import subprocess
import sys
import time
import urllib.request
from concurrent.futures import ThreadPoolExecutor
from datetime import datetime, timezone
from http.client import HTTPException

import weathermap

INTERVAL = float(os.environ.get("INTERVAL", 60))
ROUNDS = 3  # bad rounds in a row before an alert: skips short blips
BUSY = 0.8  # share of the capacity
RED, GREEN = 0xD92D20, 0x079455

HOSTS = {
    "fr-par1 (IPv4)": "191.96.88.3",
    "fr-par1 (IPv6)": "2a0c:b641:890:ffff::3",
    "de-dus1 (IPv4)": "191.96.88.1",
    "de-dus1 (IPv6)": "2a0c:b641:890:ffff::1",
    "fr-mlh1 (IPv4)": "191.96.88.2",
    "fr-mlh1 (IPv6)": "2a0c:b641:890:ffff::2",
    "fr-mrs1 (IPv4)": "191.96.88.4",
    "fr-mrs1 (IPv6)": "2a0c:b641:890:ffff::4",
    "router-fr-mlh1 (IPv4)": "191.96.88.64",
    "router-fr-mlh1 (IPv6)": "2a0c:b641:891:ffff::1",
    "OPNsense": "191.96.88.65",
    "Smolder": "191.96.88.126",
    "web-fr-mlh1 (IPv4)": "191.96.88.68",
    "web-fr-mlh1 (IPv6)": "2a0c:b641:891:203::2",
    "Internet IPv4 (1.1.1.1)": "1.1.1.1",
    "Internet IPv6 (Cloudflare)": "2606:4700:4700::1111",
}
SITES = ["https://tekitup.net/", "https://geofeed.tekitup.net/geofeed.txt"]
BIRD_ROUTERS = ["fr-par1", "de-dus1", "fr-mlh1", "fr-mrs1"]
IGNORED_SESSIONS = {"BGP_IXFABRIC_RS1_V6"}  # idle since 2026-12-16
SESSION = re.compile(r"^(\w+) +BGP +\S+ +(\w+) ", re.M)


# Each check returns {what is watched: True if fine, False if not, None if unknown}.


def check_hosts():
    result = subprocess.run(["fping", "-r2", "-t1000", *HOSTS.values()], capture_output=True, text=True)
    alive = {line.split()[0] for line in result.stdout.splitlines() if line.endswith("is alive")}
    return {f"{name}: not answering ping": address in alive for name, address in HOSTS.items()}


def check_site(url):
    try:
        with urllib.request.urlopen(url, timeout=10):  # raises on an HTTP error or a bad certificate
            return True
    except (OSError, HTTPException):
        return False


def check_sessions(answers):
    return {
        f"{router}: BGP session {name} down": state == "up"
        for router, text in answers.items()
        for name, state in SESSION.findall(text or "")
        if name not in IGNORED_SESSIONS
    }


def check_links(before, after):
    checks = {}
    tunnels = [link for link in weathermap.EDGE if link[2]]
    links = [
        *weathermap.between_routers(before, after, weathermap.BACKBONE),
        *weathermap.to_neighbours(before, after, tunnels + weathermap.PORTS),
    ]
    for a, b, note, capacity, forth, back, *_ in links:
        name = f"Link {a} – {b}" + (f" ({note})" if note else "")
        backup = ", traffic is on the backup" if note == "GRE over IPv4" else ""
        known = None not in (forth, back)
        checks[f"{name}: down{backup}"] = forth > 0 and back > 0 if known else None
        checks[f"{name}: over {BUSY:.0%} of its capacity"] = max(forth, back) < BUSY * capacity * 1e6 if known else None
    return checks


class Tracker:
    """Turns rounds of checks into (colour, line), one when a problem lasts and one when it ends."""

    # shortcut: kept in memory, so a restart repeats the alerts of what is still down
    # and forgets what recovered meanwhile; store it in a file if that becomes a nuisance.
    def __init__(self):
        self.bad = {}  # problem: (bad rounds in a row, time of the first)

    def update(self, checks, now):
        lines = []
        for problem, fine in checks.items():
            if fine is None:
                continue
            what, _, state = problem.partition(": ")
            line = f"**{what}**: {state}"
            rounds, since = self.bad.get(problem, (0, now))
            if fine:
                if rounds >= ROUNDS:
                    lines.append((GREEN, f"{line} (lasted {(now - since) / 60:.0f} min)"))
                self.bad.pop(problem, None)
            else:
                self.bad[problem] = (rounds + 1, since)
                if rounds + 1 == ROUNDS:
                    lines.append((RED, line))
        return lines


def embeds(lines, now, size=25):
    """One red and one green embed for the round, more if Discord's 4096 characters could be passed."""
    found = []
    for color, one, many in ((RED, "Problem", "problems"), (GREEN, "Recovered", "recovered")):
        mine = [line for its_color, line in lines if its_color == color]
        for i in range(0, len(mine), size):
            found.append({
                "title": one if len(mine) == 1 else f"{len(mine)} {many}",
                "description": "\n".join(mine[i : i + size]),
                "color": color,
                # Discord shows it in the reader's own time zone.
                "timestamp": datetime.fromtimestamp(now, timezone.utc).isoformat(),
            })
    return found


def send(webhook, embed):
    body = json.dumps({"embeds": [embed], "allowed_mentions": {"parse": []}}).encode()
    headers = {"Content-Type": "application/json", "User-Agent": "noc-alerts"}
    with urllib.request.urlopen(urllib.request.Request(webhook, body, headers), timeout=10):
        pass


def flush(webhook, waiting):
    """Send what is waiting; keep it for the next round if Discord cannot be reached."""
    while waiting:
        try:
            send(webhook, waiting[0])
        except OSError as error:
            # Not the error itself: it could hold the webhook, which is a secret.
            print(f"Discord: {type(error).__name__} {getattr(error, 'code', '')}", file=sys.stderr)
            return
        del waiting[0]


def self_test():
    tracker = Tracker()
    rounds = [True, False, False, True, False, None, False, False, False, True, True]
    got = [tracker.update({"x: down": fine}, minute * 60) for minute, fine in enumerate(rounds)]
    assert got == [[]] * 7 + [[(RED, "**x**: down")], [], [(GREEN, "**x**: down (lasted 5 min)")], []], got
    assert tracker.update({"y": False}, 0) == [] and tracker.update({}, 60) == []

    text = (
        "Name       Proto      Table      State  Since         Info\n"
        "device1    Device     ---        up     2026-12-09 15:00:22  \n"
        "BGP_A_V4   BGP        ---        up     2026-12-09 15:00:34  Established   \n"
        "BGP_B_V6   BGP        ---        start  2026-12-16 16:54:16  Idle          \n"
        "BGP_IXFABRIC_RS1_V6 BGP        ---        start  2026-12-16 16:54:16  Idle          \n"
    )
    got = check_sessions({"r": text, "gone": None})
    assert got == {"r: BGP session BGP_A_V4 down": True, "r: BGP session BGP_B_V6 down": False}, got

    nothing = dict.fromkeys(weathermap.ROUTERS)
    assert set(check_links(nothing, nothing).values()) == {None}
    silent = {name: (0, {}) for name in weathermap.ROUTERS}
    later = {name: (60, {}) for name in weathermap.ROUTERS}
    later["fr-par1"] = (60, {("ens18", "receive", "bytes"): 7e9, ("ens18", "transmit", "bytes"): 1.0})
    silent["fr-par1"] = (0, {("ens18", "receive", "bytes"): 0, ("ens18", "transmit", "bytes"): 0})
    got = check_links(silent, later)
    assert got["Link fr-par1 – Webconex (ens18): down"] is True
    assert got["Link fr-par1 – Webconex (ens18): over 80% of its capacity"] is False
    assert got["Link fr-par1 – fr-mlh1 (GRE over IPv4): down, traffic is on the backup"] is False

    got = embeds([(RED, "a"), (GREEN, "b"), (RED, "c")], 0)
    assert [(e["title"], e["description"], e["color"]) for e in got] == [("2 problems", "a\nc", RED), ("Recovered", "b", GREEN)], got
    assert got[0]["timestamp"] == "1970-01-01T00:00:00+00:00"
    everything = [(RED, f"**{problem}** (lasted 99999 min)") for problem in check_links(nothing, nothing)] * 3
    got = embeds(everything, 0)
    assert sum(e["description"].count("\n") + 1 for e in got) == len(everything)
    assert max(len(e["description"]) for e in got) <= 4096


def main(webhook_file):
    with open(webhook_file, encoding="utf-8") as file:
        webhook = file.read().strip()
    tracker, waiting, before = Tracker(), [], None
    with ThreadPoolExecutor(10) as pool:
        while True:
            started = time.monotonic()
            hosts = pool.submit(check_hosts)
            sites = {url: pool.submit(check_site, url) for url in SITES}
            birds = {r: pool.submit(weathermap.get, weathermap.ROUTERS[r], 8000, "/bird?q=show+protocols") for r in BIRD_ROUTERS}
            after = dict(zip(weathermap.ROUTERS, pool.map(weathermap.fetch, weathermap.ROUTERS.values())))
            checks = hosts.result() | check_sessions({r: answer.result() for r, answer in birds.items()})
            checks |= {f"{url}: not answering": answer.result() for url, answer in sites.items()}
            if before:
                checks |= check_links(before, after)
            now = time.time()
            waiting += embeds(tracker.update(checks, now), now)
            del waiting[:-200]
            flush(webhook, waiting)
            before = after
            time.sleep(max(1, INTERVAL - (time.monotonic() - started)))


if __name__ == "__main__":
    self_test() if sys.argv[1] == "--self-test" else main(sys.argv[1])
