# provision-fr-mlh1

The machine that makes the servers of the members: the one they have, or a new one, when they ask for it in the panel.

The service is a repository of its own, <https://github.com/tekitup-net/provision>. Its README says what it does,
what an admin does by hand, and the rights it needs in Proxmox.

Here is only what makes it run on this machine:

- `source.nix`: the commit of the service that runs, and its hash. Changing it and pushing is how a new version is deployed.
- `provision.nix`: the systemd service, its secrets and its state, `/var/lib/provision/infra.db`. **The only copy of
  who has which VM number and addresses: Proxmox must back up this VM.**
- `pve-ca.pem`: the certificate authority of the Proxmox cluster.
- `../../nixos-tests/provision.nix`: the service on two test machines, against the orders that the panel accepts.
