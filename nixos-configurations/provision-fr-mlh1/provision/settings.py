"""What a VM is made of, and the maximums, which hold even if the panel is stolen."""

import ipaddress
import os

PVE_URL = os.environ.get("PVE_URL", "https://10.30.10.212:8006")  # HV-MUL-TIU-ISLAND, it answers for the whole cluster
PANEL = os.environ.get("PANEL", "pve-panel@191.96.88.69")
DATA = os.environ.get("DATA", "/var/lib/provision")  # infra.db
SECRETS = os.environ.get("CREDENTIALS_DIRECTORY", ".")  # pve_token, ssh_key
INTERVAL = 30  # seconds, only while the panel does not answer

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
