# par1 and mlh1 joined by a GRE over IPv4 through mlh1's NAT box, next to the
# GRE over IPv6 and the detour through dus1. Starts without the IPv4 tunnel and
# switches to it, as a deploy does.
{
  pkgs,
  networkFabricModule,
  birdModule,
}:
let
  boxPublic = "198.51.100.254";
  hosts = {
    par1 = {
      id = 3;
      v4 = "198.51.100.1";
      v6 = "2001:db8:1::1";
      vlan = 1;
    };
    dus1 = {
      id = 1;
      v4 = "198.51.100.2";
      v6 = "2001:db8:1::2";
      vlan = 1;
    };
    mlh1 = {
      id = 2;
      v4 = "10.66.86.17";
      v6 = "2001:db8:2::17";
      vlan = 2;
    };
  };

  # Link number between two hosts, for its addresses.
  linkId = a: b: toString (hosts.${a}.id + hosts.${b}.id);
  side = a: b: if hosts.${a}.id < hosts.${b}.id then "1" else "2";
  v6Link = self: peer: {
    interfaceName = "gre_${peer}";
    vrf = "vrf-inet";
    endpoints = {
      local = "169.254.${linkId self peer}.${side self peer}";
      remote = "169.254.${linkId self peer}.${side peer self}";
    };
    addresses = [ "fe80::${linkId self peer}:${side self peer}/64" ];
    transport = {
      interfaceName = "ip6tnl_${peer}";
      vrf = "vrf-inet";
      addresses = [ "169.254.${linkId self peer}.${side self peer}/30" ];
      endpoints = {
        local = hosts.${self}.v6;
        remote = hosts.${peer}.v6;
      };
    };
  };

  # `v4` describes the tunnel under test, declared the way fr-par1 and fr-mlh1
  # do; it only exists once the test switches to the `dual` specialisation.
  router =
    self: v4:
    { config, lib, ... }:
    let
      host = hosts.${self};
      dual = config.dualTunnel && v4 != null;
      peers = lib.filter (p: p != self) (lib.attrNames hosts);
      gateway4 = if self == "mlh1" then "10.66.86.254" else boxPublic;
      gateway6 = if self == "mlh1" then "2001:db8:2::fe" else "2001:db8:1::fe";
    in
    {
      imports = [
        networkFabricModule
        birdModule
      ];
      options.dualTunnel = lib.mkEnableOption "the GRE over IPv4";
      config = {
        specialisation.dual.configuration.dualTunnel = true;
        virtualisation.vlans = [ host.vlan ];
        networking.useNetworkd = true;
        networking.useDHCP = false;
        networking.nftables.enable = true;
        networking.firewall.allowedTCPPorts = [ 179 ];
        boot.kernel.sysctl."net.ipv4.raw_l3mdev_accept" = 1;

        tiu.networkFabric = {
          enable = true;
          vrfs.inet = {
            name = "vrf-inet";
            table = 100;
          };
          dummyInterfaces.loopback = {
            name = "dummy";
            vrf = "vrf-inet";
            addresses = [
              "191.96.88.${toString host.id}/32"
              "2a0c:b641:890:ffff::${toString host.id}/128"
            ];
          };
          firewall.notrackTransit = true;
          networks."30-gre-v4" = lib.mkIf dual {
            matchConfig.Name = "gre_${v4.peer}_v4";
            networkConfig.VRF = "vrf-inet";
            linkConfig = {
              MTUBytes = 2956;
              Multicast = true;
            };
            addresses = [ { Address = "fe80::7:${side self v4.peer}/64"; } ];
          };
          netdevs."30-gre-v4" = lib.mkIf dual {
            netdevConfig = {
              Kind = "gre";
              Name = "gre_${v4.peer}_v4";
            };
            tunnelConfig = {
              Local = host.v4;
              Remote = v4.remote;
              # Not inherited: Babel sends with TTL 1, which would die at the first hop.
              TTL = 64;
              DiscoverPathMTU = false;
              IgnoreDontFragment = true;
            };
          };
          mssClamp.extraInterfaces = lib.optional dual "gre_${v4.peer}_v4";
          networks."30-underlay" = {
            matchConfig.Name = "eth1";
            networkConfig = {
              VRF = "vrf-inet";
              Tunnel = map (p: "ip6tnl_${p}") peers ++ lib.optional dual "gre_${v4.peer}_v4";
            };
            addresses = [
              { Address = "${host.v4}/24"; }
              { Address = "${host.v6}/64"; }
            ];
            routes = [
              {
                Gateway = gateway4;
                Metric = 4096;
              }
              {
                Gateway = gateway6;
                Metric = 4096;
              }
            ];
          };
          backboneLinks = lib.genAttrs peers (v6Link self);
        };

        tiu.bird = {
          enable = true;
          profile = "backbone";
          backbone = {
            routerId = "191.96.88.${toString host.id}";
            myAs = 208674;
            myIPv4 = "191.96.88.${toString host.id}";
            myIPv6 = "2a0c:b641:890:ffff::${toString host.id}";
            includeLocixFilters = false;
            vrf = "vrf-inet";
            kernelTable = 100;
            kernelScanTime = 200;
            staticRouteAction = "unreachable";
            defaultBlackholeRoutes = false;
            bfd.multihop = {
              interval = "1 s";
              multiplier = 10;
            };
            directInterface = "dummy";
            babelInterfaces =
              if dual then
                [
                  {
                    name = "gre_dus1";
                    helloInterval = "1 s";
                  }
                  {
                    name = "gre_${v4.peer}_v4";
                    rxcost = 64;
                    helloInterval = "500 ms";
                    limit = 12;
                  }
                  {
                    name = "gre_${v4.peer}";
                    rxcost = 256;
                  }
                ]
              else
                map (
                  p: { name = "gre_${p}"; } // lib.optionalAttrs config.dualTunnel { helloInterval = "1 s"; }
                ) peers;
            iBgpPeers = map (p: {
              protocolName = "iBGP_${p}";
              neighbor = "2a0c:b641:890:ffff::${toString hosts.${p}.id}";
            }) peers;
            externalPeers = [ ];
            routeCollectors = [ ];
            locix = {
              ipv4Peers = [ ];
              ipv6Peers = [ ];
            };
            clients = [ ];
          };
        };
        networking.firewall.extraInputRules = lib.mkIf (
          dual && self == "par1"
        ) "ip saddr ${boxPublic} ip protocol gre accept";
      };
    };
