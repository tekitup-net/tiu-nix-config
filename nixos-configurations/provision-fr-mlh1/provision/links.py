"""Two VMs that may talk to each other, when both owners want it: one rule in the firewall of each."""

import logging

import ledger
import panel
import proxmox
import settings
from errors import Refused


def let_through(vmid, address, allowed):
    """Let a VM open connections to the address of another one, or not any more. Can be done twice."""
    guest = proxmox.guests().get(vmid)
    seized = guest and settings.SEIZED in proxmox.tags_of(guest)
    if not allowed and (guest is None or seized):
        return
    if seized:
        raise Refused(f"VM {vmid} has the tag {settings.SEIZED}: it is not changed")
    if guest is None or guest.get("pool") != settings.POOL:
        raise Refused(f"VM {vmid} is missing or not in the pool {settings.POOL}")
    rules = f"{proxmox.path_of(guest)}/firewall/rules"
    same = [r for r in proxmox.call("GET", rules) if (r["type"], r["action"], r.get("dest")) == ("out", "ACCEPT", address)]
    if allowed and not any(rule.get("enable") for rule in same):
        # Proxmox puts a new rule first: before the group that keeps the students apart.
        proxmox.call("POST", rules, type="out", action="ACCEPT", dest=address, enable=1, comment="link made in the panel")
    if not allowed:
        for rule in sorted(same, key=lambda rule: -rule["pos"]):
            proxmox.call("DELETE", f"{rules}/{rule['pos']}")


def link(database, a, b, allowed):
    """Open the firewall of two VMs to each other, or close it, and write it in infra.db."""
    address = ledger.ipv6_of(database, a, b)
    if a == b or len(address) != 2:
        raise Refused(f"VM {a} or VM {b} is not in infra.db: link them by hand")
    owner = ledger.owners(database)
    between = [pair for pair in ledger.links(database) if owner.get(pair[0]) != owner.get(pair[1])]
    if allowed and owner[a] != owner[b] and len(between) >= settings.MAX_LINKS:
        raise Refused(f"already {settings.MAX_LINKS} pairs of VMs, look at who asks for them")
    let_through(a, address[b], allowed)
    try:
        let_through(b, address[a], allowed)
    except Exception:
        if allowed:  # no rule stays without its row, which is what the limit counts
            let_through(a, address[b], False)
        raise
    ledger.set_link(database, a, b, allowed)
    logging.info(f"VM {a} and VM {b}: {'linked' if allowed else 'not linked any more'}")


def jobs(database, lines, dry_run=False):
    """What there is to do between the pairs the panel wants and those the firewall lets through: (name, work, its words)."""
    wanted = {tuple(sorted((int(asker), int(other)))): (asker, other, told) for asker, other, told in map(str.split, lines)}
    for pair in sorted(wanted.keys() ^ ledger.links(database)):
        if dry_run:
            logging.info(f"would {'link' if pair in wanted else 'separate'} the VMs {pair}")
        else:
            yield f"link {pair}", link, (database, *pair, pair in wanted)
    for pair in sorted(wanted.keys() & ledger.links(database)):  # with those just made
        asker, other, told = wanted[pair]
        if told == "0" and not dry_run:
            yield f"link {pair}", panel.ask, ("linked", asker, other)
