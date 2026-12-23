"""Tell Discord when a router, a BGP session or a link goes down, and when it is back."""

import json
import os
import re
import subprocess
import sys
import time
import urllib.request
from concurrent.futures import ThreadPoolExecutor

import weathermap

INTERVAL = float(os.environ.get("INTERVAL", 60))
ROUNDS = 3  # bad rounds in a row before an alert: skips short blips
BUSY = 0.8  # share of the capacity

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
    "Internet IPv4 (1.1.1.1)": "1.1.1.1",
    "Internet IPv6 (Cloudflare)": "2606:4700:4700::1111",
}
BIRD_ROUTERS = ["fr-par1", "de-dus1", "fr-mlh1", "fr-mrs1"]
IGNORED_SESSIONS = {"BGP_IXFABRIC_RS1_V6"}  # idle since 2026-12-16
SESSION = re.compile(r"^(\w+) +BGP +\S+ +(\w+) ", re.M)


# Each check returns {what is watched: True if fine, False if not, None if unknown}.


def check_hosts():
    result = subprocess.run(["fping", "-r2", "-t1000", *HOSTS.values()], capture_output=True, text=True)
    alive = {line.split()[0] for line in result.stdout.splitlines() if line.endswith("is alive")}
    return {f"{name} : ne répond plus au ping": address in alive for name, address in HOSTS.items()}


def check_sessions(answers):
    return {
        f"{router} : session BGP {name} coupée": state == "up"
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
        name = f"Lien {a} – {b}" + (f" ({note})" if note else "")
        backup = ", le trafic passe par le secours" if note == "GRE over IPv4" else ""
        known = None not in (forth, back)
        checks[f"{name} : coupé{backup}"] = forth > 0 and back > 0 if known else None
        checks[f"{name} : chargé à plus de {BUSY:.0%}"] = max(forth, back) < BUSY * capacity * 1e6 if known else None
    return checks


class Tracker:
    """Turns rounds of checks into messages, one when a problem lasts and one when it ends."""

    # shortcut: kept in memory, so a restart repeats the alerts of what is still down
    # and forgets what recovered meanwhile; store it in a file if that becomes a nuisance.
    def __init__(self):
        self.bad = {}  # problem: (bad rounds in a row, time of the first)

    def update(self, checks, now):
        messages = []
        for problem, fine in checks.items():
            if fine is None:
                continue
            rounds, since = self.bad.get(problem, (0, now))
            if fine:
                if rounds >= ROUNDS:
                    messages.append(f"🟢 Rétabli après {(now - since) / 60:.0f} min — {problem}")
                self.bad.pop(problem, None)
            else:
                self.bad[problem] = (rounds + 1, since)
                if rounds + 1 == ROUNDS:
                    messages.append(f"🔴 {problem}")
        return messages


def batches(messages, limit=1900):
    """Group messages into as few posts as Discord's 2000 characters allow."""
    post = ""
    for message in messages:
        if post and len(post) + len(message) >= limit:
            yield post
            post = ""
        post += message + "\n"
    if post:
        yield post


def send(webhook, text):
    body = json.dumps({"content": text, "allowed_mentions": {"parse": []}}).encode()
    headers = {"Content-Type": "application/json", "User-Agent": "noc-alerts"}
    with urllib.request.urlopen(urllib.request.Request(webhook, body, headers), timeout=10):
        pass


def flush(webhook, waiting):
    """Send what is waiting; keep it for the next round if Discord cannot be reached."""
    for post in list(batches(waiting)):
        try:
            send(webhook, post)
        except OSError as error:
            # Not the error itself: it could hold the webhook, which is a secret.
            print(f"Discord: {type(error).__name__} {getattr(error, 'code', '')}", file=sys.stderr)
            return
        del waiting[: post.count("\n")]


def self_test():
    tracker = Tracker()
    rounds = [True, False, False, True, False, None, False, False, False, True, True]
    got = [tracker.update({"x": fine}, minute * 60) for minute, fine in enumerate(rounds)]
    assert got == [[]] * 7 + [["🔴 x"], [], ["🟢 Rétabli après 5 min — x"], []], got
    assert tracker.update({"y": False}, 0) == [] and tracker.update({}, 60) == []

    text = (
        "Name       Proto      Table      State  Since         Info\n"
        "device1    Device     ---        up     2026-12-09 15:00:22  \n"
        "BGP_A_V4   BGP        ---        up     2026-12-09 15:00:34  Established   \n"
        "BGP_B_V6   BGP        ---        start  2026-12-16 16:54:16  Idle          \n"
        "BGP_IXFABRIC_RS1_V6 BGP        ---        start  2026-12-16 16:54:16  Idle          \n"
    )
    got = check_sessions({"r": text, "gone": None})
    assert got == {"r : session BGP BGP_A_V4 coupée": True, "r : session BGP BGP_B_V6 coupée": False}, got

    nothing = dict.fromkeys(weathermap.ROUTERS)
    assert set(check_links(nothing, nothing).values()) == {None}
    silent = {name: (0, {}) for name in weathermap.ROUTERS}
    later = {name: (60, {}) for name in weathermap.ROUTERS}
    later["fr-par1"] = (60, {("ens18", "receive", "bytes"): 7e9, ("ens18", "transmit", "bytes"): 1.0})
    silent["fr-par1"] = (0, {("ens18", "receive", "bytes"): 0, ("ens18", "transmit", "bytes"): 0})
    got = check_links(silent, later)
    assert got["Lien fr-par1 – Webconex (ens18) : coupé"] is True
    assert got["Lien fr-par1 – Webconex (ens18) : chargé à plus de 80%"] is False
    assert got["Lien fr-par1 – fr-mlh1 (GRE over IPv4) : coupé, le trafic passe par le secours"] is False

    posts = list(batches(["m" * 99] * 50))
    assert [len(p) for p in posts] == [1900, 1900, 1200] and sum(p.count("\n") for p in posts) == 50


def main(webhook_file):
    with open(webhook_file, encoding="utf-8") as file:
        webhook = file.read().strip()
    tracker, waiting, before = Tracker(), [], None
    with ThreadPoolExecutor(10) as pool:
        while True:
            started = time.monotonic()
            hosts = pool.submit(check_hosts)
            birds = {r: pool.submit(weathermap.get, weathermap.ROUTERS[r], 8000, "/bird?q=show+protocols") for r in BIRD_ROUTERS}
            after = dict(zip(weathermap.ROUTERS, pool.map(weathermap.fetch, weathermap.ROUTERS.values())))
            checks = hosts.result() | check_sessions({r: answer.result() for r, answer in birds.items()})
            if before:
                checks |= check_links(before, after)
            now = time.time()
            # Discord shows this in the reader's own time zone.
            waiting += [f"{message} (<t:{now:.0f}:t>)" for message in tracker.update(checks, now)]
            del waiting[:-200]
            flush(webhook, waiting)
            before = after
            time.sleep(max(1, INTERVAL - (time.monotonic() - started)))


if __name__ == "__main__":
    self_test() if sys.argv[1] == "--self-test" else main(sys.argv[1])
