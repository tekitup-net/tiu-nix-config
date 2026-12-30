"""One VM of ours in Proxmox: its name and its tags, its firewall, and how it is made, finished, erased and seized."""

import ipaddress
import logging
import re
import time

import proxmox
import settings
from errors import Refused


def vm_name(vmid):
    return f"vps-{vmid}"


def new_name(vmid):
    """The name of a VM between its creation and its tags: it says that it is not ready."""
    return f"new-{vmid}"


def owner_tag(who):
    """The tag that says in Proxmox whose VM it is. A tag has no "@"."""
    email = who.split()[0].lower().removesuffix("@epitech.eu")
    return "owner-" + re.sub("[^a-z0-9_.+-]", "_", email)


def check_owner(guest, who):
    """infra.db says whose VM it is. Its number alone is not enough: Proxmox could have another machine there."""
    if guest["name"] != new_name(guest["vmid"]) and owner_tag(who) not in proxmox.tags_of(guest):
        raise Refused(f"VM {guest['vmid']}, {guest['name']}, does not have the tag {owner_tag(who)}: it is not changed")


def unfinished(guest):
    tags = proxmox.tags_of(guest)
    return settings.UNFINISHED in tags and settings.SEIZED not in tags


def check_isolation():
    group = proxmox.call("GET", f"/cluster/firewall/groups/{settings.ISOLATION}")
    out = [r for r in group if r["type"] == "out" and r.get("enable")]
    whole = [r for r in out if r["action"] == "DROP" and not {"proto", "dport", "source"} & r.keys()]
    missing = settings.BLOCKED - {net for r in whole for net in r.get("dest", "").split(",")}
    if missing or any(r["action"] == "ACCEPT" for r in out):
        raise Refused(f"the group {settings.ISOLATION} does not block {sorted(missing)}, or accepts something: no new VM")


def set_firewall(path, addresses):
    """Set the whole firewall of a VM, and check it: Proxmox puts each new rule first."""
    firewall = f"{path}/firewall"
    proxmox.call("PUT", f"{firewall}/options", **settings.FIREWALL)
    if "ipfilter-net0" not in {s["name"] for s in proxmox.call("GET", f"{firewall}/ipset")}:
        proxmox.call("POST", f"{firewall}/ipset", name="ipfilter-net0")
    known = {ipaddress.ip_network(entry["cidr"]) for entry in proxmox.call("GET", f"{firewall}/ipset/ipfilter-net0")}
    for address in addresses:
        if ipaddress.ip_network(address) not in known:
            proxmox.call("POST", f"{firewall}/ipset/ipfilter-net0", cidr=address)
    for _ in proxmox.call("GET", f"{firewall}/rules"):
        proxmox.call("DELETE", f"{firewall}/rules/0")
    for rule in reversed(settings.RULES):
        proxmox.call("POST", f"{firewall}/rules", enable=1, **rule)
    found = sorted(proxmox.call("GET", f"{firewall}/rules"), key=lambda rule: rule["pos"])
    asked = [{key: str(rule.get(key)) for key in wanted} for rule, wanted in zip(found, settings.RULES)]
    if asked != settings.RULES or len(found) != len(settings.RULES):
        raise Refused(f"{path}: the firewall is not what was asked, the VM stays off")
    if not all(rule.get("enable") for rule in found):
        raise Refused(f"{path}: a firewall rule is off, the VM stays off")


def create(who, system, place, node, speed=settings.DISK_SPEED, **kept):
    """Make a VM, stopped and without its firewall. kept: what it has that is not as in settings.VM, and its tags."""
    vmid, ipv4, ipv6 = place
    tags = kept.pop("tags", [])
    logging.info(f"{who}: creating VM {vmid} with {system} on {node} ({ipv4}, {ipv6})")
    ip = f"ip={ipv4}/{settings.IPV4.prefixlen},gw={settings.IPV4_GATEWAY}"
    ip6 = f"ip6={ipv6}/{settings.IPV6.prefixlen},gw6={settings.IPV6_GATEWAY}"
    proxmox.call(
        "POST",
        f"/nodes/{node}/qemu",
        vmid=vmid,
        name=new_name(vmid),
        description=f"Student: {who.split()[0]}\n\nSystem: {system}\n\nIPv4: {ipv4}\n\nIPv6: {ipv6}",
        pool=settings.POOL,
        ipconfig0=f"{ip},{ip6}",
        **{**settings.VM, "virtio0": ",".join(filter(None, [settings.VM["virtio0"] % system, speed])), **kept},
    )
    # The list of Proxmox is late: it may still miss this VM, or show the one just erased.
    return mark({"vmid": vmid, "node": node, "name": new_name(vmid), "status": "stopped", "pool": settings.POOL}, who, tags)


