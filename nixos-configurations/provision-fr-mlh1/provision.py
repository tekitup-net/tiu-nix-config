#!/usr/bin/env python3
"""Give each student who signs in to the panel their VM: the one they have, or a new one
with the system and the size they choose there. Erase and make again, delete, or change the size
of the VM of those who ask for it.
Let two VMs through the firewall when both owners want it.

The panel answers as soon as someone asks for something. What failed is tried again where it stopped,
and a restart loses nothing.
"""

import hashlib
import ipaddress
import itertools
import json
import os
import re
import sqlite3
import ssl
import subprocess
import sys
import time
import urllib.error
import urllib.parse
import urllib.request

PVE_URL = os.environ.get("PVE_URL", "https://10.30.10.212:8006")  # HV-MUL-TIU-ISLAND, it answers for the whole cluster
PANEL = os.environ.get("PANEL", "pve-panel@191.96.88.69")
DATA = os.environ.get("DATA", "/var/lib/provision")  # infra.db
SECRETS = os.environ.get("CREDENTIALS_DIRECTORY", ".")  # pve_token, ssh_key
INTERVAL = 30  # seconds, only while the panel does not answer

# The certificate of a node is signed by the cluster and names its IP address. Python also wants
# a "key usage" that Proxmox does not put in its CA. The signature and the address are still checked.
TLS = ssl.create_default_context(cafile=os.environ.get("PVE_CA"))
TLS.verify_flags &= ~ssl.VERIFY_X509_STRICT

NODES = ["HV-MUL-TIU-ISLAND", "HV-MUL-TIU-MOUNTAIN", "HV-MUL-TIU-SEA"]
STORAGE = "proxmox-storage"
POOL = "customers"
# The panel has the same list. See README.md to add one.
SYSTEMS = {"ubuntu-26.04", "debian-13", "almalinux-10", "nixos-26.11"}
UNFINISHED = "provisioning"  # tag of a VM that is not ready yet
SEIZED = "seizure"  # a tag that an admin puts: the VM is evidence. The panel shows it as suspended
IPV4 = ipaddress.ip_network("10.40.20.0/24")
IPV4_GATEWAY = "10.40.20.254"
IPV6 = ipaddress.ip_network("2a0c:b641:891:1::/64")
IPV6_GATEWAY = "2a0c:b641:891:1::1"
VM = {
    "cores": 2,
    "memory": 4096,
    "cpu": "host",
    "ostype": "l26",
    "agent": "enabled=1",
    "onboot": 1,
    "scsihw": "virtio-scsi-single",
    "serial0": "socket",
    "vga": "serial0",
    # cache=writeback: on NFS, a confirmed write took 1.9 ms without it and takes 0.25 ms with it. A flush of the VM is still obeyed.
    # No discard=on: Proxmox counts the space that a VM frees as writes, so deleting 1 GB stopped its writes for 10 s.
    "virtio0": f"{STORAGE}:0,import-from={STORAGE}:import/%s.qcow2,iothread=1,cache=writeback",
    "ide2": f"{STORAGE}:cloudinit",
    "boot": "order=virtio0",
    "net0": "virtio,bridge=vmbr0,tag=4020,firewall=1,rate=6.25",
    "nameserver": "2606:4700:4700::1111 2606:4700:4700::1001 1.1.1.1 1.0.0.1",
    "ciuser": "student",
    # No upgrade of every package at the first start: it took AlmaLinux more than 10 minutes. The images are fresh.
    "ciupgrade": 0,
    "cicustom": f"vendor={STORAGE}:snippets/student-vendor.yaml",
}
DISK = 32  # GB
# Reads that jump around move the heads of the disks of the NAS, which all share: they keep the lower limit.
DISK_SPEED = "mbps_rd=100,mbps_wr=100,iops_rd=1000,iops_wr=2000,iops_rd_max=2000,iops_wr_max=4000"
MAX_SERVERS = 5  # for one person
MAX_EXTRA = 60  # VMs that are not the first one of a person, for everybody: each one keeps an address for good
MAX_MEMORY = 380  # GB used on all the nodes, then only first VMs: two nodes must be able to run everything during an update
DISK_STEP = 50  # GB: Proxmox stops a resize after 10 seconds, and 400 GB at once takes longer
MAX_SIZE = {"cores": 16, "memory": 65536, "disk": 500}  # MB, GB: a stolen panel must not ask for a whole node
# Pairs of VMs of two different people that may talk to each other: a stolen panel must not undo the isolation of all the students.
MAX_LINKS = 30
MAX_ADDED = 200  # new people a day in the list of members of the panel: enough for a new school year, and a stolen panel cannot add without end
MAX_SEIZED = 5  # VMs with the tag seizure at once, however they got it: a stolen panel must not stop the VMs of all the students
MAX_RUNNERS = 30  # VMs of CI runners at once, for everybody: 4 GB each, and a stolen panel must not ask for more
# A CI runner: no key and no console, nobody signs in. Its first start asks the panel what to run, see runner-vendor.yaml.
RUNNER = {"cores": 2, "memory": 4096, "cicustom": f"vendor={STORAGE}:snippets/runner-vendor.yaml", "tags": ["runner"]}
RUNNER_DISK = 30  # GB
MAX_ERASED = 20  # VMs a day, reinstalled or deleted, for everybody: a stolen panel must not erase all of them
FIREWALL = {"enable": 1, "macfilter": 1, "ipfilter": 1, "ndp": 1, "dhcp": 1, "radv": 0, "policy_in": "DROP", "policy_out": "ACCEPT"}
# The group of the datacenter that keeps a student away from the others and from our networks,
# and what it must block. Proxmox starts a VM whose group is missing, so we check it ourselves.
ISOLATION = "student-isolation"
BLOCKED = {"10.0.0.0/8", "172.16.0.0/12", "192.168.0.0/16", "100.64.0.0/10", "169.254.0.0/16", str(IPV6), "fe80::/10"}
# From first to last.
RULES = [
    {"type": "out", "action": "DROP", "proto": "tcp", "dport": "25"},  # spam
    {"type": "group", "action": ISOLATION, "iface": "net0"},
    {"type": "in", "action": "ACCEPT"},  # every port: the security of the VM is up to the student
]


