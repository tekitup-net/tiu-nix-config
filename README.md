<p align="center">
  <a href="https://tekitup.net">
    <picture>
      <source media="(prefers-color-scheme: dark)" srcset="https://raw.githubusercontent.com/tekitup-net/website/main/docs/logo-dark.png">
      <img src="https://raw.githubusercontent.com/tekitup-net/website/main/docs/logo-light.png" alt="TekitUp" width="240">
    </picture>
  </a>
</p>

<p align="center">
  <b>tiu-nix-config: the machines of TekitUp, as NixOS configuration.</b><br>
  Eleven machines of AS208674: four backbone routers, an edge router,<br>
  and the services of the association. A push here is a deployment.
</p>

<p align="center">
  <img alt="NixOS" src="https://img.shields.io/badge/NixOS-26.05-5277C3">
  <img alt="BIRD" src="https://img.shields.io/badge/routing-BIRD-1F6FEB">
  <img alt="comin" src="https://img.shields.io/badge/deployed%20by-comin-2EA44F">
  <img alt="sops" src="https://img.shields.io/badge/secrets-sops-B31B1B">
</p>

<p align="center">
  <a href="#the-machines">The machines</a> ·
  <a href="#how-a-change-is-deployed">Deploying</a> ·
  <a href="#tests">Tests</a> ·
  <a href="#where-things-are">Where things are</a> ·
  <a href="#rules">Rules</a>
</p>

## The machines

| Machine | Where | What it does |
|---|---|---|
| `de-dus1` | Düsseldorf | Backbone router: transit and peering. It also watches Mulhouse from outside |
| `fr-par1` | Paris | Backbone router: transit and peering |
| `fr-mlh1` | Mulhouse | Backbone router: the tunnels to the other sites |
| `fr-mrs1` | Marseille | Backbone router, without transit |
| `router-fr-mlh1` | Mulhouse | Edge router: the networks of the association and of its members |
| `panel-fr-mlh1` | Mulhouse | The panel of the members, [panel.tekitup.net](https://panel.tekitup.net) |
| `provision-fr-mlh1` | Mulhouse | Makes the servers that the members ask for in the panel |
| `gateway-fr-mlh1` | Mulhouse | The websites and the ports of the servers of the members |
| `noc-fr-mlh1` | Mulhouse | Alerts, traffic map, latency graphs, [looking glass](https://lg.tekitup.net) |
| `flow-fr-mlh1` | Mulhouse | Keeps which server opened which connection, for an abuse report |
| `web-fr-mlh1` | Mulhouse | [tekitup.net](https://tekitup.net) |

## How a change is deployed

| | |
|---|---|
| **1. Commit, signed** | On your computer, with your key. See [Rules](#rules). |
| **2. Push `main`** | That is the deployment, for all the machines at once. |
| **3. Each machine does the rest** | [comin](https://github.com/nlewo/comin) reads `main` every minute, checks the signature of the last commit, builds its own system and switches to it. |
| **4. Look** | On a machine, `comin status` says which commit it runs, who signed it and how the deployment went. |

To try a change on one machine first, push it to the branch `testing-<machine>`, on top of `main`. The machine
runs it without keeping it for its next start, so a restart undoes it. Then move `main` to the same commit and
delete the branch.

> [!WARNING]
> A commit made on the website of GitHub, or with its "Merge" button, is signed by GitHub and not by one of us:
> the machines refuse it and stay on what they run. A signed commit pushed afterwards makes them go on.

## Tests

Each test starts virtual machines with the real configuration and checks what they do.

```sh
nix build .#checks.x86_64-linux.gateway --no-link -L      # one test
nix build .#nixosConfigurations.fr-mlh1.config.system.build.toplevel --no-link   # the whole system of one machine
```

| Test | What it checks |
|---|---|
| `backbone-dual-tunnel`, `network-fabric-vrf`, `networkd-restart` | the tunnels between the routers, and that a restart of the network cuts nothing |
| `bird-filters` | what BGP accepts and announces |
| `ssh-limits` | one address does not take all the SSH connections |
| `periodic-curl` | the heartbeat of a router reaches its address, which is a secret that the machine does not show |
| `alerts`, `weathermap`, `looking-glass`, `flows` | the tools of the NOC |
| `provision`, `web`, `gateway` | the servers of the members, the panel and the website, the websites and ports |

Nothing runs them by itself: run the ones that your change touches before you push.

## Where things are

| Folder | What is in it |
|---|---|
| `nixos-configurations/<machine>/` | What one machine is and runs |
| `nixos-modules/common-host/` | What every machine has: SSH and its limits, Fail2ban, comin, the keys that may sign a commit |
| `nixos-modules/bird/`, `network-fabric/`, `traffic-shaping/` | BGP, the tunnels and their VRF, the shaping of the links |
| `nixos-modules/` (the others) | Smaller parts that several machines share: the looking glass end of a router, the traffic counters, the local resolver... |
| `nixos-tests/` | The tests above |
| `disko-configurations/` | The disks of the routers |
| `secrets/<machine>/` | The secrets of each machine, encrypted with [sops](https://github.com/getsops/sops). Nothing is in clear here |
| `scripts/` | `build-and-copy-configs.sh` builds the systems on a computer and copies them to the machines, and `add-bark-key.sh` adds one more phone to the alerts |

The code is not here. Each service has its own repository, and this one names the commit that a machine runs:

| Repository | Where its commit is named |
|---|---|
| [`pve-panel`](https://github.com/tekitup-net/pve-panel) | `nixos-configurations/panel-fr-mlh1/package.nix` |
| [`provision`](https://github.com/tekitup-net/provision) | `nixos-configurations/provision-fr-mlh1/source.nix` |
| [`noc`](https://github.com/tekitup-net/noc) | `nixos-configurations/noc-fr-mlh1/source.nix` |
| [`website`](https://github.com/tekitup-net/website) | `nixos-configurations/web-fr-mlh1/source.nix` |
| [`fail2ban-nftables-prefix`](https://github.com/tekitup-net/fail2ban-nftables-prefix) | `nixos-modules/common-host/fail2ban-nftables-prefix.nix` |

After a push in one of them, put its new commit and its hash here: the push of this repository is what deploys.

## Rules

- **Only configuration.** Code goes in its own repository.
- **Signed commits.** A machine deploys a commit only when one of the keys of
  `nixos-modules/common-host/commit-signers/` signed it. To let somebody new deploy, one of the people already
  there adds their key, in a signed commit.
- **`main` is never rewritten.** The machines refuse a history that changed.
- **No secret in clear**, in a file or in a commit message: `secrets/` and sops only.
- **[Conventional Commits](https://www.conventionalcommits.org)**: `type(machine or module): what changed`, in one line.
