"""infra.db: who has which VM number and addresses, for good, and what the maximums count. All its SQL is here."""

import hashlib
import itertools
import json
import logging
import re
import sqlite3
from typing import NamedTuple

import settings
from errors import Full, Refused


class Place(NamedTuple):
    """What a person keeps for good: the number of a VM and its addresses."""

    vmid: int
    ipv4: str
    ipv6: str


class Reinstall(NamedTuple):
    id: int
    kept: dict  # what the erased VM was like
    state: str  # "started", then "done" once the new VM runs, then "told" once the panel knows


def open_database(path):
    database = sqlite3.connect(path)
    # shortcut: the row of a person stays for ever, with the e-mail address, so that an address never passes to
    # somebody else. French law asks five years after the account ended: give these rows an end before 2031.
    database.execute(
        """CREATE TABLE IF NOT EXISTS assignments (
            id INTEGER PRIMARY KEY AUTOINCREMENT,
            user_id TEXT UNIQUE NOT NULL,
            ipv4_address TEXT UNIQUE NOT NULL,
            ipv6_address TEXT UNIQUE NOT NULL,
            node TEXT NOT NULL,
            vmid INTEGER UNIQUE NOT NULL,
            assigned_at TIMESTAMP DEFAULT CURRENT_TIMESTAMP
        )"""
    )
    # What an erased VM was like, written before it is erased. A deleted VM has a row too: both count for MAX_ERASED.
    database.execute(
        """CREATE TABLE IF NOT EXISTS reinstalls (
            id INTEGER PRIMARY KEY,
            vmid INTEGER NOT NULL,
            kept TEXT NOT NULL,
            started_at TIMESTAMP DEFAULT CURRENT_TIMESTAMP,
            state TEXT NOT NULL DEFAULT 'started'
        )"""
    )
    # The pairs that the firewall lets through now, smaller number first.
    database.execute("CREATE TABLE IF NOT EXISTS links (a INTEGER NOT NULL, b INTEGER NOT NULL, PRIMARY KEY (a, b))")
    # The list of members of the panel, as it was last read. One who is taken out stays here, and counts for its day.
    database.execute("CREATE TABLE IF NOT EXISTS members (email TEXT PRIMARY KEY, at TIMESTAMP DEFAULT CURRENT_TIMESTAMP, active INTEGER NOT NULL DEFAULT 1)")
    return database


def is_empty(database):
    return not database.execute("SELECT COUNT(*) FROM assignments").fetchone()[0]


# ---- The members

LATE = set()  # added in the panel, and told once that it is for another day


def members(database, asked):
    """The list of members that the admins keep in the panel, MAX_ADDED new ones a day. Without an answer of the panel, asked is None."""
    # A stolen panel can answer anything, and these words go into the tags and the names of Proxmox.
    asked = {email for email in asked or () if re.fullmatch(r"[a-z0-9._+-]{1,64}@[a-z0-9.-]{1,64}\.[a-z]{2,24}", email)}
    if asked:  # an empty list is a panel that lost its database, not a decision of an admin: those of before stay
        known = dict(database.execute("SELECT email, active FROM members"))
        with database:
            for email in sorted(asked):
                if known.get(email):
                    continue
                today = database.execute("SELECT COUNT(*) FROM members WHERE at > datetime('now', '-1 day')").fetchone()[0]
                if email not in known and today >= settings.MAX_ADDED:
                    if email not in LATE:
                        logging.info(f"{email}: in the list of the panel, but already {settings.MAX_ADDED} new people in a day: not before tomorrow")
                    LATE.add(email)
                    continue
                database.execute("INSERT INTO members (email) VALUES (?) ON CONFLICT (email) DO UPDATE SET active = 1", (email,))
                logging.info(f"{email}: in the list of members of the panel from now on")
            for email in sorted(email for email, active in known.items() if active and email not in asked):
                database.execute("UPDATE members SET active = 0 WHERE email = ?", (email,))
                logging.info(f"{email}: no longer in the list of members of the panel")
    return {email for (email,) in database.execute("SELECT email FROM members WHERE active")}


# ---- The numbers and the addresses
# A row has a name, "who": an address for the first VM of a person, "address 2" for their second one (an address
# has no space), and "runner-7" for the CI runner that the panel knows as number 7.


def key(who):
    return f"{who}@Microsoft-SSO"  # as Proxmox named the people of the old service: the IPv6 addresses depend on it


