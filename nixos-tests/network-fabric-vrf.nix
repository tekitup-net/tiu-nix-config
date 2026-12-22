{
  pkgs,
  networkFabricModule,
  birdModule,
}:
let
  router =
    {
      side,
      underlayAddress,
      underlayPeer,
      intermediateAddress,
      intermediatePeer,
      greAddress4,
      greAddress6,
      vlanAddress,
    }:
    { ... }:
    {
      imports = [
        networkFabricModule
        birdModule
      ];

      virtualisation.vlans = [
        1
        2
      ];
      networking.useNetworkd = true;
      networking.useDHCP = false;
      networking.firewall.enable = false;
      networking.nftables.enable = true;
      # Conntrack only runs once a ruleset matches on it; the hosts' nixos-fw
      # input chain does, so stand in for it with a rule that never filters.
      networking.nftables.tables."ct-user" = {
        family = "inet";
        content = ''
          chain input {
            type filter hook input priority filter; policy accept;
            ct state established counter
          }
        '';
      };
      environment.systemPackages = [
        pkgs.tcpdump
        pkgs.conntrack-tools
      ];
      boot.kernel.sysctl = {
        "net.ipv4.conf.all.rp_filter" = 0;
        "net.ipv4.tcp_l3mdev_accept" = 1;
        "net.ipv4.udp_l3mdev_accept" = 1;
        "net.ipv4.raw_l3mdev_accept" = 1;
      };

      tiu.networkFabric = {
        enable = true;
        vrfs.inet = {
          name = "vrf-inet";
          table = 100;
        };
        leakRoutes = [
          {
            vrf = "vrf-inet";
            destination = "0.0.0.0/0";
          }
          {
            vrf = "vrf-inet";
            destination = "::/0";
            preferredSource = underlayAddress;
          }
        ];
        dummyInterfaces.loopback = {
          name = "dummy";
          vrf = "vrf-inet";
          addresses = [
            (if side == "left" then "10.0.0.1/32" else "10.0.0.2/32")
            (if side == "left" then "fd00::1/128" else "fd00::2/128")
          ];
        };
        vlans.peer = {
          name = "peer_test";
          id = 42;
        };
        networks = {
          "30-underlay" = {
            matchConfig.Name = "eth1";
            networkConfig = {
              VRF = "vrf-inet";
              Tunnel = [
                "ip6tnl_peer"
                "ip6tnl_short"
              ];
            };
            addresses = [ { Address = "${underlayAddress}/64"; } ];
            routes = [
              {
                Destination = "::/0";
                Gateway = underlayPeer;
              }
            ];
            linkConfig.MTUBytes = 1500;
          };
          "30-vlan-parent" = {
            matchConfig.Name = "eth2";
            networkConfig.VLAN = [ "peer_test" ];
          };
          "30-peer" = {
            matchConfig.Name = "peer_test";
            networkConfig.VRF = "vrf-inet";
            addresses = [ { Address = "${vlanAddress}/24"; } ];
          };
        };
        backboneLinks.peer = {
          physicalMtuBytes = 1500;
          maximumOuterPacketCount = 2;
          encapsulationOverheadBytes = 64;
          interfaceName = "gre_peer";
          vrf = "vrf-inet";
          endpoints = {
            local = intermediateAddress;
            remote = intermediatePeer;
          };
          addresses = [
            "${greAddress4}/30"
            "${greAddress6}/64"
          ];
          transport = {
            type = "gre-over-ip6";
            interfaceName = "ip6tnl_peer";
            vrf = "vrf-inet";
            addresses = [ "${intermediateAddress}/30" ];
            endpoints = {
              local = underlayAddress;
              remote = underlayPeer;
            };
          };
        };
        # Carries no traffic: a path below 1500 bytes, where the configured MTU
        # differs from the one the kernel derives from the underlay.
        backboneLinks.short = {
          physicalMtuBytes = 1400;
          maximumOuterPacketCount = 2;
          encapsulationOverheadBytes = 64;
          interfaceName = "gre_short";
          vrf = "vrf-inet";
          endpoints = {
            local = "169.254.101.1";
            remote = "169.254.101.2";
          };
          addresses = [ "10.101.0.1/30" ];
          transport = {
            type = "gre-over-ip6";
            interfaceName = "ip6tnl_short";
            vrf = "vrf-inet";
            addresses = [ "169.254.101.1/30" ];
            endpoints = {
              local = underlayAddress;
              remote = "fd00:1::9";
            };
          };
        };
        firewall = {
          enableBfd = false;
          enableBabel = false;
          notrackTransit = true;
          peerSourceFilters.testpeer = {
            interface = "peer_test";
            ipv4Sources = [ "192.168.42.0/24" ];
            ipv6Sources = [ ];
          };
          peerLinkLocalIsolation.testpeer = {
            interface = "peer_test";
            ipv4AllowedDestinations = [ "169.254.42.0/30" ];
          };
        };
      };

      tiu.bird = {
        enable = true;
        profile = "backbone";
        backbone = {
          routerId = if side == "left" then "10.0.0.1" else "10.0.0.2";
          myAs = 64512;
          myIPv6 = if side == "left" then "fd00::1" else "fd00::2";
          myIPv4 = if side == "left" then "10.0.0.1" else "10.0.0.2";
          includeLocixFilters = false;
          vrf = "vrf-inet";
          kernelTable = 100;
          kernelScanTime = 1;
          staticRouteAction = "unreachable";
          defaultBlackholeRoutes = false;
          bfd.enable = false;
          directInterface = "dummy";
          babelInterfaces = [ ];
          iBgpPeers = [ ];
          externalPeers = [ ];
          routeCollectors = [ ];
          locix = {
            ipv4Peers = [ ];
            ipv6Peers = [ ];
          };
          clients = [ ];
        };
      };
    };
