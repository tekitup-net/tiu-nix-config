{ pkgs, self }:
# The web VM behind router-fr-mlh1, with the addresses, routes and VLAN of the real
# configurations: a stranger must reach both sites, over IPv4 and IPv6. The addresses
# without a machine must not loop between the router and OPNsense.
let
  inherit (pkgs) lib;
  routerConfig = self.nixosConfigurations.router-fr-mlh1.config;
  router = routerConfig.systemd.network;
  web = self.nixosConfigurations.web-fr-mlh1.config.systemd.network;
  vlan = name: {
    inherit (lib.findFirst (n: n.netdevConfig.Name == name) null (lib.attrValues router.netdevs))
      netdevConfig
      vlanConfig
      ;
  };
  plain = {
    networking.useNetworkd = true;
    networking.useDHCP = false;
    networking.nftables.enable = true;
  };
in
pkgs.testers.runNixOSTest {
  name = "web";

  nodes = {
    router = {
      imports = [ plain ];
      virtualisation.vlans = [
        1
        2
      ];
      networking.firewall.enable = false;
      networking.nftables.tables.no-loop = {
        inherit (routerConfig.networking.nftables.tables.no-loop) family content;
      };
      boot.kernel.sysctl = {
        "net.ipv4.conf.all.forwarding" = 1;
        "net.ipv6.conf.all.forwarding" = 1;
      };
      systemd.network = {
        netdevs."30-vm-191-68" = vlan "vm_191_68";
        netdevs."30-opnsense-wan" = vlan "opnsense_wan";
        networks = {
          "10-trunk" = {
            matchConfig.Name = "eth1";
            networkConfig.VLAN = [
              "vm_191_68"
              "opnsense_wan"
            ];
          };
          "10-outside" = {
            matchConfig.Name = "eth2";
            addresses = [
              { Address = "198.51.100.1/24"; }
              { Address = "2001:db8::1/64"; }
            ];
          };
          "30-vm-191-68" = {
            inherit (router.networks."30-vm-191-68")
              matchConfig
              networkConfig
              addresses
              routes
              ;
          };
          "30-opnsense-wan" = {
            inherit (router.networks."30-opnsense-wan")
              matchConfig
              networkConfig
              addresses
              routes
              ;
          };
        };
      };
    };
    opnsense = {
      imports = [ plain ];
      networking.firewall.enable = false;
      boot.kernel.sysctl = {
        "net.ipv4.conf.all.forwarding" = 1;
        "net.ipv6.conf.all.forwarding" = 1;
      };
      systemd.network = {
        netdevs."20-wan" = {
          netdevConfig = {
            Kind = "vlan";
            Name = "wan";
          };
          vlanConfig.Id = 200;
        };
        networks = {
          "10-eth1" = {
            matchConfig.Name = "eth1";
            networkConfig.VLAN = [ "wan" ];
          };
          "30-wan" = {
            matchConfig.Name = "wan";
            addresses = [
              { Address = "169.254.1.2/30"; }
              { Address = "191.96.88.65/32"; }
              { Address = "fe80::200:2/64"; }
              { Address = "2a0c:b641:891:200::65/128"; }
            ];
            routes = [
              { Gateway = "169.254.1.1"; }
              { Gateway = "fe80::200:1"; }
            ];
          };
        };
      };
    };
    web = {
      imports = [
        plain
        { options.environment.persistence = lib.mkOption { type = lib.types.anything; }; }
        ../nixos-configurations/web-fr-mlh1/web.nix
      ];
      # In production, Proxmox tags the frames.
      systemd.network = {
        netdevs."20-uplink" = {
          netdevConfig = {
            Kind = "vlan";
            Name = "uplink";
          };
          vlanConfig.Id = 203;
        };
        networks = {
          "10-eth1" = {
            matchConfig.Name = "eth1";
            networkConfig.VLAN = [ "uplink" ];
          };
          "30-uplink" = {
            matchConfig.Name = "uplink";
            inherit (web.networks."30-uplink") networkConfig addresses routes;
          };
        };
      };
    };
    stranger = {
      imports = [ plain ];
      virtualisation.vlans = [ 2 ];
      systemd.network.networks."10-eth1" = {
        matchConfig.Name = "eth1";
        addresses = [
          { Address = "198.51.100.2/24"; }
          { Address = "2001:db8::2/64"; }
        ];
        routes = [
          { Gateway = "198.51.100.1"; }
          { Gateway = "2001:db8::1"; }
        ];
      };
    };
  };

  testScript = ''
    import re

    start_all()
    web.wait_for_unit("nginx.service")

    site = "${../nixos-configurations/web-fr-mlh1/website}"
    index = stranger.succeed(f"cat {site}/index.html")
    files = {f for f in re.findall(r'assets/[\w.-]+', index)}
    assert len(files) >= 5, files

    for address in ("191.96.88.68", "[2a0c:b641:891:203::2]"):
        def curl(url, options=""):
            return (f"curl -sk -m 10 --resolve '*:80:{address}' --resolve '*:443:{address}' {options} {url}")

        stranger.wait_until_succeeds(curl("https://tekitup.net/", "-f"), timeout=60)
        assert stranger.succeed(curl("https://tekitup.net/", "-f")) == index
        for file in files:
            stranger.succeed(curl(f"https://tekitup.net/{file}", "-f") + f" | cmp - {site}/{file}")
        assert "191.96.88.0/24,FR," in stranger.succeed(curl("https://geofeed.tekitup.net/geofeed.txt", "-f"))
        for url in ("http://tekitup.net/", "http://geofeed.tekitup.net/geofeed.txt"):
            headers = stranger.succeed(curl(url, "-I"))
            assert " 301 " in headers and "ocation: https" in headers, headers
        headers = stranger.succeed(curl("https://geofeed.tekitup.net/geofeed.txt", "-I"))
        assert "text/plain" in headers, headers

    # The VM can reach the Internet, from its public addresses.
    web.succeed("ping -c1 -W2 198.51.100.2", "ping -c1 -W2 2001:db8::2")
    assert "src 191.96.88.68" in web.succeed("ip route get 198.51.100.2")

    # OPNsense is reached from outside, and reaches the VM through the router.
    stranger.wait_until_succeeds("ping -c1 -W2 191.96.88.65 && ping -c1 -W2 2a0c:b641:891:200::65", timeout=60)
    opnsense.succeed("ping -c1 -W2 -I 191.96.88.65 191.96.88.68",
                     "ping -c1 -W2 -I 2a0c:b641:891:200::65 2a0c:b641:891:203::2")

    # An address without a machine comes back once from OPNsense, and stops there.
    def dropped():
        return int(router.succeed("nft list table inet no-loop").split("counter packets ")[1].split()[0])

    unused = ("191.96.88.99", "2a0c:b641:891:ffee::1")
    for address in unused:
        before = dropped()
        assert "exceeded" not in stranger.fail(f"ping -c3 -W2 {address}")
        assert dropped() == before + 3, dropped()
    router.succeed("nft delete table inet no-loop")
    for address in unused:
        assert "exceeded" in stranger.fail(f"ping -c3 -W2 {address}"), "the loop is not reproduced"
  '';
}
