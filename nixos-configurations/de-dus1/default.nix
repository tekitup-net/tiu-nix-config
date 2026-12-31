{ inputs, config, ... }:
let
  trafficShaping = import ../../nixos-modules/traffic-shaping/backbone.nix;
in
{
  imports = [
    (inputs.nixpkgs.outPath + "/nixos/modules/profiles/headless.nix")
    (inputs.nixpkgs.outPath + "/nixos/modules/profiles/qemu-guest.nix")
    inputs.self.diskoConfigurations.de-dus1
    inputs.self.nixosModules."common-host"
    inputs.self.nixosModules."link-counters"
    inputs.self.nixosModules."local-resolver"
    inputs.self.nixosModules."looking-glass"
    inputs.self.nixosModules."network-fabric"
    inputs.self.nixosModules."traffic-shaping"
    inputs.self.nixosModules.bird
    ../noc-fr-mlh1/alerts.nix
  ];

  tiu.alerts.onlyMulhouse = true;
  sops.secrets.bark_keys = {
    sopsFile = ../../secrets/de-dus1/alerts.yaml;
    restartUnits = [ "alerts.service" ];
  };

  tiu.commonHost = {
    hostName = "de-dus1";
    facterReportPath = ./facter.json;
    secretFile = ../../secrets/de-dus1/secrets.yaml;
  };

  sops.secrets.heartbeat_url.sopsFile = ../../secrets/de-dus1/heartbeat.yaml;
  tiu.periodicCurl = {
    enable = true;
    urlFile = config.sops.secrets.heartbeat_url.path;
  };

  boot.loader.grub = {
    copyKernels = true;
    enable = true;
  };

  tiu.networkFabric = {
    enable = true;
    firewall = {
      notrackTransit = true;
      extraUDPPorts = [ 51820 ];
    };
    interfaces = {
      # ens18: port to an IXP that is not turned up on our side yet.
      ens18.useDHCP = false;
      ens20.useDHCP = false;
      ens21.useDHCP = false;
    };

    vrfs.inet = {
      name = "vrf-inet";
      table = 100;
      description = "Forwarding plane: transit, peering, backbone and the full tables";
    };

    # The default table keeps a plain static default out of ens21 -- the same
    # interface the tunnels use -- resolved one level down in vrf-inet.
    leakRoutes = [
      {
        vrf = "vrf-inet";
        destination = "0.0.0.0/0";
      }
      {
        vrf = "vrf-inet";
        destination = "::/0";
        # Source host-originated traffic from ens21 (Servperso), not the loopback: the
        # loopback is only reachable while 2a0c:b641:890::/44 is actually being
        # announced, so using it would break the management plane exactly when
        # BIRD is down. The transit address sits in the upstream's own space and
        # is returnable regardless. IPv4 is forced to the same choice -- the
        # kernel rejects a prefsrc on an IPv4 leak route entirely.
        preferredSource = "2a0c:b640:10::203";
      }
    ];

    dummyInterfaces.loopback = {
      name = "dummy";
      networkName = "30-loopback";
      netdevName = "30-loopback";
      description = "Store the global IP addresses";
      vrf = "vrf-inet";
      addresses = [
        "2a0c:b641:890:ffff::1/128"
        "191.96.88.1/32"
      ];
    };

    networks = {
      # Babel and iBGP to fr-mrs1, as over the GRE links.
      "30-wg-fr-mrs1" = {
        matchConfig.Name = "wg_fr_mrs1";
        networkConfig.VRF = "vrf-inet";
        # 1500 - 20 IPv4 - 8 UDP - 32 WireGuard = 1440; 1420 leaves room for the
        # hoster's NAT path; 1480-byte outer packets pass (2026-12-20).
        linkConfig = {
          MTUBytes = 1420;
          Multicast = true;
        };
        addresses = [
          { Address = "fe80::6:1/64"; }
          { Address = "169.254.6.1/30"; }
        ];
      };

      "30-main-upstream" = {
        matchConfig.PermanentMACAddress = "bc:24:11:42:f3:34";
        networkConfig.VRF = "vrf-inet";
        addresses = [
          { Address = "194.28.99.203/27"; }
          { Address = "2a0c:b640:10::203/112"; }
        ];
        routes = [
          # Ordinary default: in table 100 nothing competes with it. BIRD never
          # exports a default to the kernel (filter_from_upstream_* and
          # is_valid_network() both reject 0.0.0.0/0 and ::/0).
          {
            Gateway = "194.28.99.222";
          }
          {
            Gateway = "2a0c:b640:10::ffff";
          }
          {
            Gateway = "2a0c:b640:10::ffff";
            PreferredSource = "2a0c:b640:10::203";
            Metric = 5;
            Destination = "2001:861:4f46:24b0::17/128";
          }
          {
            Gateway = "2a0c:b640:10::ffff";
            PreferredSource = "2a0c:b640:10::203";
            Metric = 5;
            Destination = "2a0c:b641:14f:ffff:176:160:190:11/128";
          }
          # Pin the ixFabric tunnel underlay to Servperso, whatever BIRD learns.
          {
            Gateway = "194.28.99.222";
            PreferredSource = "194.28.99.203";
            Metric = 5;
            Destination = "194.28.99.186/32";
          }
          # Same for the Route64 tunnel.
          {
            Gateway = "194.28.99.222";
            PreferredSource = "194.28.99.203";
            Metric = 5;
            Destination = "45.153.82.87/32";
          }
        ];
        networkConfig.Tunnel = [
          "ip6tnl_fr_mlh1"
          "ip6tnl_fr_par1"
          "gretap_ixfabric"
          "gre_route64"
        ];
      };

      # ixFabric Düsseldorf (rs1.dus.de, sponsored by Servperso): a virtual IX
      # reached over GRETAP from our Servperso address, so it does not depend on
      # BIRD announcing the loopback.
      "30-ixfabric-dus" = {
        matchConfig.Name = "gretap_ixfabric";
        networkConfig = {
          VRF = "vrf-inet";
          IPv6AcceptRA = false;
        };
        addresses = [
          # Link scope, as on LocIX: never a source for host-originated traffic.
          {
            Address = "100.66.181.128/22";
            Scope = "link";
          }
          { Address = "2a0e:8f01:1000:46::189/64"; }
        ];
      };

      "30-route64" = {
        matchConfig.Name = "gre_route64";
        # 1500 - 20 IPv4 - 4 GRE, as set on their side.
        linkConfig.MTUBytes = 1476;
        networkConfig = {
          VRF = "vrf-inet";
          IPv6AcceptRA = false;
        };
        addresses = [ { Address = "2a11:6c7:f00:ca::2/64"; } ];
      };

      "30-locix-dus" = {
        matchConfig.PermanentMACAddress = "bc:24:11:29:c6:a4";
        networkConfig.VRF = "vrf-inet";
        addresses = [
          # Link scope keeps the kernel from picking the IX LAN address, which is not
          # routed beyond LocIX, as the source of host-originated IPv4 leaked into
          # the VRF; the BGP sessions bind it explicitly.
          {
            Address = "185.1.155.74/24";
            Scope = "link";
          }
          { Address = "2a0c:b641:701::a5:20:8674:1/64"; }
        ];
      };
    };

    netdevs."30-ixfabric-dus" = {
      netdevConfig = {
        Kind = "gretap";
        Name = "gretap_ixfabric";
        Description = "ixFabric Duesseldorf (rs1.dus.de)";
      };
      tunnelConfig = {
        Local = "194.28.99.203";
        Remote = "194.28.99.186";
        TTL = 255;
      };
    };

    # Route64 (AS212895), tunnel #60876 to r4-fra-de: free IPv6 transit, 200 Mbit/s.
    netdevs."30-route64" = {
      netdevConfig = {
        Kind = "gre";
        Name = "gre_route64";
        Description = "Route64 Frankfurt (r4-fra-de)";
      };
      tunnelConfig = {
        Local = "194.28.99.203";
        Remote = "45.153.82.87";
        TTL = 64;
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
        "gre_route64"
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
          local = "169.254.1.1";
          remote = "169.254.1.2";
        };
        addresses = [ "fe80::1:1/64" ];
        transport = {
          type = "gre-over-ip6";
          interfaceName = "ip6tnl_fr_mlh1";
          vrf = "vrf-inet";
          addresses = [ "169.254.1.1/30" ];
          endpoints = {
            local = "2a0c:b640:10::203";
            remote = "2001:861:4f46:24b0::17";
          };
        };
      };

      "fr-par1" = {
        # Webconex only takes 1400-byte packets in from Servperso (tracepath from
        # dus1, 2026-10-26); full-size fragments vanished and stalled iBGP.
        physicalMtuBytes = 1400;
        maximumOuterPacketCount = 2;
        encapsulationOverheadBytes = 64;
        interfaceName = "gre_fr_par1";
        vrf = "vrf-inet";
        endpoints = {
          local = "169.254.3.2";
          remote = "169.254.3.1";
        };
        addresses = [ "fe80::3:2/64" ];
        transport = {
          type = "gre-over-ip6";
          interfaceName = "ip6tnl_fr_par1";
          vrf = "vrf-inet";
          addresses = [ "169.254.3.2/30" ];
          endpoints = {
            local = "2a0c:b640:10::203";
            remote = "2a0c:b641:14f:ffff:176:160:190:11";
          };
        };
      };
    };
  };

  tiu.trafficShaping = trafficShaping.common // trafficShaping.hosts.de-dus1 // { enable = true; };

  sops.secrets.wireguard_private_key = {
    sopsFile = ../../secrets/de-dus1/secrets.yaml;
    owner = "systemd-network";
  };

  tiu.bird = {
    enable = true;
    profile = "backbone";
    backbone = {
      routerId = "191.96.88.1";
      myAs = 208674;
      myIPv6 = "2a0c:b641:890:ffff::1";
      myIPv4 = "191.96.88.1";
      includeLocixFilters = true;
      vrf = "vrf-inet";
      kernelTable = 100;
      kernelScanTime = 200;
      # The iBGP between dus1 and mlh1 rides a residential line with no other
      # path to fail over to: a 1.5 s detection only turned brief loss into a
      # session reset and a full table reinstall on mlh1 (2026-10-15 14:51 UTC).
      bfd.multihop = {
        interval = "1 s";
        multiplier = 10;
      };
      staticRouteAction = "unreachable";
      defaultBlackholeRoutes = false;
      imperativeRtbh.enable = true;
      directInterface = "dummy";
      babelInterfaces = [
        # Fast enough to take over from the par1-mlh1 tunnel before BFD drops iBGP.
        {
          name = "gre_fr_mlh1";
          helloInterval = "1 s";
        }
        {
          name = "gre_fr_par1";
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
          protocolName = "iBGP_fr_par1";
          neighbor = "2a0c:b641:890:ffff::3";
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
          protocolName = "BGP_Servperso_V4";
          # Full table ~1.08M (2026-12): the limit only catches a leak or a
          # deaggregation storm. Raise it before the table gets near it.
          receiveLimit = 1500000;
          local = "194.28.99.203";
          neighbor = "194.28.99.222";
          external = true;
          remoteAs = 34872;
          family = "ipv4";
          nextHopSelf = "ibgp";
        }
        {
          protocolName = "BGP_Servperso_V6";
          # Full table ~261k (2026-12); see the IPv4 limit.
          receiveLimit = 500000;
          local = "2a0c:b640:10::203";
          neighbor = "2a0c:b640:10::ffff";
          external = true;
          remoteAs = 34872;
          family = "ipv6";
          nextHopSelf = "ibgp";
        }
        # Route64: last resort both ways, behind Servperso and Webconex. Out, the
        # preference is below iBGP (80) and par1's Webconex (70). In, it only gets the
        # /44: the /48s announced to the others are more specific and win everywhere.
        # A longer path was not enough, Orange still came in through this 200M tunnel.
        {
          protocolName = "BGP_Route64_V6";
          receiveLimit = 500000;
          exportLine = "export where net = MY_IPV6_NET && source = RTS_STATIC;";
          preference = 60;
          localOnly = true;
          local = "2a11:6c7:f00:ca::2";
          neighbor = "2a11:6c7:f00:ca::1";
          external = true;
          remoteAs = 212895;
          family = "ipv6";
        }
        # ixFabric Duesseldorf route server (rs1.dus.de), over gretap_ixfabric.
        {
          protocolName = "BGP_IXFABRIC_RS1_V4";
          # ~94 routes today (2026-12): room to grow, not for a full-table leak.
          receiveLimit = 5000;
          local = "100.66.181.128";
          neighbor = "100.66.183.254";
          external = true;
          remoteAs = 24381;
          family = "ipv4";
          nextHopSelf = "ibgp";
        }
        {
          protocolName = "BGP_IXFABRIC_RS1_V6";
          receiveLimit = 5000;
          local = "2a0e:8f01:1000:46::189";
          neighbor = "2a0e:8f01:1000:46::1";
          external = true;
          remoteAs = 24381;
          family = "ipv6";
          nextHopSelf = "ibgp";
        }
      ];
      routeCollectors = [
        {
          protocolName = "HE_route_collector_V6";
          local = "2a0c:b641:890:ffff::1";
          neighbor = "2600:7000:1000::12";
          external = true;
          remoteAs = 393338;
          family = "ipv6";
          multihop = true;
          addPathsTx = true;
          importLine = "import none;";
        }
        {
          protocolName = "HE_route_collector_V4";
          local = "191.96.88.1";
          neighbor = "216.218.233.9";
          external = true;
          remoteAs = 393338;
          family = "ipv4";
          multihop = true;
          addPathsTx = true;
          importLine = "import none;";
        }
      ];
      locix = {
        # Route servers send ~1.1k v4 / ~1.9k v6 (2026-12).
        receiveLimit = 20000;
        localIPv4 = "185.1.155.74";
        localIPv6 = "2a0c:b641:701::a5:20:8674:1";
        ipv6Peers = [
          {
            protocolName = "BGP_LOCIX_RS01_V6";
            neighbor = "2a0c:b641:701::a5:20:2409:1";
          }
          {
            protocolName = "BGP_LOCIX_RS02_V6";
            neighbor = "2a0c:b641:701::a5:20:2409:2";
          }
          {
            protocolName = "BGP_LOCIX_AS112_V6";
            neighbor = "2a0c:b641:701:0:a5:0:112:1";
            remoteAs = 112;
          }
        ];
        ipv4Peers = [
          {
            protocolName = "BGP_LOCIX_RS01_V4";
            neighbor = "185.1.155.254";
          }
          {
            protocolName = "BGP_LOCIX_RS02_V4";
            neighbor = "185.1.155.253";
          }
          {
            protocolName = "BGP_LOCIX_AS112_V4";
            neighbor = "185.1.155.112";
            remoteAs = 112;
          }
        ];
      };
      clients = [ ];
    };
  };
}
