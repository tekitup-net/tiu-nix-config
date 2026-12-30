"""What the panel is asked over SSH. It accepts a few orders and refuses all the others: see provisioning.py of panel-fr-mlh1."""

import subprocess
import urllib.parse

import settings
from errors import Refused

# What the order "list" gives as the system of somebody who waits for a server, when it is not the name of one.
NO_OFFER = "-"  # the panel has not let them choose yet
NO_CHOICE = "?"  # they may choose, and have not yet
TOLD_NO = "!"  # the panel told them that they are not in the list of members


def ask(*words):
    """Give one order to the panel. Its answer, line by line."""
    command = ["ssh", "-i", f"{settings.SECRETS}/ssh_key", "-o", "BatchMode=yes", "-o", "ConnectTimeout=10", settings.PANEL, *map(str, words)]
    result = subprocess.run(command, capture_output=True, text=True, timeout=60)
    if result.returncode:
        raise OSError(f"panel {words[0]}: {result.stderr.strip()[-300:]}")
    return result.stdout.splitlines()


def ssh_keys(email):
    """The public keys that the student gave to the panel, as Proxmox wants them."""
    # Proxmox makes no VM at all with a key that ssh-keygen refuses: without it, there is still the console.
    check = ["ssh-keygen", "-l", "-f", "-"]
    good = lambda key: not subprocess.run(check, input=key, capture_output=True, text=True, timeout=10).returncode
    keys = [key for key in ask("keys", email) if good(key)]
    return {"sshkeys": urllib.parse.quote("\n".join(keys), safe="")} if keys else {}


def checked_size(words):
    """"cores MB GB" as a size. A stolen panel must not ask for a whole node."""
    size = dict(zip(settings.MAX_SIZE, map(int, words)))
    if len(words) != len(settings.MAX_SIZE) or any(not 0 < size[key] <= settings.MAX_SIZE[key] for key in size):
        raise Refused(f"the size {words} is not between 0 and {settings.MAX_SIZE}")
    return size


def size_of(email):
    """The size that this person chose in the panel for their next VM, or {} for the usual one."""
    words = " ".join(ask("size", email)).split()
    return checked_size(words) if words else {}
