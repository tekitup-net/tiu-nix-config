"""The CI runners: one VM for each, that nobody signs in to. The panel knows it by a number, and the VM asks the panel what to run."""

import logging

import ledger
import machine
import panel
import proxmox
import servers
import settings
from errors import Full, Refused


def serve(database, number, email, state):
    """Make the VM of a runner that the panel has as "asked", or delete the one it has as "deleting"."""
    who = f"runner-{number}"  # its name in infra.db. In Proxmox it is a VM of this person, with the tag "runner"
    place, guests = ledger.find(database, who), proxmox.guests()
    if state == "deleting":
        delete(database, number, email, who, place, guests)
    else:
        make(database, number, email, who, place, guests)


def make(database, number, email, who, place, guests):
    if place is None or place.vmid not in guests:
        try:
            live = ledger.count_runners(database)
            if place is None and live >= settings.MAX_RUNNERS:
                raise Full(f"already {live} runners")
            node = proxmox.freest_node(settings.RUNNER["memory"], extra=True)  # the servers come first
            place = place or ledger.reserve(database, who, node, guests)
        except Full as error:
            panel.ask("runner-failed", number, "All our runners are in use. Delete this one and try again later.")
            logging.info(f"{email}: no runner {number}, {error}")
            return
        machine.check_isolation()
        guests[place.vmid] = machine.create(email, "debian-13", place, node, **settings.RUNNER)
    guest = guests[place.vmid]
    machine.check_owner(guest, email)
    guest = machine.mark(guest, email, settings.RUNNER["tags"])
    if machine.unfinished(guest):
        machine.finish(guest, place, settings.RUNNER_DISK)
    panel.ask("runner-made", number, place.vmid, place.ipv6)  # its IPv6 address: how the panel knows who asks
    logging.info(f"{email}: runner {number} is VM {place.vmid}")


def delete(database, number, email, who, place, guests):
    guest = guests.get(place.vmid) if place else None
    if place and not guest:
        # The list of Proxmox is late and may miss a VM just made. This fails while the number is taken.
        proxmox.call("GET", "/cluster/nextid", vmid=place.vmid)
    if guest:
        if guest.get("pool") != settings.POOL or "runner" not in proxmox.tags_of(guest):
            raise Refused(f"VM {place.vmid}, {guest['name']}, is not a runner of the pool: it is not deleted")
        machine.check_owner(guest, email)
        if not servers.remove(database, email, guest):
            return
    ledger.release(database, who)  # unlike the server of a person, its addresses go to the next one
    panel.ask("runner-deleted", number)
    logging.info(f"{email}: runner {number} is deleted")