class Refused(Exception):
    """A human has to look at it."""


class Full(Exception):
    """There is no room for it: the student is told, and asks for something smaller."""


def log(*words):
    print(*words, flush=True)


def secret(name):
    with open(f"{SECRETS}/{name}") as file:
        return file.read()


def pve(method, path, **params):
    """Call the API of Proxmox, and wait for the end of the task it starts."""
    url, data = f"{PVE_URL}/api2/json{path}", urllib.parse.urlencode(params)
    if method in ("GET", "DELETE"):
        url, data = f"{url}?{data}", ""
    headers = {"Authorization": f"PVEAPIToken={secret('pve_token').strip()}"}
    request = urllib.request.Request(url, data.encode() or None, headers, method=method)
    try:
        with urllib.request.urlopen(request, timeout=60, context=TLS) as answer:
            result = json.load(answer)["data"]
    except urllib.error.HTTPError as error:
        raise OSError(f"{method} {path}: {error.code} {error.reason} {error.read(500).decode(errors='replace')}") from None
    if isinstance(result, str) and result.startswith("UPID:"):
        task = f"/nodes/{result.split(':')[1]}/tasks/{urllib.parse.quote(result, safe='')}/status"
        deadline = time.monotonic() + 900
        while (status := pve("GET", task))["status"] == "running":
            if time.monotonic() > deadline:
                raise OSError(f"{method} {path}: still running after 15 minutes")
            time.sleep(2)
        # "WARNINGS: 1" is a success with a remark.
        if status["exitstatus"] != "OK" and not status["exitstatus"].startswith("WARNINGS"):
            raise OSError(f"{method} {path}: {status['exitstatus']}")
    return result


def panel(*words):
    """Run one of the orders the panel accepts: see provisioning.py of panel-fr-mlh1, which refuses all the others."""
    command = ["ssh", "-i", f"{SECRETS}/ssh_key", "-o", "BatchMode=yes", "-o", "ConnectTimeout=10", PANEL, *map(str, words)]
    result = subprocess.run(command, capture_output=True, text=True, timeout=60)
    if result.returncode:
        raise OSError(f"panel {words[0]}: {result.stderr.strip()[-300:]}")
    return result.stdout.splitlines()


def ssh_keys(email):
    """The public keys that the student gave to the panel, as Proxmox wants them."""
    # Proxmox makes no VM at all with a key that ssh-keygen refuses: without it, there is still the console.
    check = ["ssh-keygen", "-l", "-f", "-"]
    good = lambda key: not subprocess.run(check, input=key, capture_output=True, text=True, timeout=10).returncode
    keys = [key for key in panel("keys", email) if good(key)]
    return {"sshkeys": urllib.parse.quote("\n".join(keys), safe="")} if keys else {}


def size_of(email):
    """The size that this person chose in the panel for their next VM, or {} for the usual one."""
    words = " ".join(panel("size", email)).split()
    return checked_size(words) if words else {}


def checked_size(words):
    size = dict(zip(MAX_SIZE, map(int, words)))
    if len(words) != len(MAX_SIZE) or any(not 0 < size[key] <= MAX_SIZE[key] for key in size):
        raise Refused(f"the size {words} is not between 0 and {MAX_SIZE}")
    return size


