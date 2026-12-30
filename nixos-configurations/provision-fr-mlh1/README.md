# VMs of the TekitUp students

A student signs in to <https://panel.tekitup.net> with their Epitech account. Within a few seconds,
this service gives them the VM they already have, or lets them choose a system in the panel, with their
public SSH keys if they want, and creates their VM with it.

- `provision/`: the service, started with `python3 provision`. Each file is one part of it:
  - `settings.py`: what a VM is made of, and the maximums;
  - `service.py`: the loop. It asks the panel what people want, does it, and waits for the next one who asks;
  - `servers.py`, `runners.py`, `links.py`: what is done for a server, for a CI runner, and for two VMs that talk to each other;
  - `machine.py`: one VM in Proxmox, with its firewall. `proxmox.py`: the API of Proxmox, and the room left on the nodes;
  - `ledger.py`: `infra.db`, with all its SQL. `panel.py`: the orders given to the panel over SSH.
- `test_provision.py`: `python3 -m unittest`, the whole service against a fake Proxmox and a fake panel.
- `student-vendor.yaml`: what cloud-init does in each new VM. Copy it to the snippets of `proxmox-storage`.
- `runner-vendor.yaml`: the same for the VM of a CI runner. Copy it there too. See *CI runners* below.
- `update-images.sh`: downloads the systems. Run it on a node of Proxmox each month: a new VM does not upgrade
  its packages at its first start (`ciupgrade`), so it only has the fixes that its image has.
- `nixos-image.nix`: builds the NixOS image, which nobody publishes. `student-nixos.nix` is the
  `configuration.nix` that the student finds in it. See *The NixOS image* below.
- `/var/lib/provision/infra.db`: who has which VM number and addresses. **The only copy: Proxmox must back
  up this VM.** Without it the service does not start, because it would give the same addresses again.

A student can also ask the panel to reinstall their VM: it is erased and made again, with the same number,
addresses, network card, size and speed.

Each person has a quota for all their VMs together: 4 cores, 8 GB of memory and 80 GB of disk. Within it, they
create a VM with the size they want, change its size, and delete it. The number and the addresses of a deleted VM stay
theirs, for their next one: an old address always leads to the same person. The panel checks the quota. This service
only checks the maximums of `provision/settings.py`, which hold even if the panel is stolen:

- at most 20 VMs erased a day, reinstalled or deleted, for everybody (`MAX_ERASED`);
- above 380 GB of memory used on the three nodes, only first VMs are made (`MAX_MEMORY`): two nodes must be able to
  run everything while the third one is updated. The student then reads that there is no room, and asks for less;
- the size of a VM, the VMs of a person, and all the second VMs (`MAX_SIZE`, `MAX_SERVERS`, `MAX_EXTRA`).

Two students can connect their VMs in the panel, under "Sharing": one types the number of the other VM, its owner
accepts, and this service lets each VM open connections to the IPv6 address of the other. At most 30 pairs for
everybody, see `MAX_LINKS`. All the other VMs stay isolated from them. A VM made by hand is not in `infra.db`: add the
two rules by hand.

A failure is tried again after 1, 2, 4... up to 60 minutes. A VM that is not finished has the tag
`provisioning` and is not in the panel.

    journalctl -fu provision             # what it does
    python3 -m unittest                  # tests, with a fake Proxmox

## CI runners

In the panel, under "CI runners", a member gives the address and the registration token of their project on GitHub,
GitLab, Forgejo or Gitea. This service makes a VM for this runner alone: Debian 13, 2 cores, 4 GB, 30 GB, the tag
`runner` and the tag of its owner, the same firewall as a server. Nobody signs in to it: it has no key and no
console session. A job runs any code, as root with Docker, so a runner is never shared between two people.

At its first start the VM downloads `runner-setup.sh` from the panel and asks it what to run. The panel knows the VM by
its IPv6 address, which the firewall of Proxmox does not let another VM take, and gives the token to this address only,
until the runner says that it is online or that it failed. So the token never goes through Proxmox, and this service
never sees it. The script is in our fork of the panel (`web/customer/runner-setup.sh`): a push changes it.

A runner is not a server: it does not count in the quota, and each person has a number of runners that an admin sets
under "Limits" (0 at first: the service is closed for a person until an admin opens it). Here: at most 30 runner VMs at once (`MAX_RUNNERS`), none above 380 GB of memory used
(`MAX_MEMORY`), and a deleted runner counts in `MAX_ERASED`. Its number and its addresses go to the next VM: in
`infra.db` its name is `runner-N`, the number that the panel gave it, and the line is deleted with the VM.

## What an admin does by hand

infra.db says whose VM it is. In Proxmox, a VM is named after its number, `vps-1051`, and its tag says the same as infra.db,
`owner-first.last`: keep this tag, without it nothing changes this VM any more. The VMs made before 26 December 2026 keep
their long name until they are reinstalled.

The list of the members is kept in the admin pages of the panel, tab "Members": paste many addresses at once, or
"Approve" a person who signed in and is not in it. provision reads it, takes 200 new people a day at most, and keeps
a copy in infra.db for the time the panel does not answer, or answers an empty list.

- **Give more to a person:** in the admin pages of the panel, "Limits" of the person, "Quota". They choose the rest. The
  second VM is "address 2" in infra.db. The speed of the disk and of the network of a VM is
  changed in Proxmox, and a reinstall keeps it.
