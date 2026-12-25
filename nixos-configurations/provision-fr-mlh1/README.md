# VMs of the TekitUp students

A student signs in to <https://panel.tekitup.net> with their Epitech account. Within 30 seconds,
this service gives them the VM they already have, or lets them choose a system in the panel, with their
public SSH keys if they want, and creates their VM with it.

- `provision.py`: the whole service. What a VM is made of is at the top.
- `student-vendor.yaml`: what cloud-init does in each new VM. Copy it to the snippets of `proxmox-storage`.
- `update-images.sh`: downloads the systems. Run it on a node of Proxmox, for example each month.
- `/var/lib/provision/infra.db`: who has which VM number and addresses. **The only copy: Proxmox must back
  up this VM.** Without it the service does not start, because it would give the same addresses again.

A student can also ask the panel to reinstall their VM: it is erased and made again, with the same number,
addresses, network card, size and speed. At most 10 a day for everybody, see `MAX_REINSTALLS`. This is the
only thing that erases a VM.

Two students can connect their VMs in the panel, under "Sharing": one types the number of the other VM, its owner
accepts, and this service lets each VM open connections to the IPv6 address of the other. At most 30 pairs for
everybody, see `MAX_LINKS`. All the other VMs stay isolated from them. A VM made by hand is not in `infra.db`: add the
two rules by hand.

A failure is tried again after 1, 2, 4... up to 60 minutes. A VM that is not finished has the tag
`provisioning` and is not in the panel.

    journalctl -fu provision             # what it does
    python3 -m unittest                  # tests, with a fake Proxmox

## What an admin does by hand

The list of the students is encrypted, one address per line. Commit and push after a change:

    sops secrets/provision-fr-mlh1/provision.yaml

- **Give another size:** in the admin pages of the panel, "Limits" of the person, "Size of their next server", before
  they choose a system. `MAX_SIZE` is the maximum. For a VM that exists, change "Hardware" in Proxmox, then stop and
  start it. A reinstall keeps the size, and the speed of the disk and of the network.
- **Give several VMs to a person:** "Number of servers", in the same window. They choose the system of each one. The
  second one is "address 2" in infra.db and its name ends with `-2`. `MAX_SERVERS` and `MAX_EXTRA` are the maximums.
- **Make a VM again:** delete it in Proxmox, then in the admin pages of the panel (it shows "deleted in
  Proxmox") set its customer to "Not assigned". The student gets a new one, with the same number and addresses,
  the size of the panel or the default one, and the system they chose before, or the choice if they never had it.
- **Delete it for good:** first remove the student from the list, then do the same.
- **Block a student and keep the VM:** remove them from the list, set the customer to "Not assigned", stop the VM.

Do not use "Delete server" in the panel: it has no right to delete, so it stops the VM and then fails.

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

The same name goes in `update-images.sh`, in `SYSTEMS` of `provision.py`, and in `SYSTEMS` of our fork of the
panel, <https://github.com/tekitup-net/pve-panel>. Start it once before offering it.