def user_id(who):
    """who: an address, or "address 2" for their second VM: an address has no space."""
    return f"{who}@Microsoft-SSO"  # as Proxmox names them: the addresses in infra.db depend on it


def owner_tag(who):
    """The tag that says in Proxmox whose VM it is. A tag has no "@"."""
    email = who.split()[0].lower().removesuffix("@epitech.eu")
    return "owner-" + re.sub("[^a-z0-9_.+-]", "_", email)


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
    # What an erased VM was like, written before it is erased.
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
                if email not in known and today >= MAX_ADDED:
                    if email not in LATE:
                        log(f"{email}: in the list of the panel, but already {MAX_ADDED} new people in a day: not before tomorrow")
                    LATE.add(email)
                    continue
                database.execute("INSERT INTO members (email) VALUES (?) ON CONFLICT (email) DO UPDATE SET active = 1", (email,))
                log(f"{email}: in the list of members of the panel from now on")
            for email in sorted(email for email, active in known.items() if active and email not in asked):
                database.execute("UPDATE members SET active = 0 WHERE email = ?", (email,))
                log(f"{email}: no longer in the list of members of the panel")
    return {email for (email,) in database.execute("SELECT email FROM members WHERE active")}


def find(database, who):
    query = "SELECT vmid, ipv4_address, ipv6_address FROM assignments WHERE user_id = ? COLLATE NOCASE"
    return database.execute(query, (user_id(who),)).fetchone()


def servers(database, email):
    """What infra.db knows of each VM of this person, then the name of the next one, with None."""
    for number in itertools.count(1):
        who = f"{email} {number}" if number > 1 else email
        row = find(database, who)
        yield who, row
        if row is None:
            return


def reserve(database, who, node, guests):
    """Keep a VM number and addresses for this student, for good."""
    if " " in who:
        [extra] = database.execute("SELECT COUNT(*) FROM assignments WHERE user_id LIKE '% %'").fetchone()
        if extra >= MAX_EXTRA or int(who.split()[1]) > MAX_SERVERS:
            raise Full(f"already {extra} VMs that are not the first one of a person, or too many for this one")
    used = {row[0] for row in database.execute("SELECT ipv4_address FROM assignments")} | {IPV4_GATEWAY}
    ipv4 = next((str(ip) for ip in IPV4.hosts() if str(ip) not in used), None)
    if ipv4 is None:
        raise Refused(f"no IPv4 address left in {IPV4}")
    suffix = int(hashlib.sha256(user_id(who).encode()).hexdigest()[-16:], 16)
    [last] = database.execute("SELECT COALESCE(MAX(vmid), 999) FROM assignments").fetchone()
    vmid = last + 1
    while vmid in guests:
        vmid += 1
    with database:
        database.execute(
            "INSERT INTO assignments (user_id, ipv4_address, ipv6_address, node, vmid) VALUES (?, ?, ?, ?, ?)",
            (user_id(who), ipv4, str(IPV6[suffix]), node, vmid),
        )
    return find(database, who)


def check_room(node, memory):
    if node["maxmem"] - node["mem"] < memory * 2**20:
        raise Full(f"{node['node']} has less than {memory} MB of free memory")


def online_nodes():
    nodes = [n for n in pve("GET", "/nodes") if n["node"] in NODES and n["status"] == "online"]
    if not nodes:
        raise OSError("no node is online")
    return nodes


def check_total(nodes, memory):
    used = sum(node["mem"] for node in nodes) / 2**30
    if used + memory / 1024 > MAX_MEMORY:
        raise Full(f"the nodes use {used:.0f} GB, {memory} MB more is over {MAX_MEMORY} GB")


def freest_node(memory, extra=False):
    nodes = online_nodes()
    if extra:
        check_total(nodes, memory)
    best = min(nodes, key=lambda n: n["mem"] / n["maxmem"])
    check_room(best, memory)
    return best["node"]


def check_isolation():
    out = [r for r in pve("GET", f"/cluster/firewall/groups/{ISOLATION}") if r["type"] == "out" and r.get("enable")]
    whole = [r for r in out if r["action"] == "DROP" and not {"proto", "dport", "source"} & r.keys()]
    blocked = {net for r in whole for net in r.get("dest", "").split(",")}
    if BLOCKED - blocked or any(r["action"] == "ACCEPT" for r in out):
        raise Refused(f"the group {ISOLATION} does not block {sorted(BLOCKED - blocked)}, or accepts something: no new VM")


