"""Tell Discord when a router, a BGP session, a link or the website goes down, and when it is back.

iPhones get it too, through Bark: the worst rings, the rest is a plain notification. The NOC runs this, and de-dus1 runs the part
that watches Mulhouse from outside (--watch-mulhouse)."""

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
from unittest import mock
from zoneinfo import ZoneInfo

import weathermap

INTERVAL = float(os.environ.get("INTERVAL", 60))
ROUNDS = 3  # bad rounds in a row before an alert: skips short blips
BUSY = 0.8  # share of the capacity
RED, GREEN = 0xD92D20, 0x079455

BARK = os.environ.get("BARK", "https://api.day.app/push")
PAGER = "astreinte-6-pager"  # sound to import in the Bark app; without it the iPhone plays its own
# Phones only make a sound from 8:00 to 23:00.
HOURS = range(*map(int, os.environ.get("HOURS", "8-23").split("-")))
PARIS = ZoneInfo("Europe/Paris")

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
    "panel-fr-mlh1 (IPv4)": "191.96.88.69",
    "panel-fr-mlh1 (IPv6)": "2a0c:b641:891:204::2",
    "gateway-fr-mlh1 (IPv4)": "191.96.88.70",
    "gateway-fr-mlh1 (IPv6)": "2a0c:b641:891:205::2",
    "Internet IPv4 (1.1.1.1)": "1.1.1.1",
    "Internet IPv6 (Cloudflare)": "2606:4700:4700::1111",
}
SITES = [
    "https://tekitup.net/",
    "https://geofeed.tekitup.net/geofeed.txt",
    "https://panel.tekitup.net/healthz",
    "http://191.96.88.70/healthz",  # gateway-fr-mlh1: the websites and the ports of the students
]
BIRD_ROUTERS = ["fr-par1", "de-dus1", "fr-mlh1", "fr-mrs1"]
INTERNET = ["Internet IPv4 (1.1.1.1)", "Internet IPv6 (Cloudflare)"]
# What rings: {name: (bad rounds before it does, what must all be bad)}.
ALARMS = {
    **{router: (ROUNDS, [f"{router} (IPv4)", f"{router} (IPv6)"]) for router in [*BIRD_ROUTERS, "router-fr-mlh1"]},
    "OPNsense": (10, ["OPNsense"]),
    "tekitup.net": (10, ["https://tekitup.net/"]),
}
# Seen from de-dus1: fr-mlh1, router-fr-mlh1 and the NOC.
NOC = "191.96.88.67"
MULHOUSE = ["191.96.88.2", "191.96.88.64", NOC]
ELSEWHERE = ["1.1.1.1", "9.9.9.9"]
IGNORED_SESSIONS = {"BGP_IXFABRIC_RS1_V6"}  # idle since 2026-12-16
SESSION = re.compile(r"^(\w+) +BGP +\S+ +(\w+) ", re.M)


# Each check returns {what is watched: True if fine, False if not, None if unknown}.


def ping(addresses):
    """The addresses that answer."""
    result = subprocess.run(["fping", "-r2", "-t1000", *addresses], capture_output=True, text=True)
    return {line.split()[0] for line in result.stdout.splitlines() if line.endswith("is alive")}


def check_hosts():
    alive = ping(HOSTS.values())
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


def check_alarms(checks):
    """Unknown while the NOC itself has no Internet: everything looks down, and de-dus1 rings for that."""
    fine = {problem.partition(": ")[0]: state for problem, state in checks.items()}
    online = any(fine[name] for name in INTERNET)
    return {alarm: any(fine[name] for name in names) if online else None for alarm, (_, names) in ALARMS.items()}


def check_mulhouse(alive):
    """Unknown while de-dus1 itself has no Internet: the NOC rings for that."""
    online, mulhouse = any(a in alive for a in ELSEWHERE), any(a in alive for a in MULHOUSE)
    return {"Mulhouse": mulhouse if online else None, "The NOC": NOC in alive if online and mulhouse else None}


class Tracker:
    """Turns rounds of checks into (problem, None) when one lasts, (problem, minutes it lasted) when it ends."""

    # shortcut: kept in memory, so a restart repeats the alerts of what is still down
    # and forgets what recovered meanwhile; store it in a file if that becomes a nuisance.
    def __init__(self, patience={}):
        self.patience = patience  # problem: bad rounds before it counts, if not ROUNDS
        self.bad = {}  # problem: (bad rounds in a row, time of the first)

    def update(self, checks, now):
        events = []
        for problem, fine in checks.items():
            if fine is None:
                continue
            needed = self.patience.get(problem, ROUNDS)
            rounds, since = self.bad.get(problem, (0, now))
            if fine:
                if rounds >= needed:
                    events.append((problem, (now - since) / 60))
                self.bad.pop(problem, None)
            else:
                self.bad[problem] = (rounds + 1, since)
                if rounds + 1 == needed:
                    events.append((problem, None))
        return events