def find(database, who):
    query = "SELECT vmid, ipv4_address, ipv6_address FROM assignments WHERE user_id = ? COLLATE NOCASE"
    row = database.execute(query, (key(who),)).fetchone()
    return row and Place(*row)


def servers(database, email):
    """The name and the place of each VM of this person, then the name of their next one, with None."""
    for number in itertools.count(1):
        who = f"{email} {number}" if number > 1 else email
        place = find(database, who)
        yield who, place
        if place is None:
            return


def reserve(database, who, node, taken):
    """Keep a VM number and addresses under this name, for good. taken: the numbers that Proxmox uses."""
    if " " in who:
        [extra] = database.execute("SELECT COUNT(*) FROM assignments WHERE user_id LIKE '% %'").fetchone()
        if extra >= settings.MAX_EXTRA or int(who.split()[1]) > settings.MAX_SERVERS:
            raise Full(f"already {extra} VMs that are not the first one of a person, or too many for this one")
    used = {row[0] for row in database.execute("SELECT ipv4_address FROM assignments")} | {settings.IPV4_GATEWAY}
    ipv4 = next((str(ip) for ip in settings.IPV4.hosts() if str(ip) not in used), None)
    if ipv4 is None:
        raise Refused(f"no IPv4 address left in {settings.IPV4}")
    suffix = int(hashlib.sha256(key(who).encode()).hexdigest()[-16:], 16)
    [last] = database.execute("SELECT COALESCE(MAX(vmid), 999) FROM assignments").fetchone()
    vmid = last + 1
    while vmid in taken:
        vmid += 1
    with database:
        database.execute(
            "INSERT INTO assignments (user_id, ipv4_address, ipv6_address, node, vmid) VALUES (?, ?, ?, ?, ?)",
            (key(who), ipv4, str(settings.IPV6[suffix]), node, vmid),
        )
    return find(database, who)


def release(database, who):
    """Give the number and the addresses back: only for a CI runner, which is nobody's for good."""
    with database:
        database.execute("DELETE FROM assignments WHERE user_id = ?", (key(who),))


def count_runners(database):
    return database.execute("SELECT COUNT(*) FROM assignments WHERE user_id LIKE 'runner-%'").fetchone()[0]


def owners(database):
    """Whose each VM is: its number, and the first word of its name."""
    rows = database.execute("SELECT vmid, user_id FROM assignments")
    return {vmid: user.removesuffix(key("")).split()[0].lower() for vmid, user in rows}


def ipv6_of(database, a, b):
    return dict(database.execute("SELECT vmid, ipv6_address FROM assignments WHERE vmid IN (?, ?)", (a, b)))


# ---- What was erased


def check_erased(database, but=0):
    query = "SELECT COUNT(*) FROM reinstalls WHERE started_at > datetime('now', '-1 day') AND id != ?"
    if database.execute(query, (but,)).fetchone()[0] >= settings.MAX_ERASED:
        raise Refused(f"already {settings.MAX_ERASED} VMs erased in a day, look at who asks for it")


def count_deletion(database, vmid):
    with database:
        database.execute("INSERT INTO reinstalls (vmid, kept, state) VALUES (?, 'deleted', 'told')", (vmid,))


def reinstall_of(database, vmid):
    """The reinstallation of this VM that is not over, or None."""
    row = database.execute("SELECT id, kept, state FROM reinstalls WHERE vmid = ? AND state != 'told'", (vmid,)).fetchone()
    return row and Reinstall(row[0], json.loads(row[1]), row[2])


def start_reinstall(database, vmid, kept):
    with database:
        database.execute("INSERT INTO reinstalls (vmid, kept) VALUES (?, ?)", (vmid, json.dumps(kept)))
    return reinstall_of(database, vmid)


def count_reinstall_today(database, number):
    with database:
        database.execute("UPDATE reinstalls SET started_at = datetime('now') WHERE id = ?", (number,))


def reinstall_is(database, number, state):
    with database:
        database.execute("UPDATE reinstalls SET state = ? WHERE id = ?", (state, number))


# ---- The pairs of VMs that may talk to each other


def links(database):
    return set(database.execute("SELECT a, b FROM links"))


def links_of(database, vmid):
    return database.execute("SELECT a, b FROM links WHERE ? IN (a, b)", (vmid,)).fetchall()


def set_link(database, a, b, linked):
    with database:
        database.execute("INSERT INTO links VALUES (?, ?)" if linked else "DELETE FROM links WHERE a = ? AND b = ?", (a, b))
