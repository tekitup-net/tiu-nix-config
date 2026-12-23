{ pkgs, self }:
# The web VM behind router-fr-mlh1, with the addresses, routes and VLAN of the real
# configurations: a stranger must reach both sites, over IPv4 and IPv6.
let
  inherit (pkgs) lib;
  router = self.nixosConfigurations.router-fr-mlh1.config.systemd.network;
  web = self.nixosConfigurations.web-fr-mlh1.config.systemd.network;
  vlan = lib.findFirst (n: n.netdevConfig.Name == "vm_191_68") null (lib.attrValues router.netdevs);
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
      boot.kernel.sysctl = {
        "net.ipv4.conf.all.forwarding" = 1;
        "net.ipv6.conf.all.forwarding" = 1;
      };
      systemd.network = {
        netdevs."30-vm-191-68" = {
          inherit (vlan) netdevConfig vlanConfig;
        };
        networks = {
          "10-trunk" = {
            matchConfig.Name = "eth1";
            networkConfig.VLAN = [ "vm_191_68" ];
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
  '';
}