def embeds(events, now, size=25):
    """One red and one green embed for the round, more if Discord's 4096 characters could be passed."""
    broken, recovered, found = [], [], []
    for problem, minutes in events:
        what, _, state = problem.partition(": ")
        if minutes is None:
            broken.append(f"**{what}**: {state}")
        else:
            recovered.append(f"**{what}**: {state} (lasted {minutes:.0f} min)")
    for color, one, many, mine in ((RED, "Problem", "problems", broken), (GREEN, "Recovered", "recovered", recovered)):
        for i in range(0, len(mine), size):
            found.append({
                "title": one if len(mine) == 1 else f"{len(mine)} {many}",
                "description": "\n".join(mine[i : i + size]),
                "color": color,
                # Discord shows it in the reader's own time zone.
                "timestamp": datetime.fromtimestamp(now, timezone.utc).isoformat(),
            })
    return found


def post(url, content):
    headers = {"Content-Type": "application/json", "User-Agent": "noc-alerts"}
    with urllib.request.urlopen(urllib.request.Request(url, json.dumps(content).encode(), headers), timeout=10):
        pass


def failed(service, error):
    # Not the error itself: it could hold the webhook or a key, which are secrets.
    print(f"{service}: {type(error).__name__} {getattr(error, 'code', '')}", file=sys.stderr)


def flush(webhook, waiting):
    """Send what is waiting; keep it for the next round if Discord cannot be reached."""
    while waiting:
        try:
            post(webhook, {"embeds": [waiting[0]], "allowed_mentions": {"parse": []}})
        except (OSError, HTTPException) as error:
            failed("Discord", error)
            return
        del waiting[0]


def is_day(now):
    return datetime.fromtimestamp(now, PARIS).hour in HOURS


class Phones:
    """Rings iPhones through Bark. The keys are secrets: who knows one can ring that iPhone."""

    # shortcut: kept in memory, so after a restart nothing says that what rang before is back.
    def __init__(self, keys):
        self.keys = keys
        self.waiting = {}  # (alarm, key): minutes it lasted, None if it is still on
        self.muted = set()  # (alarm, key) that came at night and are still on: they ring in the morning

    def push(self, key, now, **content):
        if not is_day(now):
            content = {"title": content["title"], "body": content["body"], "level": "passive"}  # no sound
        post(BARK, {"device_key": key, "group": "NOC", **content})

    def notify(self, problems, now, most=8):
        """A plain notification, with the default sound. Not sent again if it fails: Discord has it."""
        more = [f"and {len(problems) - most} more"] if len(problems) > most else []
        title = "Problem" if len(problems) == 1 else f"{len(problems)} problems"
        for key in self.keys:
            try:
                self.push(key, now, title=title, body="\n".join(problems[:most] + more))
            except (OSError, HTTPException) as error:
                failed("Bark", error)

    def update(self, events, now):
        for alarm, minutes in events:
            for key in self.keys:
                self.muted.discard((alarm, key))
                if minutes is not None and self.waiting.get((alarm, key), 0) is None:
                    del self.waiting[alarm, key]  # over before it could ring
                else:
                    self.waiting[alarm, key] = minutes
        if is_day(now):
            self.waiting |= dict.fromkeys(self.muted)
            self.muted.clear()
        for (alarm, key), minutes in list(self.waiting.items()):
            if minutes is None:
                # call: the sound loops for 30 seconds.
                push = {"sound": PAGER, "title": f"{alarm} is down", "body": "Details are on Discord.", "level": "critical", "volume": "10", "call": "1"}
            else:
                push = {"title": f"{alarm} is back", "body": f"It was down for {minutes:.0f} min."}
            try:
                self.push(key, now, **push)
                if minutes is None and not is_day(now):
                    self.muted.add((alarm, key))
            except (OSError, HTTPException) as error:
                failed("Bark", error)
                code = getattr(error, "code", None)
                if code is None:
                    return  # Bark cannot be reached: the next round tries again
                if code != 400:
                    continue
                # 400: Bark does not know this key, trying again is useless.
            del self.waiting[alarm, key]