def set_firewall(path, addresses):
    """Set the whole firewall of a VM, and check it: Proxmox puts each new rule first."""
    firewall = f"{path}/firewall"
    pve("PUT", f"{firewall}/options", **FIREWALL)
    if "ipfilter-net0" not in {s["name"] for s in pve("GET", f"{firewall}/ipset")}:
        pve("POST", f"{firewall}/ipset", name="ipfilter-net0")
    known = {ipaddress.ip_network(entry["cidr"]) for entry in pve("GET", f"{firewall}/ipset/ipfilter-net0")}
    for address in addresses:
        if ipaddress.ip_network(address) not in known:
            pve("POST", f"{firewall}/ipset/ipfilter-net0", cidr=address)
    for _ in pve("GET", f"{firewall}/rules"):
        pve("DELETE", f"{firewall}/rules/0")
    for rule in reversed(RULES):
        pve("POST", f"{firewall}/rules", enable=1, **rule)
    found = sorted(pve("GET", f"{firewall}/rules"), key=lambda rule: rule["pos"])
    if [{key: str(rule.get(key)) for key in wanted} for rule, wanted in zip(found, RULES)] != RULES or len(found) != len(RULES):
        raise Refused(f"{path}: the firewall is not what was asked, the VM stays off")
    if not all(rule.get("enable") for rule in found):
        raise Refused(f"{path}: a firewall rule is off, the VM stays off")


def create(who, system, vmid, ipv4, ipv6, node, speed=DISK_SPEED, **kept):
    tags = kept.pop("tags", [])
    log(f"{who}: creating VM {vmid} with {system} on {node} ({ipv4}, {ipv6})")
    pve(
        "POST",
        f"/nodes/{node}/qemu",
        vmid=vmid,
        name=new_name(vmid),
        description=f"Student: {who.split()[0]}\n\nSystem: {system}\n\nIPv4: {ipv4}\n\nIPv6: {ipv6}",
        pool=POOL,
        ipconfig0=f"ip={ipv4}/{IPV4.prefixlen},gw={IPV4_GATEWAY},ip6={ipv6}/{IPV6.prefixlen},gw6={IPV6_GATEWAY}",
        **{**VM, "virtio0": ",".join(filter(None, [VM["virtio0"] % system, speed])), **kept},
    )
    # The list of Proxmox is late: it may still miss this VM, or show the one just erased.
    return mark({"vmid": vmid, "node": node, "name": new_name(vmid), "status": "stopped", "pool": POOL}, who, tags)


def vm_name(vmid):
    return f"vps-{vmid}"


def new_name(vmid):
    return f"new-{vmid}"


def check_owner(guest, who):
    """infra.db says whose VM it is. Its number alone is not enough: Proxmox could have another machine there."""
    if guest["name"] != new_name(guest["vmid"]) and owner_tag(who) not in tags_of(guest):
        raise Refused(f"VM {guest['vmid']}, {guest['name']}, does not have the tag {owner_tag(who)}: it is not changed")


def mark(guest, who, tags=()):
    """Give a VM just created its name and its tags, at once: until then, its name says that it is not ready."""
    # Not in its creation: Proxmox checks the right to set a tag before it puts the VM in the pool, which gives this right.
    if guest["name"] == new_name(guest["vmid"]) and guest.get("pool") == POOL:
        change = {"name": vm_name(guest["vmid"]), "tags": ";".join(dict.fromkeys([UNFINISHED, owner_tag(who), *tags]))}
        pve("PUT", f"/nodes/{guest['node']}/qemu/{guest['vmid']}/config", **change)
        guest.update(change)
    return guest


def tags_of(guest):
    return [tag for tag in re.split("[;, ]", guest.get("tags", "")) if tag]


def grow(path, disk):
    """Bring the disk to its size in steps. After a failure, it goes on from the size it has."""
    number, unit = re.search(r"\bsize=(\d+)([MGT])", pve("GET", f"{path}/config")["virtio0"]).groups()
    size = int(number) * {"M": 1 / 1024, "G": 1, "T": 1024}[unit]
    for step in [*range(DISK_STEP, disk, DISK_STEP), disk]:
        if step > size:
            pve("PUT", f"{path}/resize", disk="virtio0", size=f"{step}G")


def finish(guest, addresses, disk):
    """What is left between a new VM and a running one. Can be done twice."""
    path = f"/nodes/{guest['node']}/qemu/{guest['vmid']}"
    if guest["status"] != "running":
        grow(path, disk)
        check_isolation()
        set_firewall(path, addresses)
        pve("POST", f"{path}/status/start")
    pve("PUT", f"{path}/config", tags=";".join(tag for tag in tags_of(guest) if tag != UNFINISHED))


def get_guests():
    return {guest["vmid"]: guest for guest in pve("GET", "/cluster/resources", type="vm")}


JUST_SEIZED = {}  # VM: when, for a minute. The list of Proxmox shows a new tag 10 seconds late.


