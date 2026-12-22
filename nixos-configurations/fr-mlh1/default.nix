{ inputs, ... }:
let
  trafficShaping = import ../../nixos-modules/traffic-shaping/backbone.nix;
in
{
  imports = [
    inputs.self.diskoConfigurations.fr-mlh1
    inputs.self.nixosModules."common-host"
    inputs.self.nixosModules."local-resolver"
    inputs.self.nixosModules."network-fabric"
    inputs.self.nixosModules."traffic-shaping"
    inputs.self.nixosModules.bird
  ];

  tiu.commonHost = {
    hostName = "fr-mlh1";
    facterReportPath = ./facter.json;
    secretFile = ../../secrets/fr-mlh1/secrets.yaml;
  };

  tiu.periodicCurl = {
    enable = true;
    url = "https://status.tekitup.net/ext/heartbeat/pop-mulhouse-1:confident-nightingale-gallant-jepsen";
    interface = "ens19";
  };

  tiu.networkFabric = {
    enable = true;
    forceInterfaces = true;
    interfaces = { };
    firewall = {
      extraUDPPorts = [ 3784 ];
      notrackTransit = true;
      peerSourceFilters = {
        tekitup = {
          interface = "peer_tekitup";
          ipv4Sources = [ "191.96.88.64/26" ];
          ipv6Sources = [
            "2a0c:b641:891::/48"
            "fe80::/10"
          ];
        };
        bentgnu = {
          interface = "peer_bentgnu";
          ipv4Sources = [
            "191.96.88.16"
            "169.254.1.8/30"
          ];
          ipv6Sources = [
            "2a0c:b641:89b::/48"
            "fe80::/10"
          ];
        };
        chrydel = {
          interface = "peer_chrydel";
          ipv4Sources = [
            "191.96.88.128/25"
            "169.254.1.4/30"
          ];
          ipv6Sources = [ "fe80::/10" ];
        };
        vmbr0 = {
          interface = "peer_vmbr0";
          ipv4Sources = [
            "191.96.88.18/31"
            "169.254.1.12/30"
          ];
          ipv6Sources = [
            "2a0c:b641:899::/48"
            "fe80::/10"
          ];
        };
      };
      peerLinkLocalIsolation = {
        bentgnu = {
          interface = "peer_bentgnu";
          ipv4AllowedDestinations = [ "169.254.1.8/30" ];
        };
        chrydel = {
          interface = "peer_chrydel";
          ipv4AllowedDestinations = [ "169.254.1.4/30" ];
        };
        vmbr0 = {
          interface = "peer_vmbr0";
          ipv4AllowedDestinations = [ "169.254.1.12/30" ];
        };
      };
    };
    forwarding.manageForeignNextHops = false;

    vrfs.inet = {
      name = "vrf-inet";
      table = 100;
      description = "Forwarding plane: WAN, backbone, customers and the full tables";
    };

    # The default table keeps a plain static default out of ens19 -- the same
    # interface the tunnels use -- resolved one level down in vrf-inet.
    leakRoutes = [
      {
        vrf = "vrf-inet";
        destination = "0.0.0.0/0";
      }
      {
        vrf = "vrf-inet";
        destination = "::/0";
        # Source host-originated traffic from ens19 (WAN), not the loopback: the
        # loopback is only reachable while 2a0c:b641:890::/44 is actually being
        # announced, so using it would break the management plane exactly when
        # BIRD is down. The transit address sits in the upstream's own space and
        # is returnable regardless. IPv4 is forced to the same choice -- the
        # kernel rejects a prefsrc on an IPv4 leak route entirely.
        preferredSource = "2001:861:4f46:24b0::17";
      }
    ];

    dummyInterfaces.loopback = {
      name = "dummy";
      networkName = "30-loopback";
      netdevName = "30-loopback";
      description = "Store the global IP addresses";
      vrf = "vrf-inet";
      addresses = [
        "2a0c:b641:890:ffff::2/128"
        "191.96.88.2/32"
      ];
    };

    networks = {
      # Stays in the default VRF. UseGateway=false so its RA default does not
      # outrank the ens19 static default for host-originated traffic.
      "30-management" = {
        matchConfig.PermanentMACAddress = "bc:24:11:81:f2:34";
        networkConfig = {
          MulticastDNS = true;
          IPv6AcceptRA = true;
          LLDP = true;
          EmitLLDP = true;
        };
        ipv6AcceptRAConfig.UseGateway = false;
        addresses = [
          { Address = "10.30.10.217/24"; }
        ];
      };

      "30-wan" = {
        matchConfig.PermanentMACAddress = "bc:24:11:92:6a:ed";
        networkConfig = {
          VRF = "vrf-inet";
          LLDP = true;
          EmitLLDP = true;
        };
        addresses = [
          { Address = "10.66.86.17/24"; }
          { Address = "2001:861:4f46:24b0::17/64"; }
        ];
        routes = [
          # Fallback default only: BIRD installs the iBGP default from par1/dus1 at
          # metric 32, which must win over this one (networkd's IPv4 default is
          # metric 0). This one carries traffic only while BIRD has no iBGP default.
          {
            Gateway = "10.66.86.254";
            PreferredSource = "10.66.86.17";
            Metric = 4096;
          }
          {
            Gateway = "fe80::4615:24ff:fe1c:3554";
            PreferredSource = "2001:861:4f46:24b0::17";
            Metric = 4096;
          }
          {
            Gateway = "fe80::4615:24ff:fe1c:3554";
            PreferredSource = "2001:861:4f46:24b0::17";
            Metric = 5;
            Destination = "2a0c:b640:10::203/128";
          }
          {
            Gateway = "fe80::4615:24ff:fe1c:3554";
            PreferredSource = "2001:861:4f46:24b0::17";
            Metric = 5;
            Destination = "2a0c:b641:14f:ffff:176:160:190:11/128";
          }
          # The full table in table 100 outranks the default above for every real
          # destination, sending host-originated IPv4 into the backbone with a
          # private source that can never be answered. Table 200 holds the WAN
          # path alone, selected by source below.
          {
            Destination = "10.66.86.0/24";
            Scope = "link";
            Table = 200;
          }
          {
            Gateway = "10.66.86.254";
            Table = 200;
          }
        ];
        # Ahead of the l3mdev rule (1000), so the full table is never consulted.
        routingPolicyRules = [
          {
            From = "10.66.86.17";
            Table = 200;
            Priority = 900;
          }
        ];
        networkConfig.Tunnel = [
          "ip6tnl_de_dus1"
          "ip6tnl_fr_par1"
          "gre_fr_par1_v4"
        ];
      };

      "30-gre-fr-par1-v4" = {
        matchConfig.Name = "gre_fr_par1_v4";
        networkConfig.VRF = "vrf-inet";
        # Two 1500-byte outer packets: 2 * (1500 - 20 IPv4) - 4 GRE.
        linkConfig = {
          MTUBytes = 2956;
          Multicast = true;
        };
        addresses = [ { Address = "fe80::7:2/64"; } ];
      };

      "30-peering" = {
        matchConfig = {
          PermanentMACAddress = "bc:24:11:3f:d2:cb";
          Kind = "!vlan";
        };
        networkConfig = {
          VRF = "vrf-inet";
          LLDP = true;
          EmitLLDP = true;
        };
        networkConfig.VLAN = [
          "peer_tekitup"
          "peer_bentgnu"
          "peer_chrydel"
          "peer_vmbr0"
        ];
      };

      "30-peer-tekitup" = {
        matchConfig.Name = "peer_tekitup";
        networkConfig = {
          VRF = "vrf-inet";
          LLDP = true;
          EmitLLDP = true;
        };
        addresses = [
          { Address = "fe80::110:1/64"; }
        ];
      };

      "30-peer-bentgnu" = {
        matchConfig.Name = "peer_bentgnu";
        networkConfig = {
          VRF = "vrf-inet";
          LLDP = true;
          EmitLLDP = true;
        };
        addresses = [
          { Address = "fe80::100:1/64"; }
          { Address = "169.254.1.9/30"; }
        ];
      };

      "30-peer-chrydel" = {
        matchConfig.Name = "peer_chrydel";
        networkConfig = {
          VRF = "vrf-inet";
          LLDP = true;
          EmitLLDP = true;
        };
        addresses = [
          { Address = "169.254.1.5/30"; }
        ];
      };

      "30-peer-vmbr0" = {
        matchConfig.Name = "peer_vmbr0";
        networkConfig = {
          VRF = "vrf-inet";
          LLDP = true;
          EmitLLDP = true;
        };
        addresses = [
          { Address = "fe80::102:1/64"; }
          { Address = "169.254.1.13/30"; }
        ];
      };
    };

    # Second tunnel to par1, over IPv4 through the Bbox's NAT; see fr-par1.
    netdevs."30-gre-fr-par1-v4" = {
      netdevConfig = {
        Kind = "gre";
        Name = "gre_fr_par1_v4";
        Description = "Backbone link to fr-par1 over IPv4";
      };
      tunnelConfig = {
        Local = "10.66.86.17";
        Remote = "94.176.160.189";
        # Not inherited: Babel sends with TTL 1, which would die at the first hop.
        TTL = 64;
        DiscoverPathMTU = false;
        IgnoreDontFragment = true;
      };
    };
    mssClamp.extraInterfaces = [ "gre_fr_par1_v4" ];

    vlans = {
      "peer-tekitup" = {
        name = "peer_tekitup";
        id = 110;
      };
      "peer-bentgnu" = {
        name = "peer_bentgnu";
        id = 100;
      };
      "peer-chrydel" = {
        name = "peer_chrydel";
        id = 101;
      };
      "peer-vmbr0" = {
        name = "peer_vmbr0";
        id = 102;
      };
    };

    backboneLinks = {
      "de-dus1" = {
        physicalMtuBytes = 1500;
        maximumOuterPacketCount = 2;
        encapsulationOverheadBytes = 64;
        interfaceName = "gre_de_dus1";
        vrf = "vrf-inet";
        endpoints = {
          local = "169.254.1.2";
          remote = "169.254.1.1";
        };
        addresses = [ "fe80::1:2/64" ];
        transport = {
          type = "gre-over-ip6";
          interfaceName = "ip6tnl_de_dus1";
          vrf = "vrf-inet";
          addresses = [ "169.254.1.2/30" ];
          endpoints = {
            local = "2001:861:4f46:24b0::17";
            remote = "2a0c:b640:10::203";
          };
        };
      };

      "fr-par1" = {
        physicalMtuBytes = 1500;
        maximumOuterPacketCount = 2;
        encapsulationOverheadBytes = 64;
        interfaceName = "gre_fr_par1";
        vrf = "vrf-inet";
        netdevName = "30-gre-fr-par";
        endpoints = {
          local = "169.254.2.2";
          remote = "169.254.2.1";
        };
        addresses = [ "fe80::2:2/64" ];
        transport = {
          type = "gre-over-ip6";
          interfaceName = "ip6tnl_fr_par1";
          vrf = "vrf-inet";
          addresses = [ "169.254.2.2/30" ];
          endpoints = {
            local = "2001:861:4f46:24b0::17";
            remote = "2a0c:b641:14f:ffff:176:160:190:11";
          };
        };
      };
    };
  };

  tiu.trafficShaping = trafficShaping.common // trafficShaping.hosts.fr-mlh1 // { enable = true; };

  tiu.bird = {
    enable = true;
    profile = "backbone";
    backbone = {
      routerId = "191.96.88.2";
      myAs = 208674;
      myIPv6 = "2a0c:b641:890:ffff::2";
      myIPv4 = "191.96.88.2";
      includeLocixFilters = true;
      vrf = "vrf-inet";
      kernelTable = 100;
      kernelScanTime = 200;
      # Rewriting the full table into the kernel fed a loop: each sweep overflowed
      # the netlink socket, which forced another full resync, pinning BIRD at ~90%
      # CPU (2026-12-16). The FIB gets our space plus the iBGP default instead.
      kernelDefaultOnly = true;
      # The iBGP between dus1 and mlh1 rides a residential line with no other
      # path to fail over to: a 1.5 s detection only turned brief loss into a
      # session reset and a full table reinstall on mlh1 (2026-10-15 14:51 UTC).
      bfd.multihop = {
        interval = "1 s";
        multiplier = 10;
      };
      staticRouteAction = "unreachable";
      defaultBlackholeRoutes = true;
      imperativeRtbh.enable = true;
      directInterface = "dummy";
      babelInterfaces = [
        {
          name = "gre_de_dus1";
          helloInterval = "1 s";
        }
        # Both ends must agree. Below the default 96 so that mrs1 and mlh1 meet in
        # Paris. Fast hellos, here and on the dus1 links that take over, keep a
        # failover to a few seconds, inside the 10 s after which BFD drops iBGP.
        {
          name = "gre_fr_par1_v4";
          rxcost = 64;
          helloInterval = "500 ms";
          limit = 12;
        }
        # Last resort, behind the detour through dus1 (2 * 96): 65 ms RTT against 40.
        {
          name = "gre_fr_par1";
          rxcost = 256;
        }
      ];
      iBgpPeers = [
        {
          protocolName = "iBGP_de_dus1";
          neighbor = "2a0c:b641:890:ffff::1";
          importDefault = true;
          # Send outbound through Düsseldorf: since 2026-12-02 the IPv6 path from
          # Webconex to this line (AS5410) goes 6939 1299, putting the par1 tunnel
          # at 72 ms RTT against 26 ms to dus1. Falls back to par1 when this
          # session goes down. Paris was preferred from 2026-11-01 over ~30% loss
          # in phases towards dus1, likely the BIRD churn fixed on 2026-12-16.
          preference = 90;
        }
        {
          protocolName = "iBGP_fr_par1";
          neighbor = "2a0c:b641:890:ffff::3";
          importDefault = true;
        }
        # Full mesh; no default either way, mrs1 has no exit of its own.
        {
          protocolName = "iBGP_fr_mrs1";
          neighbor = "2a0c:b641:890:ffff::4";
        }
      ];
      externalPeers = [ ];
      routeCollectors = [ ];
      locix = {
        ipv4Peers = [ ];
        ipv6Peers = [ ];
      };
      clients = [
        {
          asName = "TEKITUP_AS";
          asNumber = 4284758580;
          netsV4 = {
            name = "TEKITUP_NETS_V4";
            prefixes = [ "191.96.88.64/26+" ];
          };
          netsV6 = {
            name = "TEKITUP_NETS_V6";
            prefixes = [ "2a0c:b641:891::/48+" ];
          };
          sessions = [
            {
              protocolName = "CLIENT_TEKITUP";
              local = "fe80::110:1%peer_tekitup";
              neighbor = "fe80::110:2%peer_tekitup";
              bfd = true;
              bfdInterface = "peer_tekitup";
              families = [
                {
                  family = "ipv4";
                  importLimit = 10;
                  maxPrefixLength = 26;
                  netset = "TEKITUP_NETS_V4";
                  extendedNextHop = true;
                }
                {
                  family = "ipv6";
                  importLimit = 20;
                  maxPrefixLength = 64;
                  netset = "TEKITUP_NETS_V6";
                }
              ];
            }
          ];
        }

        {
          asName = "BENTGNU_AS";
          asNumber = 4266848367;
          netsV4 = {
            name = "BENTGNU_NETS_V4";
            prefixes = [ "191.96.88.16/32+" ];
          };
          netsV6 = {
            name = "BENTGNU_NETS_V6";
            prefixes = [ "2a0c:b641:89b::/48+" ];
          };
          sessions = [
            {
              protocolName = "CLIENT_BENTGNU_V6";
              local = "fe80::100:1%peer_bentgnu";
              neighbor = "fe80::100:2%peer_bentgnu";
              families = [
                {
                  family = "ipv6";
                  importLimit = 20;
                  maxPrefixLength = 64;
                  netset = "BENTGNU_NETS_V6";
                }
              ];
            }
            {
              protocolName = "CLIENT_BENTGNU_V4";
              local = "169.254.1.9";
              neighbor = "169.254.1.10";
              families = [
                {
                  family = "ipv4";
                  importLimit = 10;
                  maxPrefixLength = 32;
                  netset = "BENTGNU_NETS_V4";
                }
              ];
            }
          ];
        }

        {
          asName = "CHRYDEL_AS";
          asNumber = 4277848690;
          netsV4 = {
            name = "CHRYDEL_NETS_V4";
            prefixes = [ "191.96.88.128/25+" ];
          };
          sessions = [
            {
              protocolName = "CLIENT_CHRYDEL";
              local = "169.254.1.5";
              neighbor = "169.254.1.6";
              families = [
                {
                  family = "ipv4";
                  importLimit = 10;
                  maxPrefixLength = 26;
                  netset = "CHRYDEL_NETS_V4";
                }
              ];
            }
          ];
        }

        {
          asName = "VMBR0_AS";
          asNumber = 4277667365;
          netsV4 = {
            name = "VMBR0_NETS_V4";
            prefixes = [ "191.96.88.18/31+" ];
          };
          netsV6 = {
            name = "VMBR0_NETS_V6";
            prefixes = [ "2a0c:b641:899::/48+" ];
          };
          sessions = [
            {
              protocolName = "CLIENT_VMBR0_V6";
              local = "fe80::102:1%peer_vmbr0";
              neighbor = "fe80::102:2%peer_vmbr0";
              families = [
                {
                  family = "ipv6";
                  importLimit = 20;
                  maxPrefixLength = 64;
                  netset = "VMBR0_NETS_V6";
                }
              ];
            }
            {
              protocolName = "CLIENT_VMBR0_V4";
              local = "169.254.1.13";
              neighbor = "169.254.1.14";
              families = [
                {
                  family = "ipv4";
                  importLimit = 10;
                  maxPrefixLength = 32;
                  netset = "VMBR0_NETS_V4";
                }
              ];
            }
          ];
        }
      ];
    };
  };
}
