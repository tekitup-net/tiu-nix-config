"""The servers of a person: give them the one they have or make it, delete it, change its size, install it again."""

import logging
import re
import time

import ledger
import links
import machine
import panel
import proxmox
import settings
from errors import Full, Refused


def serve(database, email, system, dry_run=False):
    """Bring one student from "no VM in the panel" to "their VM in the panel"."""
    guests, given = proxmox.guests(), {int(vmid) for vmid in panel.ask("servers", email)}
    known = list(ledger.servers(database, email))
    if any(place and place.vmid in given and settings.SEIZED in proxmox.tags_of(guests.get(place.vmid, {})) for _, place in known):
        return  # no other VM, and the panel says why
    # The first of their VMs that the panel does not show: one that infra.db knows, or else their next one.
    who, place = next((who, place) for who, place in known if place is None or place.vmid not in given)
    if dry_run:
        guest = guests.get(place.vmid) if place else None
        if guest is None:
            logging.info(f"{who}: would create a VM, system: {system}")
        else:
            machine.check_owner(guest, who)
            logging.info(f"{email}: would give VM {place.vmid}, pool {guest.get('pool', 'missing')}")
        return
    if place is None or place.vmid not in guests:
        place, guest = make(database, email, who, place, system, guests)
        if guest is None:
            return
        guests[place.vmid] = guest
    guest = guests[place.vmid]
    machine.check_owner(guest, who)
    guest = machine.mark(guest, who)
    if machine.unfinished(guest):
        machine.finish(guest, place, panel.size_of(email).get("disk", settings.DISK))
    if guest.get("pool") != settings.POOL:
        # Left to a human: the right to do it is the right to delete any VM.
        raise Refused(f"VM {place.vmid} is not in the pool, on a node run: pveum pool modify {settings.POOL} --vms {place.vmid}")
    panel.ask("assign", place.vmid, email)
    logging.info(f"{email}: VM {place.vmid} is in the panel")


def make(database, email, who, place, system, guests):
    """Make the VM that Proxmox does not have: its place and the VM. Without a VM, the panel was told why."""
    if system == panel.NO_OFFER:
        panel.ask("offer", email)
        logging.info(f"{email}: may choose a system")
        return place, None
    if system not in settings.SYSTEMS:
        raise Refused(f"the system {system} is unknown here")
    machine.check_isolation()
    keys = panel.ssh_keys(email)
    size = {key: value for key, value in panel.size_of(email).items() if key != "disk"}  # the disk grows afterwards
    try:
        node = proxmox.freest_node(size.get("memory", settings.VM["memory"]), extra=" " in who)
        place = place or ledger.reserve(database, who, node, guests)
    except Full as error:
        panel.ask("full", email)
        logging.info(f"{who}: no new VM, {error}")
        return place, None
    return place, machine.create(who, system, place, node, **size, **keys)


def theirs(database, email, vmid):
    """The VM of a student that they may change: its name in infra.db, its place, and what Proxmox lists (None: missing)."""
    who, place = next(((who, place) for who, place in ledger.servers(database, email) if place and place.vmid == vmid), (email, None))
    guest = proxmox.guests().get(vmid)
    if place is None:
        raise Refused(f"VM {vmid} is not theirs in infra.db, it is not changed")
    if guest:
        if guest.get("pool") != settings.POOL:
            raise Refused(f"VM {vmid} is named {guest['name']}, pool {guest.get('pool', 'missing')}: it is not changed")
        machine.check_owner(guest, who)
        if settings.SEIZED in proxmox.tags_of(guest):
            raise Refused(f"VM {vmid} has the tag {settings.SEIZED}: it is not changed")
    return who, place, guest


def remove(database, email, guest):
    """Erase a VM for good. False: Proxmox still lists it, and the next round looks again."""
    vmid = guest["vmid"]
    ledger.check_erased(database)
    # Counted with the reinstallations, before: a failure must not hide it.
    ledger.count_deletion(database, vmid)
    logging.info(f"{email}: deleting VM {vmid}")
    machine.erase(guest)
    # The list of Proxmox is late: told too early, the panel would give them the VM just deleted.
    for _ in range(15):
        time.sleep(2)
        if vmid not in proxmox.guests():
            return True
    return False