def seize(vmid, dry_run=False):
    """Stop a VM that an admin suspended in the panel, and keep it as it is. Once: an admin may start it to look at it."""
    guests = get_guests()
    guest = guests.get(vmid)
    if not guest or guest.get("pool") != POOL or guest.get("type", "qemu") != "qemu":
        raise Refused(f"VM {vmid} is not a VM of the pool {POOL}: seize it by hand")
    path = f"/nodes/{guest['node']}/qemu/{vmid}"
    if SEIZED in tags_of(guest):
        return
    tags = tags_of(pve("GET", f"{path}/config"))  # the list is late
    if SEIZED in tags:
        return
    recent = {number for number, when in JUST_SEIZED.items() if time.monotonic() - when < 60}
    if len(recent | {number for number, other in guests.items() if SEIZED in tags_of(other)}) >= MAX_SEIZED:
        raise Refused(f"already {MAX_SEIZED} VMs have the tag {SEIZED}, look at who asks for it")
    if dry_run:
        return log(f"would seize VM {vmid}")
    JUST_SEIZED[vmid] = time.monotonic()
    pve("POST", f"{path}/status/stop")
    pve("PUT", f"{path}/config", tags=";".join([*tags, SEIZED]), onboot=0, protection=1)
    log(f"VM {vmid}: seized")


def serve(database, email, system, dry_run=False):
    """Bring one student from "no VM in the panel" to "their VM in the panel"."""
    guests, given = get_guests(), {int(vmid) for vmid in panel("servers", email)}
    known = list(servers(database, email))
    if any(row and row[0] in given and SEIZED in tags_of(guests.get(row[0], {})) for _, row in known):
        return  # no other VM, and the panel says why
    who, row = next((who, row) for who, row in known if row is None or row[0] not in given)
    if dry_run:
        guest = guests.get(row[0]) if row else None
        if guest is None:
            log(f"{who}: would create a VM, system: {system}")
        else:
            check_owner(guest, who)
            log(f"{email}: would give VM {row[0]}, pool {guest.get('pool', 'missing')}")
        return
    if row is None or row[0] not in guests:
        if system == "-":
            panel("offer", email)
            log(f"{email}: may choose a system")
            return
        if system not in SYSTEMS:
            raise Refused(f"the system {system} is unknown here")
        check_isolation()
        keys = ssh_keys(email)
        size = {key: value for key, value in size_of(email).items() if key != "disk"}
        try:
            node = freest_node(size.get("memory", VM["memory"]), extra=" " in who)
            row = row or reserve(database, who, node, guests)
        except Full as error:
            panel("full", email)
            log(f"{who}: no new VM, {error}")
            return
        guests[row[0]] = create(who, system, *row, node, **size, **keys)
    vmid, *addresses = row
    check_owner(guests[vmid], who)
    guest = mark(guests[vmid], who)
    if UNFINISHED in tags_of(guest) and SEIZED not in tags_of(guest):
        finish(guest, addresses, size_of(email).get("disk", DISK))
    if guest.get("pool") != POOL:
        # Left to a human: the right to do it is the right to delete any VM.
        raise Refused(f"VM {vmid} is not in the pool, on a node run: pveum pool modify {POOL} --vms {vmid}")
    panel("assign", vmid, email)
    log(f"{email}: VM {vmid} is in the panel")


def theirs(database, email, vmid):
    """The VM of a student that they may change: its name in infra.db, what infra.db knows, and Proxmox (None: missing)."""
    who, row = next(((who, row) for who, row in servers(database, email) if row and row[0] == vmid), (email, None))
    guest = get_guests().get(vmid)
    if row is None:
        raise Refused(f"VM {vmid} is not theirs in infra.db, it is not changed")
    if guest:
        if guest.get("pool") != POOL:
            raise Refused(f"VM {vmid} is named {guest['name']}, pool {guest.get('pool', 'missing')}: it is not changed")
        check_owner(guest, who)
        if SEIZED in tags_of(guest):
            raise Refused(f"VM {vmid} has the tag {SEIZED}: it is not changed")
    return who, row, guest


def check_erased(database, but=0):
    query = "SELECT COUNT(*) FROM reinstalls WHERE started_at > datetime('now', '-1 day') AND id != ?"
    if database.execute(query, (but,)).fetchone()[0] >= MAX_ERASED:
        raise Refused(f"already {MAX_ERASED} VMs erased in a day, look at who asks for it")


def erase(guest):
    path = f"/nodes/{guest['node']}/qemu/{guest['vmid']}"
    # Read now: the list of Proxmox is late, and the panel may have taken a minute to answer since the last check.
    if SEIZED in tags_of(pve("GET", f"{path}/config")):
        raise Refused(f"VM {guest['vmid']} has the tag {SEIZED}: it is not changed")
    if guest["status"] != "stopped":
        pve("POST", f"{path}/status/stop")
    pve("DELETE", path)


