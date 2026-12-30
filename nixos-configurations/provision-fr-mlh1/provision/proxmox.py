"""Proxmox: its API, the list of its VMs, and the room that is left on its nodes."""

import json
import os
import re
import ssl
import time
import urllib.error
import urllib.parse
import urllib.request

import settings
from errors import Full

# The certificate of a node is signed by the cluster and names its IP address. Python also wants
# a "key usage" that Proxmox does not put in its CA. The signature and the address are still checked.
TLS = ssl.create_default_context(cafile=os.environ.get("PVE_CA"))
TLS.verify_flags &= ~ssl.VERIFY_X509_STRICT


def token():
    with open(f"{settings.SECRETS}/pve_token") as file:
        return file.read().strip()


def call(method, path, **params):
    """Call the API of Proxmox, and wait for the end of the task it starts."""
    url, data = f"{settings.PVE_URL}/api2/json{path}", urllib.parse.urlencode(params)
    if method in ("GET", "DELETE"):
        url, data = f"{url}?{data}", ""
    headers = {"Authorization": f"PVEAPIToken={token()}"}
    request = urllib.request.Request(url, data.encode() or None, headers, method=method)
    try:
        with urllib.request.urlopen(request, timeout=60, context=TLS) as answer:
            result = json.load(answer)["data"]
    except urllib.error.HTTPError as error:
        raise OSError(f"{method} {path}: {error.code} {error.reason} {error.read(500).decode(errors='replace')}") from None
    if isinstance(result, str) and result.startswith("UPID:"):
        task = f"/nodes/{result.split(':')[1]}/tasks/{urllib.parse.quote(result, safe='')}/status"
        deadline = time.monotonic() + 900
        while (status := call("GET", task))["status"] == "running":
            if time.monotonic() > deadline:
                raise OSError(f"{method} {path}: still running after 15 minutes")
            time.sleep(2)
        # "WARNINGS: 1" is a success with a remark.
        if status["exitstatus"] != "OK" and not status["exitstatus"].startswith("WARNINGS"):
            raise OSError(f"{method} {path}: {status['exitstatus']}")
    return result


def guests():
    """Every VM of the cluster, by its number. This list is late: it may miss a VM just made, or show one just erased."""
    return {guest["vmid"]: guest for guest in call("GET", "/cluster/resources", type="vm")}


def path_of(guest):
    return f"/nodes/{guest['node']}/qemu/{guest['vmid']}"


def tags_of(guest):
    return [tag for tag in re.split("[;, ]", guest.get("tags", "")) if tag]


def online_nodes():
    nodes = [n for n in call("GET", "/nodes") if n["node"] in settings.NODES and n["status"] == "online"]
    if not nodes:
        raise OSError("no node is online")
    return nodes


def check_room(node, memory):
    if node["maxmem"] - node["mem"] < memory * 2**20:
        raise Full(f"{node['node']} has less than {memory} MB of free memory")


def check_total(nodes, memory):
    used = sum(node["mem"] for node in nodes) / 2**30
    if used + memory / 1024 > settings.MAX_MEMORY:
        raise Full(f"the nodes use {used:.0f} GB, {memory} MB more is over {settings.MAX_MEMORY} GB")


def freest_node(memory, extra=False):
    """The node for a new VM. extra: not the first VM of a person, so only while the nodes are under MAX_MEMORY."""
    nodes = online_nodes()
    if extra:
        check_total(nodes, memory)
    best = min(nodes, key=lambda n: n["mem"] / n["maxmem"])
    check_room(best, memory)
    return best["node"]