def mark(guest, who, tags=()):
    """Give a VM just created its name and its tags, at once: until then, its name says that it is not ready."""
    # Not in its creation: Proxmox checks the right to set a tag before it puts the VM in the pool, which gives this right.
    if guest["name"] == new_name(guest["vmid"]) and guest.get("pool") == settings.POOL:
        change = {"name": vm_name(guest["vmid"]), "tags": ";".join(dict.fromkeys([settings.UNFINISHED, owner_tag(who), *tags]))}
        proxmox.call("PUT", f"{proxmox.path_of(guest)}/config", **change)
        guest.update(change)
    return guest


def grow(path, disk):
    """Bring the disk to its size in steps. After a failure, it goes on from the size it has."""
    number, unit = re.search(r"\bsize=(\d+)([MGT])", proxmox.call("GET", f"{path}/config")["virtio0"]).groups()
    size = int(number) * {"M": 1 / 1024, "G": 1, "T": 1024}[unit]
    for step in [*range(settings.DISK_STEP, disk, settings.DISK_STEP), disk]:
        if step > size:
            proxmox.call("PUT", f"{path}/resize", disk="virtio0", size=f"{step}G")


def finish(guest, place, disk):
    """What is left between a new VM and a running one. Can be done twice."""
    path = proxmox.path_of(guest)
    if guest["status"] != "running":
        grow(path, disk)
        check_isolation()
        set_firewall(path, [place.ipv4, place.ipv6])
        proxmox.call("POST", f"{path}/status/start")
    proxmox.call("PUT", f"{path}/config", tags=";".join(tag for tag in proxmox.tags_of(guest) if tag != settings.UNFINISHED))


def erase(guest):
    path = proxmox.path_of(guest)
    # Read now: the list of Proxmox is late, and the panel may have taken a minute to answer since the last check.
    if settings.SEIZED in proxmox.tags_of(proxmox.call("GET", f"{path}/config")):
        raise Refused(f"VM {guest['vmid']} has the tag {settings.SEIZED}: it is not changed")
    if guest["status"] != "stopped":
        proxmox.call("POST", f"{path}/status/stop")
    proxmox.call("DELETE", path)


JUST_SEIZED = {}  # VM: when, for a minute. The list of Proxmox shows a new tag 10 seconds late.


def seize(vmid, dry_run=False):
    """Stop a VM that an admin suspended in the panel, and keep it as it is. Once: an admin may start it to look at it."""
    guests = proxmox.guests()
    guest = guests.get(vmid)
    if not guest or guest.get("pool") != settings.POOL or guest.get("type", "qemu") != "qemu":
        raise Refused(f"VM {vmid} is not a VM of the pool {settings.POOL}: seize it by hand")
    path = proxmox.path_of(guest)
    if settings.SEIZED in proxmox.tags_of(guest):
        return
    tags = proxmox.tags_of(proxmox.call("GET", f"{path}/config"))  # the list is late
    if settings.SEIZED in tags:
        return
    recent = {number for number, when in JUST_SEIZED.items() if time.monotonic() - when < 60}
    if len(recent | {number for number, other in guests.items() if settings.SEIZED in proxmox.tags_of(other)}) >= settings.MAX_SEIZED:
        raise Refused(f"already {settings.MAX_SEIZED} VMs have the tag {settings.SEIZED}, look at who asks for it")
    if dry_run:
        return logging.info(f"would seize VM {vmid}")
    JUST_SEIZED[vmid] = time.monotonic()
    proxmox.call("POST", f"{path}/status/stop")
    proxmox.call("PUT", f"{path}/config", tags=";".join([*tags, settings.SEIZED]), onboot=0, protection=1)
    logging.info(f"VM {vmid}: seized")