def remove(database, email, guest):
    """Erase a VM for good. False: Proxmox still lists it, and the next round looks again."""
    vmid = guest["vmid"]
    check_erased(database)
    with database:
        # Counted with the reinstallations, before: a failure must not hide it.
        database.execute("INSERT INTO reinstalls (vmid, kept, state) VALUES (?, 'deleted', 'told')", (vmid,))
    log(f"{email}: deleting VM {vmid}")
    erase(guest)
    # The list of Proxmox is late: told too early, the panel would give them the VM just deleted.
    for _ in range(15):
        time.sleep(2)
        if vmid not in get_guests():
            return True
    return False


def delete(database, email, vmid):
    """Delete the VM of a student. Its number and its addresses stay theirs, for their next one."""
    _, _, guest = theirs(database, email, vmid)
    if guest and not remove(database, email, guest):
        return
    panel("deleted", vmid)
    log(f"{email}: VM {vmid} is deleted")


def runner(database, number, email, state):
    """Make or delete the VM of a CI runner. The panel knows it by its number, and the VM asks the panel what to run."""
    who = f"runner-{number}"  # its name in infra.db. In Proxmox it is a VM of this person, with the tag "runner"
    row, guests = find(database, who), get_guests()
    if state == "deleting":
        guest = guests.get(row[0]) if row else None
        if row and not guest:
            # The list of Proxmox is late and may miss a VM just made. This fails while the number is taken.
            pve("GET", "/cluster/nextid", vmid=row[0])
        if guest:
            if guest.get("pool") != POOL or "runner" not in tags_of(guest):
                raise Refused(f"VM {row[0]}, {guest['name']}, is not a runner of the pool: it is not deleted")
            check_owner(guest, email)
            if not remove(database, email, guest):
                return
        with database:  # unlike the server of a person, its addresses go to the next one
            database.execute("DELETE FROM assignments WHERE user_id = ?", (user_id(who),))
        panel("runner-deleted", number)
        log(f"{email}: runner {number} is deleted")
        return
    if row is None or row[0] not in guests:
        try:
            [live] = database.execute("SELECT COUNT(*) FROM assignments WHERE user_id LIKE 'runner-%'").fetchone()
            if row is None and live >= MAX_RUNNERS:
                raise Full(f"already {live} runners")
            node = freest_node(RUNNER["memory"], extra=True)  # the servers come first
            row = row or reserve(database, who, node, guests)
        except Full as error:
            panel("runner-failed", number, "All our runners are in use. Delete this one and try again later.")
            log(f"{email}: no runner {number}, {error}")
            return
        check_isolation()
        guests[row[0]] = create(email, "debian-13", *row, node, **RUNNER)
    vmid, *addresses = row
    check_owner(guests[vmid], email)
    guest = mark(guests[vmid], email, RUNNER["tags"])
    if UNFINISHED in tags_of(guest) and SEIZED not in tags_of(guest):
        finish(guest, addresses, RUNNER_DISK)
    panel("runner-made", number, vmid, addresses[1])  # its IPv6 address: how the panel knows who asks
    log(f"{email}: runner {number} is VM {vmid}")


def resize(database, email, vmid, *size):
    """Change the size of a VM. The new CPU and memory wait for a restart, which the student does in the panel."""
    size = checked_size(size)
    _, _, guest = theirs(database, email, vmid)
    if guest is None:
        raise Refused(f"VM {vmid} does not exist in Proxmox")
    path = f"/nodes/{guest['node']}/qemu/{vmid}"
    more = size["memory"] - int(pve("GET", f"{path}/config")["memory"])
    try:
        if more > 0:
            nodes = online_nodes()
            check_total(nodes, more)
            check_room(next(node for node in nodes if node["node"] == guest["node"]), more)
    except Full as error:
        panel("full", vmid)
        log(f"{email}: VM {vmid} keeps its size, {error}")
        return
    grow(path, size["disk"])
    pve("PUT", f"{path}/config", cores=size["cores"], sockets=1, memory=size["memory"])
    panel("resized", vmid)
    log(f"{email}: VM {vmid} has a new size, {size}")