in
pkgs.testers.runNixOSTest {
  name = "network-fabric-vrf";

  nodes = {
    left = router {
      side = "left";
      underlayAddress = "fd00:1::1";
      underlayPeer = "fd00:1::2";
      intermediateAddress = "169.254.100.1";
      intermediatePeer = "169.254.100.2";
      greAddress4 = "10.100.0.1";
      greAddress6 = "fd00:100::1";
      vlanAddress = "192.168.42.1";
    };
    right = router {
      side = "right";
      underlayAddress = "fd00:1::2";
      underlayPeer = "fd00:1::1";
      intermediateAddress = "169.254.100.2";
      intermediatePeer = "169.254.100.1";
      greAddress4 = "10.100.0.2";
      greAddress6 = "fd00:100::2";
      vlanAddress = "192.168.42.2";
    };
  };

  testScript = ''
    start_all()
    for machine in (left, right):
        machine.wait_for_unit("systemd-networkd.service")
        machine.wait_for_unit("nftables.service")
        machine.wait_until_succeeds("ip link show vrf-inet")
        machine.wait_until_succeeds("ip link show gre_peer")
        machine.wait_until_succeeds("ip link show ip6tnl_peer")
        machine.wait_until_succeeds("ip link show peer_test")

    # Physical and derived MTUs, and all forwarding-plane devices, are exact.
    assert "mtu 1500" in left.succeed("ip link show eth1")
    assert "mtu 1460" in left.succeed("ip link show ip6tnl_peer")
    assert "mtu 2876" in left.succeed("ip link show gre_peer")
    assert "mtu 65536" in left.succeed("ip link show dummy")
    for dev in ("eth1", "ip6tnl_peer", "gre_peer", "peer_test", "dummy"):
        assert dev in left.succeed("ip -br link show master vrf-inet"), dev

    # The routed loopback must be locally deliverable inside the VRF. Enslaving a
    # link into a VRF can cost it the kernel's RTF_LOCAL host route while leaving
    # the address and the device route in place, so assert the local route itself.
    for machine, side in ((left, "1"), (right, "2")):
        assert "local 10.0.0." + side in machine.succeed(
            "ip -4 route get 10.0.0.%s vrf vrf-inet" % side)
        assert "local fd00::" + side in machine.succeed(
            "ip -6 route get fd00::%s vrf vrf-inet" % side)

    # End to end: a loopback only answers when the far side delivers the packet
    # locally instead of forwarding it back into the dummy.
    left.succeed("ip -4 route add 10.0.0.2/32 via 10.100.0.2 dev gre_peer table 100")
    left.succeed("ip -6 route add fd00::2/128 via fd00:100::2 dev gre_peer table 100")
    right.succeed("ip -4 route add 10.0.0.1/32 via 10.100.0.1 dev gre_peer table 100")
    right.succeed("ip -6 route add fd00::1/128 via fd00:100::1 dev gre_peer table 100")
    left.succeed("ip vrf exec vrf-inet ping -4 -c2 -W2 -I 10.0.0.1 10.0.0.2")
    left.succeed("ip vrf exec vrf-inet ping -6 -c2 -W2 -I fd00::1 fd00::2")

    # Reproduce what the enslavement race leaves behind by dropping the kernel's
    # own metric 0 local route. The declared one has to carry local delivery on
    # its own, which needs a metric below the metric 256 device route.
    left.succeed("ip -6 route del local fd00::1/128 dev dummy table 100 metric 0")
    assert "proto static" in left.succeed("ip -6 route get fd00::1 vrf vrf-inet")
    assert "local fd00::1" in left.succeed("ip -6 route get fd00::1 vrf vrf-inet")
    left.succeed("ip vrf exec vrf-inet ping -6 -c2 -W2 -I fd00::1 fd00::2")

    # Main owns only leak defaults; table 100 owns the real underlay default.
    left.wait_until_succeeds("ip -6 route show table main | grep -q 'default dev vrf-inet'")
    assert "default dev vrf-inet" in left.succeed("ip -4 route show table main")
    assert "default dev vrf-inet" in left.succeed("ip -6 route show table main")
    assert "default via fd00:1::2" in left.succeed("ip -6 route show table 100")

    # BIRD's aggregate announcements must follow the VRF too. In particular,
    # their unreachable routes must never be installed in the default table.
    for machine in (left, right):
        machine.wait_until_succeeds("systemctl is-active bird.service")
        machine.wait_until_succeeds(
            "ip -4 route show table 100 | grep -q '^unreachable 191.96.88.0/24'")
        machine.wait_until_succeeds(
            "ip -6 route show table 100 | grep -q '^unreachable 2a0c:b641:890::/44'")
        assert "unreachable 191.96.88.0/24" not in machine.succeed("ip -4 route show table main")
        assert "unreachable 2a0c:b641:890::/44" not in machine.succeed("ip -6 route show table main")

    # Host-originated IPv6 uses the transit address, never the routed loopback.
    route = left.succeed("ip -6 route get 2001:db8::1")
    assert "src fd00:1::1" in route and "fd00::1" not in route, route

    # Customer-sized IPv4 and IPv6 packets cross with their full 1500-byte size.
    left.succeed("ip vrf exec vrf-inet ping -4 -c2 -W2 -M do -s 1472 10.100.0.2")
    left.succeed("ip vrf exec vrf-inet ping -6 -c2 -W2 -s 1452 fd00:100::2")

    # One maximum-size logical packet becomes exactly two outer IPv6 packets.
    left.succeed(
        "systemd-run --unit=outer-capture --property=Type=exec "
        "sh -c '${pkgs.tcpdump}/bin/tcpdump -i eth1 -e -nn -vv -c 2 \"ip6 and src fd00:1::1 and dst fd00:1::2\" "
        ">/tmp/outer-capture 2>&1'")
    left.wait_until_succeeds("systemctl is-active outer-capture.service")
    left.succeed("ip vrf exec vrf-inet ping -4 -c1 -W3 -M do -s 2848 10.100.0.2")
    left.wait_until_succeeds("test \"$(systemctl show -P ActiveState outer-capture.service)\" = inactive")
    capture = left.succeed("cat /tmp/outer-capture")
    print(capture)
    assert capture.count("length 1514") == 2, capture
    assert capture.count("payload length 1460") == 2, capture
    assert "next-header IPIP (4)" in capture or "next-header IPIP" in capture, capture
    assert "next-header fragment" not in capture.lower(), capture
    assert "destination options" not in capture.lower(), capture
    assert "udp" not in capture.lower(), capture
    assert "offset 0" in capture and "offset 1440" in capture, capture

    # The current transport has neither Encapsulation Limit nor FOU attributes.
    detail = left.succeed("ip -d link show ip6tnl_peer")
    assert "encaplimit none" in detail.lower(), detail
    assert "fou" not in detail.lower(), detail

    # VRF-safe prerouting hooks retain peer filtering, isolation, and MSS values.
    source_filter = left.succeed("nft list table inet peer-source-filter")
    isolation = left.succeed("nft list table inet peer-isolation")
    mss = left.succeed("nft list table inet mss-clamp")
    assert "hook prerouting" in source_filter
    assert "hook prerouting" in isolation
    assert "1396" in mss and "1376" in mss
    right.succeed("ip vrf exec vrf-inet ping -c2 -W2 -I 192.168.42.2 192.168.42.1")
    right.succeed("ip address add 198.51.100.9/32 dev peer_test")
    right.fail("ip vrf exec vrf-inet ping -c2 -W2 -I 198.51.100.9 192.168.42.1")
    right.fail("ip vrf exec vrf-inet ping -c2 -W2 -I 192.168.42.2 169.254.43.1")

    # Transit is untracked while everything addressed to the router stays tracked.
    def tracked(machine, family, needle):
        return needle in machine.succeed(f"conntrack -L -f {family} 2>/dev/null")

    right.succeed("conntrack -F")
    # The loopback sits on dummy, not on the ingress link: only the address list
    # catches it, which is where a plain `fib daddr . iif` check failed.
    left.succeed("ip vrf exec vrf-inet ping -4 -c2 -W2 -I 10.0.0.1 10.0.0.2")
    left.succeed("ip vrf exec vrf-inet ping -6 -c2 -W2 -I fd00::1 fd00::2")
    assert tracked(right, "ipv4", "dst=10.0.0.2"), "loopback IPv4 untracked"
    assert tracked(right, "ipv6", "dst=fd00::2"), "loopback IPv6 untracked"
    # An address of another link, reached through the tunnel.
    left.succeed("ip -4 route add 192.168.42.2/32 via 10.100.0.2 dev gre_peer table 100")
    left.succeed("ip vrf exec vrf-inet ping -4 -c2 -W2 -I 10.0.0.1 192.168.42.2")
    assert tracked(right, "ipv4", "dst=192.168.42.2"), "other-link address untracked"
    # The underlay of both tunnel layers: input only passes it as established.
    assert tracked(right, "ipv4", "dst=169.254.100.2"), "GRE underlay untracked"
    assert tracked(right, "ipv6", "dst=fd00:1::2"), "ip6tnl underlay untracked"

    # Unanswered on purpose: these bounce between the routers until the hop limit
    # runs out, so each side forwards them a few times.
    right.succeed("ip -4 route add 203.0.113.9/32 via 10.100.0.1 dev gre_peer table 100")
    right.succeed("ip -6 route add 2001:db8:9::9/128 via fd00:100::1 dev gre_peer table 100")
    left.succeed("ip -4 route add 203.0.113.9/32 via 10.100.0.2 dev gre_peer table 100")
    left.succeed("ip -6 route add 2001:db8:9::9/128 via fd00:100::2 dev gre_peer table 100")
    left.execute("ip vrf exec vrf-inet ping -4 -c2 -W1 -t 4 -I 10.0.0.1 203.0.113.9")
    left.execute("ip vrf exec vrf-inet ping -6 -c2 -W1 -t 4 -I fd00::1 2001:db8:9::9")
    assert not tracked(right, "ipv4", "203.0.113.9"), "IPv4 transit tracked"
    assert not tracked(right, "ipv6", "2001:db8:9::9"), "IPv6 transit tracked"
    assert "packets 0 " not in right.succeed("nft list table inet transit-notrack")

    # A networkd restart makes the kernel recompute the ip6tnl MTU from the
    # underlay; the configured one has to come back.
    left.succeed("systemctl restart systemd-networkd.service")
    left.sleep(5)
    for action in ("restart", "reload"):
        assert "mtu 1360" in left.succeed("ip link show ip6tnl_short"), action
        assert "mtu 2668" in left.succeed("ip link show gre_short"), action
        left.succeed("networkctl reload")
        left.sleep(3)
  '';
}