- **Make a VM again:** delete it in Proxmox, then in the admin pages of the panel (it shows "deleted in
  Proxmox") set its customer to "Not assigned". The student chooses the system and the size of a new one, with the
  same number and addresses. A student can do the same with "Delete server".
- **Delete it for good:** first remove the student from the list, then do the same.
- **Delete a whole account:** in the admin pages of the panel, Customers, "Delete". The panel deletes nothing itself: it
  asks this service for each server and each CI runner, also of somebody who is not in the list any more, and the
  account goes when they are gone. A suspended server, one made by hand or one that is being reinstalled stops it
  before anything is deleted, and the panel says which. If this service does not answer in ten minutes the panel says
  so, and "Delete" again goes on.
- **Find whose an address was, for an abuse report:** the address of a server never goes to somebody else: `infra.db`
  here says whose it is, for good:
  `sudo sqlite3 /var/lib/provision/infra.db "SELECT user_id, vmid, assigned_at FROM assignments WHERE '2a0c:b641:891:1::17' IN (ipv4_address, ipv6_address)"`. A name or a port of the gateway today: the Gateway tab of the admin pages. Anything
  in the past, also the address of a CI runner, which goes to the next one: the audit log of the panel, which keeps
  a line for five years, with the address of a deleted account. On panel-fr-mlh1, with the address, the name or the port:
  `sudo sqlite3 /var/lib/pve-panel/panel.db "SELECT created_at, action, vmid, detail, (SELECT email FROM users WHERE id = user_id) FROM audit_log WHERE detail LIKE '%2a0c:b641:891:1:%'"`.
  Our shared IPv4 address, 191.96.88.119 (191.96.88.65 until 27 December 2026): the connections kept on flow-fr-mlh1, for one year.
- **Seize a VM, for an abuse report:** in the admin pages of the panel, Servers, click "Suspend". Its owner is blocked at
  once, and this service stops the VM, gives it the tag `seizure`, sets Protection to Yes and Start at boot to No (by hand
  in Proxmox: the same four things). The panel shows it as "Suspended" to its owner, who can do nothing with it and gets no
  other one. An admin can still change it in Proxmox, and start it to look at it.
- **Give it back:** first "Lift suspension" in the panel, then in Proxmox remove the tag and set Protection to No. In this
  order: while it is suspended in the panel, this service seizes it again. The panel alone cannot give a VM back, so that
  someone who steals it cannot either. This service refuses to seize a VM when 5 have the tag already (`MAX_SEIZED`), the ones seized by hand included.
- **Block a student and keep the VM:** remove them from the list, set the customer to "Not assigned", stop the VM.

Do not use "Delete server" in the admin pages: the panel has no right to delete, so it stops the VM and then fails.

## Rights in Proxmox

It sees everything, and only changes the VMs of the pool `customers`. On a node:

    pveum role add Provision --privs "Pool.Audit VM.Allocate VM.Audit VM.PowerMgmt VM.Config.CDROM VM.Config.CPU VM.Config.Cloudinit VM.Config.Disk VM.Config.HWType VM.Config.Memory VM.Config.Network VM.Config.Options"
    pveum role add ProvisionStorage --privs "Datastore.AllocateSpace Datastore.Audit"
    pveum role add ProvisionNetwork --privs "SDN.Use"
    pveum user add provision@pve
    pveum acl modify / --users provision@pve --roles PVEAuditor
    pveum acl modify /pool/customers --users provision@pve --roles Provision
    pveum acl modify /storage/proxmox-storage --users provision@pve --roles ProvisionStorage
    pveum acl modify /sdn/zones/localnetwork/vmbr0/4020 --users provision@pve --roles ProvisionNetwork
    pveum user token add provision@pve provision --privsep 0

The group that isolates the students, checked before each creation. The neighbour discovery of IPv6
is accepted before these rules, so the gateway stays reachable:

    G=/cluster/firewall/groups
    pvesh create $G --group student-isolation
    pvesh create $G/student-isolation --type out --action DROP --enable 1 --dest 10.0.0.0/8,172.16.0.0/12,192.168.0.0/16,100.64.0.0/10,169.254.0.0/16
    pvesh create $G/student-isolation --type out --action DROP --enable 1 --dest 2a0c:b641:891:1::/64,fe80::/10

## Adding a system

The same name goes in `update-images.sh`, in `SYSTEMS` of `provision/settings.py`, and in `SYSTEMS` of the
panel, <https://github.com/tekitup-net/pve-panel>. Start it once before offering it.

## The NixOS image

NixOS publishes no image that reads cloud-init, so we build ours, on a computer with Nix and KVM:

    nix-build nixos-image.nix
    scp result/nixos.qcow2 root@NODE:/mnt/pve/proxmox-storage/import/nixos-26.11.qcow2

It follows nothing of `student-vendor.yaml`, which is written for the other systems: the user `student`, the
session on the console, the text shown at sign-in, and the guest agent that only starts when cloud-init has
finished, are in `student-nixos.nix`. Keep that text the same as in `student-vendor.yaml`.

To try an image before it replaces the one in use, start it with QEMU and a disk named `cidata` that holds
`user-data`, `meta-data`, `network-config` and `vendor-data`, as Proxmox makes them.