def reinstall(database, email, system, vmid, dry_run=False):
    """Erase the VM of a student and make it again: same number, addresses, card, size and speed."""
    if system not in SYSTEMS:
        raise Refused(f"the system {system} is unknown here")
    who, row, guest = theirs(database, email, vmid)
    if dry_run:
        log(f"{email}: would erase VM {vmid} and install {system}")
        return
    _, *addresses = row
    query = "SELECT id, kept, state FROM reinstalls WHERE vmid = ? AND state != 'told'"
    running = database.execute(query, (vmid,)).fetchone()
    if running is None:
        check_isolation()
        if guest is None:
            raise Refused(f"VM {vmid} does not exist in Proxmox")
        check_erased(database)
        config = pve("GET", f"/nodes/{guest['node']}/qemu/{vmid}/config")
        if "firewall=1" not in config["net0"].split(","):
            raise Refused(f"the network card of VM {vmid} has no firewall")
        kept = {key: config[key] for key in ("cores", "memory", "net0") if key in config}
        kept.update(node=guest["node"], tags=tags_of(guest), disk=max(DISK, round(guest["maxdisk"] / 2**30)))
        kept["speed"] = ",".join(re.findall(r"\b(?:mbps|iops)\w*=\d+", config.get("virtio0", "")))
        with database:
            database.execute("INSERT INTO reinstalls (vmid, kept) VALUES (?, ?)", (vmid, json.dumps(kept)))
        running = database.execute("SELECT id, kept, state FROM reinstalls WHERE vmid = ? AND state = 'started'", (vmid,)).fetchone()
    number, kept, state = running[0], json.loads(running[1]), running[2]
    node, disk = kept.pop("node"), kept.pop("disk")
    if state == "started":
        keys = ssh_keys(email)
        if guest:
            mark(guest, who, kept["tags"])
        if guest and UNFINISHED not in tags_of(guest):
            # Again, and counted today: a reinstallation that waited for the panel must not be saved up for another day.
            check_erased(database, number)
            with database:
                database.execute("UPDATE reinstalls SET started_at = datetime('now') WHERE id = ?", (number,))
            log(f"{email}: erasing VM {vmid}")
            erase(guest)
            guest = None
        finish(guest or create(who, system, *row, node, **kept, **keys), addresses, disk)
        # From here, a new try must not erase the new VM.
        with database:
            database.execute("UPDATE reinstalls SET state = 'done' WHERE id = ?", (number,))
    # Its links are not in its new firewall: the other VMs close their side, and the panel asks again for those it wants.
    for a, b in database.execute("SELECT a, b FROM links WHERE ? IN (a, b)", (vmid,)).fetchall():
        let_through(a + b - vmid, addresses[1], False)
        with database:
            database.execute("DELETE FROM links WHERE a = ? AND b = ?", (a, b))
    panel("reinstalled", vmid)
    with database:
        database.execute("UPDATE reinstalls SET state = 'told' WHERE id = ?", (number,))
    log(f"{email}: VM {vmid} has a new system, {system}")


def let_through(vmid, address, allowed):
    """Let a VM open connections to the address of another one, or not any more. Can be done twice."""
    guest = get_guests().get(vmid)
    seized = guest and SEIZED in tags_of(guest)
    if not allowed and (guest is None or seized):
        return
    if seized:
        raise Refused(f"VM {vmid} has the tag {SEIZED}: it is not changed")
    if guest is None or guest.get("pool") != POOL:
        raise Refused(f"VM {vmid} is missing or not in the pool {POOL}")
    rules = f"/nodes/{guest['node']}/qemu/{vmid}/firewall/rules"
    same = [r for r in pve("GET", rules) if (r["type"], r["action"], r.get("dest")) == ("out", "ACCEPT", address)]
    if allowed and not any(rule.get("enable") for rule in same):
        # Proxmox puts a new rule first: before the group that keeps the students apart.
        pve("POST", rules, type="out", action="ACCEPT", dest=address, enable=1, comment="link made in the panel")
    if not allowed:
        for rule in sorted(same, key=lambda rule: -rule["pos"]):
            pve("DELETE", f"{rules}/{rule['pos']}")


def link(database, a, b, allowed):
    known = dict(database.execute("SELECT vmid, ipv6_address FROM assignments WHERE vmid IN (?, ?)", (a, b)))
    if a == b or len(known) != 2:
        raise Refused(f"VM {a} or VM {b} is not in infra.db: link them by hand")
    rows = database.execute("SELECT vmid, user_id FROM assignments")
    owner = {vmid: user.removesuffix(user_id("")).split()[0].lower() for vmid, user in rows}
    between = [pair for pair in database.execute("SELECT a, b FROM links") if owner.get(pair[0]) != owner.get(pair[1])]
    if allowed and owner[a] != owner[b] and len(between) >= MAX_LINKS:
        raise Refused(f"already {MAX_LINKS} pairs of VMs, look at who asks for them")
    let_through(a, known[b], allowed)
    try:
        let_through(b, known[a], allowed)
    except Exception:
        if allowed:  # no rule stays without its row, which is what the limit counts
            let_through(a, known[b], False)
        raise
    with database:
        database.execute("INSERT INTO links VALUES (?, ?)" if allowed else "DELETE FROM links WHERE a = ? AND b = ?", (a, b))
    log(f"VM {a} and VM {b}: {'linked' if allowed else 'not linked any more'}")


