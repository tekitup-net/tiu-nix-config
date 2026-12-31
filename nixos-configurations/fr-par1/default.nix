{ inputs, config, ... }:
let
  trafficShaping = import ../../nixos-modules/traffic-shaping/backbone.nix;
  # Not guaranteed by Bouygues: if it changes, the IPv4 tunnel drops and Babel
  # falls back until this is updated.
  mlh1PublicIPv4 = "176.130.47.161";
in
{
  imports = [
    inputs.self.diskoConfigurations.fr-par1
    inputs.self.nixosModules."common-host"
    inputs.self.nixosModules."link-counters"
    inputs.self.nixosModules."local-resolver"
    inputs.self.nixosModules."looking-glass"
    inputs.self.nixosModules."network-fabric"
    inputs.self.nixosModules."traffic-shaping"
    inputs.self.nixosModules.bird
  ];

  tiu.commonHost = {
    hostName = "fr-par1";
    facterReportPath = ./facter.json;
    secretFile = ../../secrets/fr-par1/secrets.yaml;
  };

  sops.secrets.heartbeat_url.sopsFile = ../../secrets/fr-par1/heartbeat.yaml;
  tiu.periodicCurl = {
    enable = true;
    urlFile = config.sops.secrets.heartbeat_url.path;
  };

  tiu.networkFabric = {
    enable = true;
    firewall = {
      notrackTransit = true;
      extraUDPPorts = [ 51820 ];
    };
    interfaces = {
      ens18.useDHCP = false;
    };

    vrfs.inet = {
      name = "vrf-inet";
      table = 100;
      description = "Forwarding plane: transit, backbone and the full tables";
    };

    # The default table keeps a plain static default out of the same interface the
    # tunnels use, resolved one level down in vrf-inet.
    leakRoutes = [
      {
        vrf = "vrf-inet";
        destination = "0.0.0.0/0";
      }
      {
        vrf = "vrf-inet";
        destination = "::/0";
        # Source host-originated traffic from ens18 (Webconex), not the loopback: the
        # loopback is only reachable while 2a0c:b641:890::/44 is actually being
        # announced, so using it would break the management plane exactly when
        # BIRD is down. The transit address sits in the upstream's own space and
        # is returnable regardless. IPv4 is forced to the same choice -- the
        # kernel rejects a prefsrc on an IPv4 leak route entirely.
        preferredSource = "2a0c:b641:14f:ffff:176:160:190:11";
      }
    ];

    dummyInterfaces.loopback = {
      name = "dummy";
      networkName = "30-loopback";
      netdevName = "30-loopback";
      description = "Store the global IP addresses";
      vrf = "vrf-inet";
      addresses = [
        "2a0c:b641:890:ffff::3/128"
        "191.96.88.3/32"
      ];
    };

    networks."30-wg-fr-mrs1" = {
      matchConfig.Name = "wg_fr_mrs1";
      networkConfig.VRF = "vrf-inet";
      # 1500 - 20 IPv4 - 8 UDP - 32 WireGuard = 1440; 1420 leaves room for the
      # hoster's NAT path; 1480-byte outer packets pass (2026-12-20).
      linkConfig = {
        MTUBytes = 1420;
        Multicast = true;
      };
      addresses = [
        { Address = "fe80::5:1/64"; }
        { Address = "169.254.5.1/30"; }
      ];
    };

    networks."30-gre-fr-mlh1-v4" = {
      matchConfig.Name = "gre_fr_mlh1_v4";
      networkConfig.VRF = "vrf-inet";
      # Two 1500-byte outer packets: 2 * (1500 - 20 IPv4) - 4 GRE.
      linkConfig = {
        MTUBytes = 2956;
        Multicast = true;
      };
      addresses = [ { Address = "fe80::7:1/64"; } ];
    };

    networks."30-upstream" = {
      matchConfig.PermanentMACAddress = "2a:b6:87:0a:47:fd";
      networkConfig.VRF = "vrf-inet";
      addresses = [
        { Address = "94.176.160.189/29"; }
        { Address = "2a0c:b641:14f:ffff:176:160:190:11/122"; }
      ];
      routes = [
        # Ordinary default: in table 100 nothing competes with it. BIRD never
        # exports a default to the kernel (filter_from_upstream_* and
        # is_valid_network() both reject 0.0.0.0/0 and ::/0).
        {
          Gateway = "94.176.160.190";
        }
        {
          Gateway = "2a0c:b641:14f:ffff:176:160:190:3";
        }
        {
          Gateway = "2a0c:b641:14f:ffff:176:160:190:3";
          PreferredSource = "2a0c:b641:14f:ffff:176:160:190:11";
          Metric = 5;
          Destination = "2001:861:4f46:24b0::17/128";
        }
        {
          Gateway = "2a0c:b641:14f:ffff:176:160:190:3";
          PreferredSource = "2a0c:b641:14f:ffff:176:160:190:11";
          Metric = 5;
          Destination = "2a0c:b640:10::203/128";
        }
        # Once iBGP is up, routes from dus1 and mlh1 in table 100 outrank the
        # default above, sending replies sourced from the Webconex addresses into
        # the backbone where they would be dropped as spoofed. Table 200 holds the
        # Webconex path alone, selected by source below, as on mlh1.
        {
          Destination = "94.176.160.184/29";
          Scope = "link";
          Table = 200;
        }
        {
          Gateway = "94.176.160.190";
          Table = 200;
        }
        {
          Destination = "2a0c:b641:14f:ffff:176:160:190:0/122";
          Table = 200;
        }
        {
          Gateway = "2a0c:b641:14f:ffff:176:160:190:3";
          Table = 200;
        }
      ];
      # Ahead of the l3mdev rule (1000), so the full table is never consulted.
      routingPolicyRules = [
        {
          From = "94.176.160.189";
          Table = 200;
          Priority = 900;
        }
        {
          From = "2a0c:b641:14f:ffff:176:160:190:11";
          Table = 200;
          Priority = 900;
        }
        # WireGuard picks its source after the route: once the peer's prefix goes out
        # through Webconex, every other packet took the loopback's address, which
        # fr-mrs1's NAT drops.
        {
          IncomingInterface = "lo";
          IPProtocol = "udp";
          SourcePort = "51820";
          Table = 200;
          Priority = 900;
        }
      ];
      networkConfig.Tunnel = [
        "ip6tnl_fr_mlh1"
        "ip6tnl_de_dus1"
        "gre_fr_mlh1_v4"
      ];
    };

    # Second tunnel to mlh1, over IPv4: 15 ms RTT where the IPv6 path between
    # Webconex and AS5410 takes 65. mlh1 sits behind its Bbox's NAT, which passes
    # GRE both ways with no port forwarded; the remote is that box's address.
    netdevs."30-gre-fr-mlh1-v4" = {
      netdevConfig = {
        Kind = "gre";
        Name = "gre_fr_mlh1_v4";
        Description = "Backbone link to fr-mlh1 over IPv4";
      };
      tunnelConfig = {
        Local = "94.176.160.189";
        Remote = mlh1PublicIPv4;
        # Not inherited: Babel sends with TTL 1, which would die at the first hop.
        TTL = 64;
        DiscoverPathMTU = false;
        IgnoreDontFragment = true;
      };
    };

    # fr-mrs1 sits behind its hoster's IPv4-only NAT: GRE cannot reach it, so
    # WireGuard over UDP, which mrs1 opens and keeps alive. No Endpoint here.
    netdevs."30-wg-fr-mrs1" = {
      netdevConfig = {
        Kind = "wireguard";
        Name = "wg_fr_mrs1";
        Description = "Backbone link to fr-mrs1";
      };
      wireguardConfig = {
        PrivateKeyFile = config.sops.secrets.wireguard_private_key.path;
        ListenPort = 51820;
      };
      wireguardPeers = [
        {
          PublicKey = "9uYC/zJJclIUJowe977YKrPN/h/GBJy6r+2B0iwYz2s=";
          # Babel multicast and every routed destination; no routes are added
          # (RouteTable= defaults to off), BIRD installs them.
          AllowedIPs = [
            "0.0.0.0/0"
            "::/0"
          ];
        }
      ];
    };

    mssClamp = {
      extraInterfaces = [
        "wg_fr_mrs1"
        "gre_fr_mlh1_v4"
      ];
      # 60 bytes of IPv4/UDP/WireGuard, plus the 20 kept below the 1440 MTU.
      encapsulationOverheadBytes = 80;
    };

    backboneLinks = {
      "fr-mlh1" = {
        physicalMtuBytes = 1500;
        maximumOuterPacketCount = 2;
        encapsulationOverheadBytes = 64;
        interfaceName = "gre_fr_mlh1";
        vrf = "vrf-inet";
        endpoints = {
          local = "169.254.2.1";
          remote = "169.254.2.2";
        };
        addresses = [ "fe80::2:1/64" ];
        transport = {
          type = "gre-over-ip6";
          interfaceName = "ip6tnl_fr_mlh1";
          vrf = "vrf-inet";
          addresses = [ "169.254.2.1/30" ];
          endpoints = {
            local = "2a0c:b641:14f:ffff:176:160:190:11";
            remote = "2001:861:4f46:24b0::17";
          };
        };
      };

      "de-dus1" = {
        # Webconex only takes 1400-byte packets in from Servperso (tracepath from
        # dus1, 2026-10-26); full-size fragments vanished and stalled iBGP.
        physicalMtuBytes = 1400;
        maximumOuterPacketCount = 2;
        encapsulationOverheadBytes = 64;
        interfaceName = "gre_de_dus1";
        vrf = "vrf-inet";
        endpoints = {
          local = "169.254.3.1";
          remote = "169.254.3.2";
        };
        addresses = [ "fe80::3:1/64" ];
        transport = {
          type = "gre-over-ip6";
          interfaceName = "ip6tnl_de_dus1";
          vrf = "vrf-inet";
          addresses = [ "169.254.3.1/30" ];
          endpoints = {
            local = "2a0c:b641:14f:ffff:176:160:190:11";
            remote = "2a0c:b640:10::203";
          };
        };
      };
    };
  };

  # The tunnel must come up whichever end speaks first.
  networking.firewall.extraInputRules = "ip saddr ${mlh1PublicIPv4} ip protocol gre accept";

  tiu.trafficShaping = trafficShaping.common // trafficShaping.hosts.fr-par1 // { enable = true; };

  # 2 GiB holds two full tables with ~500 MiB to spare, but a comin evaluation
  # alone took ~560 MiB (MemAvailable fell to 46 MiB on 2026-10-26). Cap the
  # deploy path and make it, never BIRD, the OOM killer's choice: a failed
  # deploy is retried, a killed BIRD drops every session.
  systemd.services.bird.serviceConfig.OOMScoreAdjust = -900;
  systemd.services.comin.serviceConfig = {
    MemoryHigh = "600M";
    MemoryMax = "800M";
    OOMScoreAdjust = 500;
  };
  systemd.services.nix-daemon.serviceConfig = {
    MemoryHigh = "600M";
    MemoryMax = "800M";
  };

  sops.secrets.wireguard_private_key = {
    sopsFile = ../../secrets/fr-par1/secrets.yaml;
    owner = "systemd-network";
  };

  tiu.bird = {
    enable = true;
    profile = "backbone";
    backbone = {
      routerId = "191.96.88.3";
      myAs = 208674;
      myIPv6 = "2a0c:b641:890:ffff::3";
      myIPv4 = "191.96.88.3";
      includeLocixFilters = false;
      vrf = "vrf-inet";
      kernelTable = 100;
      # Once a day: scanning 1.4M routes keeps BIRD from sending hellos for 5 s, and
      # mlh1 drops the tunnel (2026-12-22). BIRD still pushes each change at once.
      # Changing it live flushes the kernel table (or, with `persist`, freezes BIRD
      # for minutes): disable the full-table and iBGP sessions first.
      kernelScanTime = 86400;
      # Matches dus1 and mlh1: both multihop timers must agree, and the session
      # to mlh1 rides the same residential line that made 1.5 s too tight.
      bfd.multihop = {
        interval = "1 s";
        multiplier = 10;
      };
      staticRouteAction = "unreachable";
      defaultBlackholeRoutes = false;
      imperativeRtbh.enable = true;
      directInterface = "dummy";
      babelInterfaces = [
        # Both ends must agree. Below the default 96 so that mrs1 and mlh1 meet in
        # Paris. Fast hellos, here and on the dus1 links that take over, keep a
        # failover to a few seconds, inside the 10 s after which BFD drops iBGP.
        {
          name = "gre_fr_mlh1_v4";
          rxcost = 64;
          helloInterval = "500 ms";
          limit = 12;
        }
        # Last resort, behind the detour through dus1 (2 * 96): 65 ms RTT against 40.
        {
          name = "gre_fr_mlh1";
          rxcost = 256;
        }
        {
          name = "gre_de_dus1";
          helloInterval = "1 s";
        }
        "wg_fr_mrs1"
      ];
      iBgpPeers = [
        {
          protocolName = "iBGP_fr_mlh1";
          neighbor = "2a0c:b641:890:ffff::2";
          # An unreachable default, so mlh1 can route via us without the full table
          # in its kernel.
          exportDefault = true;
        }
        {
          protocolName = "iBGP_de_dus1";
          neighbor = "2a0c:b641:890:ffff::1";
        }
        {
          protocolName = "iBGP_fr_mrs1";
          neighbor = "2a0c:b641:890:ffff::4";
          # Like mlh1: no transit there, it routes out via us.
          exportDefault = true;
        }
      ];
      externalPeers = [
        {
          protocolName = "BGP_Webconex_V4";
          # Full table ~1.08M (2026-12): the limit only catches a leak or a
          # deaggregation storm. Raise it before the table gets near it.
          receiveLimit = 1500000;
          # Main IPv4 exit for par1, mlh1 and mrs1: 1-2 ms to the big networks where the
          # detour through dus1 took 20 (2026-12-22). 1 Gbit/s, unmetered, not
          # guaranteed. Inbound still favours dus1: the longer path below. The
          # LOCAL_PREF only ranks it after dus1 where preference does not decide.
          # The tunnel underlay is unaffected: /128 routes and table 200 pin it.
          exportPrepend = 2;
          importLocalPref = 50;
          local = "94.176.160.189";
          neighbor = "94.176.160.190";
          external = true;
          remoteAs = 211448;
          family = "ipv4";
          nextHopSelf = "ibgp";
        }
        {
          protocolName = "BGP_Webconex_V6";
          # Full table ~261k (2026-12); see the IPv4 limit.
          receiveLimit = 500000;
          exportPrepend = 2;
          importLocalPref = 50;
          # Unlike IPv4, no better than dus1 as an exit (quad9 31 ms against 5): a
          # preference below iBGP (80), which BIRD compares before LOCAL_PREF.
          preference = 70;
          local = "2a0c:b641:14f:ffff:176:160:190:11";
          neighbor = "2a0c:b641:14f:ffff:176:160:190:3";
          external = true;
          remoteAs = 211448;
          family = "ipv6";
          nextHopSelf = "ibgp";
        }
      ];
      routeCollectors = [
        {
          protocolName = "HE_route_collector_V6";
          local = "2a0c:b641:890:ffff::3";
          neighbor = "2600:7000:1000::9";
          external = true;
          remoteAs = 393338;
          family = "ipv6";
          multihop = true;
          addPathsTx = true;
          importLine = "import none;";
        }
        {
          protocolName = "HE_route_collector_V4";
          local = "191.96.88.3";
          neighbor = "216.218.233.13";
          external = true;
          remoteAs = 393338;
          family = "ipv4";
          multihop = true;
          addPathsTx = true;
          importLine = "import none;";
        }
      ];
      locix = {
        ipv4Peers = [ ];
        ipv6Peers = [ ];
      };
      clients = [ ];
    };
  };
}