def self_test():
    tracker = Tracker()
    rounds = [True, False, False, True, False, None, False, False, False, True, True]
    got = [tracker.update({"x: down": fine}, minute * 60) for minute, fine in enumerate(rounds)]
    assert got == [[]] * 7 + [[("x: down", None)], [], [("x: down", 5)], []], got
    assert tracker.update({"y": False}, 0) == [] and tracker.update({}, 60) == []

    slow = Tracker({"z": 5})
    assert [slow.update({"z": False}, 0) for _ in range(6)] == [[]] * 4 + [[("z", None)], []]

    fine = {f"{name}: not answering ping": True for name in HOSTS} | {f"{url}: not answering": True for url in SITES}
    assert set(check_alarms(fine).values()) == {True}
    half = fine | {"fr-par1 (IPv4): not answering ping": False}
    assert set(check_alarms(half).values()) == {True}
    assert check_alarms(half | {"fr-par1 (IPv6): not answering ping": False})["fr-par1"] is False
    assert set(check_alarms(dict.fromkeys(fine, False)).values()) == {None}

    def paris(*when):
        return datetime(*when, tzinfo=PARIS).timestamp()

    if HOURS == range(8, 23):
        assert [is_day(paris(2026, month, 1, hour, 59)) for month in (1, 7) for hour in (7, 8, 22, 23)] == [False, True, True, False] * 2
        night, morning, sent = paris(2026, 1, 1, 3), paris(2026, 1, 1, 8), []
        with mock.patch.object(sys.modules[__name__], "post", lambda _, push: sent.append((push["title"], push.get("level"), push.get("sound")))):
            phones = Phones(["key"])
            phones.update([("a", None), ("b", None)], night)
            phones.notify(["c"], night)
            phones.update([("b", 9)], night)
            assert sent == [("a is down", "passive", None), ("b is down", "passive", None), ("Problem", "passive", None), ("b is back", "passive", None)], sent
            sent.clear()
            for now in (morning, morning + 60):
                phones.update([], now)
            phones.update([("a", 300)], morning + 120)
            assert sent == [("a is down", "critical", PAGER), ("a is back", None, None)], sent

    everyone = {*ELSEWHERE, *MULHOUSE}
    assert check_mulhouse(everyone) == {"Mulhouse": True, "The NOC": True}
    assert check_mulhouse(everyone - {NOC}) == {"Mulhouse": True, "The NOC": False}
    assert check_mulhouse({"9.9.9.9"}) == {"Mulhouse": False, "The NOC": None}
    assert check_mulhouse(set()) == {"Mulhouse": None, "The NOC": None}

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

    got = embeds([("a: x", None), ("b: x", 2), ("c: x", None)], 0)
    assert [(e["title"], e["description"], e["color"]) for e in got] == [
        ("2 problems", "**a**: x\n**c**: x", RED),
        ("Recovered", "**b**: x (lasted 2 min)", GREEN),
    ], got
    assert got[0]["timestamp"] == "1970-01-01T00:00:00+00:00"
    everything = [(problem, 99999) for problem in check_links(nothing, nothing)] * 3
    got = embeds(everything, 0)
    assert sum(e["description"].count("\n") + 1 for e in got) == len(everything)
    assert max(len(e["description"]) for e in got) <= 4096


def read(path):
    with open(path, encoding="utf-8") as file:
        return file.read().split()


def watch_mulhouse(keys_file):
    # The NOC gets the time to reboot.
    tracker, phones = Tracker({"The NOC": 10}), Phones(read(keys_file))
    while True:
        started = time.monotonic()
        now = time.time()
        phones.update(tracker.update(check_mulhouse(ping(ELSEWHERE + MULHOUSE)), now), now)
        time.sleep(max(1, INTERVAL - (time.monotonic() - started)))


def main(webhook_file, keys_file):
    [webhook] = read(webhook_file)
    tracker, waiting, before = Tracker(), [], None
    alarms, phones = Tracker({alarm: rounds for alarm, (rounds, _) in ALARMS.items()}), Phones(read(keys_file))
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
            events = tracker.update(checks, now)
            waiting += embeds(events, now)
            del waiting[:-200]
            flush(webhook, waiting)
            phones.update(alarms.update(check_alarms(checks), now), now)
            small = [problem for problem, minutes in events if minutes is None]
            # What comes along with something worse is only on Discord.
            if small and not alarms.bad:
                phones.notify(small, now)
            before = after
            time.sleep(max(1, INTERVAL - (time.monotonic() - started)))


if __name__ == "__main__":
    if sys.argv[1] == "--self-test":
        self_test()
    elif sys.argv[1] == "--watch-mulhouse":
        watch_mulhouse(sys.argv[2])
    else:
        main(*sys.argv[1:])