def links(database, lines, dry_run=False):
    """What there is to do between the pairs the panel wants and those the firewall lets through: (name, work, its words)."""
    wanted = {tuple(sorted((int(asker), int(other)))): (asker, other, told) for asker, other, told in map(str.split, lines)}
    query = "SELECT a, b FROM links"
    for pair in sorted(wanted.keys() ^ set(database.execute(query))):
        if dry_run:
            log(f"would {'link' if pair in wanted else 'separate'} the VMs {pair}")
        else:
            yield f"link {pair}", link, (database, *pair, pair in wanted)
    for pair in sorted(wanted.keys() & set(database.execute(query))):  # with those just made
        asker, other, told = wanted[pair]
        if told == "0" and not dry_run:
            yield f"link {pair}", panel, ("linked", asker, other)


def main(dry_run=False):
    database = open_database(f"{DATA}/infra.db")
    if not database.execute("SELECT COUNT(*) FROM assignments").fetchone()[0]:
        # It would give the addresses of the VMs that exist to new students.
        sys.exit(f"{DATA}/infra.db knows no VM: copy the real one there first")
    failures, refused = {}, set()  # email or link: (tries, time of the next one)
    state = []  # of the panel, at the start of a round

    def attempt(name, work, *words):
        tries, after = failures.get(name, (0, 0))
        if time.monotonic() < after:
            return
        try:
            work(*words)
            failures.pop(name, None)
        except Exception as error:  # the next one must be served, whatever this one did
            minutes = min(2**tries, 60)
            failures[name] = tries + 1, time.monotonic() + 60 * minutes
            log(f"{name}: failed, next try in {minutes} min: {error}")

    def serve_everybody(state):
        try:
            waiting = [line.lower().split() for line in panel("list")]
            changes = [line.lower().split() for line in panel("changes")]
            asked = None if dry_run else [line.strip().lower() for line in panel("students")]
        except (OSError, ValueError, subprocess.TimeoutExpired) as error:
            log(f"cannot tell who is waiting: {error}")
            waiting, changes, asked = [], [], None
        students = members(database, asked)  # the list that the admins keep in the panel, tab Members
        # First: a VM that an admin suspends is stopped before anything else is done.
        try:
            for vmid in panel("suspended"):
                attempt(f"seizure of VM {vmid}", seize, int(vmid), dry_run)
        except (OSError, ValueError, subprocess.TimeoutExpired) as error:
            log(f"cannot tell which VMs to suspend: {error}")
        for email, system, *vmid in waiting:
            if email not in students:
                if email not in refused:
                    log(f"{email}: not in the list of students, no VM")
                refused.add(email)
                if system != "!" and not dry_run:
                    attempt(email, panel, "refuse", email)  # the panel tells them, where it would let them wait
                continue
            if system == "?" and not dry_run:
                continue  # the student has not chosen yet
            refused.discard(email)
            if system == "!":
                system = "-"  # in the list since: they get the offer
            if vmid:
                attempt(email, reinstall, database, email, system, int(vmid[0]), dry_run)
            else:
                attempt(email, serve, database, email, system, dry_run)
        for email, vmid, *change in changes:
            # Somebody who is not in the list changes nothing. An admin who deletes their account does: their VMs go with it.
            if email not in students and change != ["delete", "account"]:
                continue
            if dry_run:
                log(f"{email}: would change VM {vmid}: {' '.join(change)}")
            elif change[0] == "delete":
                attempt(f"{email}, deletion of {vmid}", delete, database, email, int(vmid))
            else:
                attempt(f"{email}, size of {vmid}", resize, database, email, int(vmid), *change)
        # The CI runners, after the servers: they take what memory is left.
        try:
            for number, email, what in [] if dry_run else [line.lower().split() for line in panel("runners")]:
                if what == "asked" and email not in students:
                    attempt(f"runner {number}", panel, "runner-failed", int(number), "Your account is not on our list of members.")
                else:
                    attempt(f"runner {number}", runner, database, int(number), email, what)
        except (OSError, ValueError, subprocess.TimeoutExpired) as error:
            log(f"cannot tell which runners to make: {error}")
        # After the reinstallations, which empty the firewall of a VM.
        try:
            for name, work, its_words in links(database, panel("links"), dry_run):
                attempt(name, work, *its_words)
        except (OSError, ValueError, sqlite3.Error, subprocess.TimeoutExpired) as error:
            log(f"cannot tell which VMs to link: {error}")
        if dry_run:
            return None
        # Until someone asks for something, or 25 s for what is tried again.
        return panel("wait", *state)

    while True:
        try:
            state = serve_everybody(state)
        except Exception as error:  # a stolen panel can answer anything: the service must go on, and seize what an admin suspends
            log(f"this round stopped: {error!r}")
            time.sleep(INTERVAL)
        if dry_run:
            return


if __name__ == "__main__":
    main(dry_run="--dry-run" in sys.argv[1:])