in
pkgs.testers.runNixOSTest {
  name = "backbone-dual-tunnel";

  nodes = {
    dus1 = router "dus1" null;
    par1 = router "par1" {
      peer = "mlh1";
      remote = boxPublic;
    };
    mlh1 = router "mlh1" {
      peer = "par1";
      remote = hosts.par1.v4;
    };
    # IPv4 is masqueraded with nothing forwarded inwards; IPv6 is routed.
    box = {
      virtualisation.vlans = [
        1
        2
      ];
      networking.useDHCP = false;
      networking.nftables.enable = true;
      networking.interfaces.eth1 = {
        ipv4.addresses = pkgs.lib.mkForce [
          {
            address = boxPublic;
            prefixLength = 24;
          }
        ];
        ipv6.addresses = pkgs.lib.mkForce [
          {
            address = "2001:db8:1::fe";
            prefixLength = 64;
          }
        ];
      };
      networking.interfaces.eth2 = {
        ipv4.addresses = pkgs.lib.mkForce [
          {
            address = "10.66.86.254";
            prefixLength = 24;
          }
        ];
        ipv6.addresses = pkgs.lib.mkForce [
          {
            address = "2001:db8:2::fe";
            prefixLength = 64;
          }
        ];
      };
      networking.nat = {
        enable = true;
        externalInterface = "eth1";
        internalInterfaces = [ "eth2" ];
      };
      boot.kernel.sysctl."net.ipv6.conf.all.forwarding" = 1;
      networking.nftables.tables.block = {
        family = "inet";
        content = "chain forward { type filter hook forward priority -10; }";
      };
      environment.systemPackages = [ pkgs.conntrack-tools ];
    };
  };

  testScript = ''
    import re
    import time

    PAR1, DUS1, MLH1 = "191.96.88.3", "191.96.88.1", "191.96.88.2"

    def via(machine, dst, dev, timeout=90):
        start = time.monotonic()
        machine.wait_until_succeeds(
            f"ip route show table 100 {dst} | grep -q ' dev {dev} '", timeout=timeout)
        return time.monotonic() - start

    def ping(machine, dst, src, size=1472):
        machine.succeed(f"ip vrf exec vrf-inet ping -M do -c3 -W2 -s {size} -I {src} {dst}")

    def established(machine):
        return machine.succeed("birdc show protocols | grep iBGP_ | grep -c Established").strip()

    start_all()
    for m in (par1, dus1, mlh1):
        m.wait_for_unit("bird.service")
    via(mlh1, PAR1, "gre_par1")
    via(par1, MLH1, "gre_mlh1")
    for m in (par1, dus1, mlh1):
        m.wait_until_succeeds("test $(birdc show protocols | grep iBGP_ | grep -c Established) = 2", timeout=120)

    # Deploy: no BIRD restart, no iBGP reset, next to no loss on either path.
    bird = {m: m.succeed("systemctl show -P MainPID bird") for m in (par1, dus1, mlh1)}
    since = {m: m.succeed("birdc show protocols | grep iBGP_") for m in (par1, dus1, mlh1)}
    for dst, name in ((PAR1, "par1"), (DUS1, "dus1")):
        mlh1.succeed(
            f"systemd-run --unit=ping-{name} sh -c 'PATH=/run/current-system/sw/bin; ip vrf exec vrf-inet "
            f"ping -i 0.2 -w 60 -I {MLH1} {dst} > /tmp/ping-{name}'")
    for m in (dus1, par1, mlh1):
        m.succeed("/run/current-system/specialisation/dual/bin/switch-to-configuration test >&2")
    via(mlh1, PAR1, "gre_par1_v4")
    via(par1, MLH1, "gre_mlh1_v4")
    for name in ("par1", "dus1"):
        mlh1.wait_until_fails(f"systemctl is-active ping-{name}", timeout=90)
        out = mlh1.succeed(f"tail -3 /tmp/ping-{name}")
        print("RESULT deploy", name, out)
        loss = re.search(r"(\d+) packets transmitted, (\d+) received", out)
        assert loss and int(loss[1]) - int(loss[2]) <= 10, out
    for m in (par1, dus1, mlh1):
        assert m.succeed("systemctl show -P MainPID bird") == bird[m], "BIRD restarted"
        assert m.succeed("birdc show protocols | grep iBGP_") == since[m], "iBGP reset"
        assert m.succeed("systemctl --failed --no-legend | wc -l").strip() == "0"

    # Customer-sized packets, and the largest the tunnel takes (two fragments).
    for size in (1472, 2928):
        ping(mlh1, PAR1, MLH1, size)
        ping(par1, MLH1, PAR1, size)

    # networkd restarts, and the box forgetting the flow, are both survived.
    mlh1.succeed("systemctl restart systemd-networkd")
    mlh1.sleep(12)
    assert "mtu 2956" in mlh1.succeed("ip link show gre_par1_v4")
    box.succeed("conntrack -F")
    mlh1.sleep(3)
    ping(par1, MLH1, PAR1)
    ping(mlh1, PAR1, MLH1)

    # IPv4 tunnel dead: dus1 takes over before BFD (10 s) drops iBGP.
    outages = []
    for n in range(4):
        mlh1.succeed(
            f"systemd-run --unit=cut-{n} sh -c 'PATH=/run/current-system/sw/bin; "
            f"ip vrf exec vrf-inet ping -D -i 0.1 -w 25 -I {MLH1} {PAR1} > /tmp/cut-{n}'")
        mlh1.sleep(2)
        box.succeed("nft add rule inet block forward ip protocol gre drop")
        mlh1.wait_until_fails(f"systemctl is-active cut-{n}", timeout=60)
        assert "dev gre_dus1" in mlh1.succeed(f"ip route show table 100 {PAR1}")
        replies = [float(t) for t in re.findall(
            r"^\[([0-9.]+)\].*bytes from", mlh1.succeed(f"cat /tmp/cut-{n}"), re.M)]
        outages.append(round(max(b - a for a, b in zip(replies, replies[1:])), 1))
        ping(mlh1, PAR1, MLH1)
        if n < 3:
            box.succeed("nft flush chain inet block forward")
            via(mlh1, PAR1, "gre_par1_v4")
            via(par1, MLH1, "gre_mlh1_v4")
            mlh1.sleep(10)
    print(f"RESULT outages {outages} s")
    assert max(outages) < 9, outages
    for m in (par1, mlh1):
        assert m.succeed("birdc show protocols | grep iBGP_") == since[m], "iBGP reset"

    # Then dus1 as well: the direct IPv6 tunnel is left.
    dus1.succeed("ip link set eth1 down")
    print(f"RESULT failover dus1 -> v6 {via(mlh1, PAR1, 'gre_par1'):.0f}s")
    via(par1, MLH1, "gre_mlh1")
    ping(mlh1, PAR1, MLH1)
    mlh1.wait_until_succeeds("birdc show protocols | grep iBGP_par1 | grep Established", timeout=120)

    box.succeed("nft flush chain inet block forward")
    print(f"RESULT recovery {via(mlh1, PAR1, 'gre_par1_v4'):.0f}s")
    via(par1, MLH1, "gre_mlh1_v4")
    ping(mlh1, PAR1, MLH1)
  '';
}