def delete(database, email, vmid):
    """Delete the VM of a student. Its number and its addresses stay theirs, for their next one."""
    _, _, guest = theirs(database, email, vmid)
    if guest and not remove(database, email, guest):
        return
    panel.ask("deleted", vmid)
    logging.info(f"{email}: VM {vmid} is deleted")


def resize(database, email, vmid, *size):
    """Change the size of a VM. The new CPU and memory wait for a restart, which the student does in the panel."""
    size = panel.checked_size(size)
    _, _, guest = theirs(database, email, vmid)
    if guest is None:
        raise Refused(f"VM {vmid} does not exist in Proxmox")
    path = proxmox.path_of(guest)
    more = size["memory"] - int(proxmox.call("GET", f"{path}/config")["memory"])
    try:
        if more > 0:
            nodes = proxmox.online_nodes()
            proxmox.check_total(nodes, more)
            proxmox.check_room(next(node for node in nodes if node["node"] == guest["node"]), more)
    except Full as error:
        panel.ask("full", vmid)
        logging.info(f"{email}: VM {vmid} keeps its size, {error}")
        return
    machine.grow(path, size["disk"])
    proxmox.call("PUT", f"{path}/config", cores=size["cores"], sockets=1, memory=size["memory"])
    panel.ask("resized", vmid)
    logging.info(f"{email}: VM {vmid} has a new size, {size}")


def reinstall(database, email, system, vmid, dry_run=False):
    """Erase the VM of a student and make it again: same number, addresses, card, size and speed."""
    if system not in settings.SYSTEMS:
        raise Refused(f"the system {system} is unknown here")
    who, place, guest = theirs(database, email, vmid)
    if dry_run:
        logging.info(f"{email}: would erase VM {vmid} and install {system}")
        return
    # Written in infra.db step by step: a failure, or a restart, goes on where it stopped.
    job = ledger.reinstall_of(database, vmid) or ledger.start_reinstall(database, vmid, kept_of(database, vmid, guest))
    if job.state == "started":
        erase_and_make(database, job, email, who, system, place, guest)
        # From here, a new try must not erase the new VM.
        ledger.reinstall_is(database, job.id, "done")
    # Its links are not in its new firewall: the other VMs close their side, and the panel asks again for those it wants.
    for a, b in ledger.links_of(database, vmid):
        links.let_through(a + b - vmid, place.ipv6, False)
        ledger.set_link(database, a, b, False)
    panel.ask("reinstalled", vmid)
    ledger.reinstall_is(database, job.id, "told")
    logging.info(f"{email}: VM {vmid} has a new system, {system}")


def kept_of(database, vmid, guest):
    """What a VM keeps through its reinstallation, read before it is erased. Refused: it must not be erased."""
    machine.check_isolation()
    if guest is None:
        raise Refused(f"VM {vmid} does not exist in Proxmox")
    ledger.check_erased(database)
    config = proxmox.call("GET", f"{proxmox.path_of(guest)}/config")
    if "firewall=1" not in config["net0"].split(","):
        raise Refused(f"the network card of VM {vmid} has no firewall")
    kept = {key: config[key] for key in ("cores", "memory", "net0") if key in config}
    kept.update(node=guest["node"], tags=proxmox.tags_of(guest), disk=max(settings.DISK, round(guest["maxdisk"] / 2**30)))
    kept["speed"] = ",".join(re.findall(r"\b(?:mbps|iops)\w*=\d+", config.get("virtio0", "")))
    return kept


def erase_and_make(database, job, email, who, system, place, guest):
    """The part of a reinstallation that destroys. Tried again, it erases the old VM once and never the new one."""
    kept = dict(job.kept)
    node, disk = kept.pop("node"), kept.pop("disk")
    keys = panel.ssh_keys(email)
    if guest:
        machine.mark(guest, who, kept["tags"])  # the new one, made by a try that stopped before its tags
    if guest and settings.UNFINISHED not in proxmox.tags_of(guest):
        # Again, and counted today: a reinstallation that waited for the panel must not be saved up for another day.
        ledger.check_erased(database, job.id)
        ledger.count_reinstall_today(database, job.id)
        logging.info(f"{email}: erasing VM {place.vmid}")
        machine.erase(guest)
        guest = None
    machine.finish(guest or machine.create(who, system, place, node, **kept, **keys), place, disk)

