"""The rounds: ask the panel what people want, do it, then wait until someone asks for something.

What failed is tried again where it stopped, and a restart loses nothing.
"""

import logging
import sqlite3
import subprocess
import sys
import time

import ledger
import links
import machine
import panel
import runners
import servers
import settings

# What the panel answers cannot be read: it is down, or it says something else than what its orders give.
UNREADABLE = (OSError, ValueError, sqlite3.Error, subprocess.TimeoutExpired)


class Service:
    def __init__(self, database, dry_run=False):
        self.database, self.dry_run = database, dry_run
        self.failures = {}  # the name of a piece of work: (tries, time of the next one)
        self.refused = set()  # who is not in the list of members, said once in the journal

    def attempt(self, name, work, *words):
        """Do one piece of work. After a failure it waits 1 minute, then 2, 4, up to an hour."""
        tries, after = self.failures.get(name, (0, 0))
        if time.monotonic() < after:
            return
        try:
            work(*words)
            self.failures.pop(name, None)
        except Exception as error:  # the next one must be served, whatever this one did
            minutes = min(2**tries, 60)
            self.failures[name] = tries + 1, time.monotonic() + 60 * minutes
            logging.info(f"{name}: failed, next try in {minutes} min: {error}")

    def part(self, what, work, *words):
        """One part of a round. When the panel cannot be read for it, the other parts are still done."""
        try:
            work(*words)
        except UNREADABLE as error:
            logging.info(f"cannot tell {what}: {error}")

    def round(self, state):
        """Everything the panel asks for now. Then: its new state, once it is no longer the one given, or after 25 s."""
        try:
            waiting = [line.lower().split() for line in panel.ask("list")]
            changes = [line.lower().split() for line in panel.ask("changes")]
            asked = None if self.dry_run else [line.strip().lower() for line in panel.ask("students")]
        except UNREADABLE as error:
            logging.info(f"cannot tell who is waiting: {error}")
            waiting, changes, asked = [], [], None
        members = ledger.members(self.database, asked)  # the list that the admins keep in the panel, tab Members
        # First: a VM that an admin suspends is stopped before anything else is done.
        self.part("which VMs to suspend", self.suspensions)
        self.new_servers(waiting, members)
        self.changes(changes, members)
        # After the servers: the CI runners take what memory is left.
        self.part("which runners to make", self.runners, members)
        # After the reinstallations, which empty the firewall of a VM.
        self.part("which VMs to link", self.links)
        return None if self.dry_run else panel.ask("wait", *state)

    def suspensions(self):
        for vmid in panel.ask("suspended"):
            self.attempt(f"seizure of VM {vmid}", machine.seize, int(vmid), self.dry_run)

    def new_servers(self, waiting, members):
        """Who waits for a server, "email system", and who asked for a new system on one, "email system vmid"."""
        for email, system, *vmid in waiting:
            if email not in members:
                if email not in self.refused:
                    logging.info(f"{email}: not in the list of students, no VM")
                self.refused.add(email)
                if system != panel.TOLD_NO and not self.dry_run:
                    self.attempt(email, panel.ask, "refuse", email)  # the panel tells them, where it would let them wait
                continue
            if system == panel.NO_CHOICE and not self.dry_run:
                continue
            self.refused.discard(email)
            if system == panel.TOLD_NO:
                system = panel.NO_OFFER  # in the list since: they get the offer
            if vmid:
                self.attempt(email, servers.reinstall, self.database, email, system, int(vmid[0]), self.dry_run)
            else:
                self.attempt(email, servers.serve, self.database, email, system, self.dry_run)

    def changes(self, changes, members):
        """What the owners ask for the VMs that exist: "email vmid delete", or "email vmid cores MB GB"."""
        for email, vmid, *change in changes:
            # Somebody who is not in the list changes nothing. An admin who deletes their account does: their VMs go with it.
            if email not in members and change != ["delete", "account"]:
                continue
            if self.dry_run:
                logging.info(f"{email}: would change VM {vmid}: {' '.join(change)}")
            elif change[0] == "delete":
                self.attempt(f"{email}, deletion of {vmid}", servers.delete, self.database, email, int(vmid))
            else:
                self.attempt(f"{email}, size of {vmid}", servers.resize, self.database, email, int(vmid), *change)

    def runners(self, members):
        for number, email, what in [] if self.dry_run else [line.lower().split() for line in panel.ask("runners")]:
            if what == "asked" and email not in members:
                self.attempt(f"runner {number}", panel.ask, "runner-failed", int(number), "Your account is not on our list of members.")
            else:
                self.attempt(f"runner {number}", runners.serve, self.database, int(number), email, what)

    def links(self):
        for name, work, words in links.jobs(self.database, panel.ask("links"), self.dry_run):
            self.attempt(name, work, *words)


def main(dry_run=False):
    database = ledger.open_database(f"{settings.DATA}/infra.db")
    if ledger.is_empty(database):
        # It would give the addresses of the VMs that exist to new students.
        sys.exit(f"{settings.DATA}/infra.db knows no VM: copy the real one there first")
    service, state = Service(database, dry_run), []
    while True:
        try:
            state = service.round(state)
        except Exception as error:  # a stolen panel can answer anything: the service must go on, and seize what an admin suspends
            logging.info(f"this round stopped: {error!r}")
            time.sleep(settings.INTERVAL)
        if dry_run:
            return
