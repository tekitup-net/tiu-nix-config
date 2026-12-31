{ inputs, config, ... }:
# Marseille: no transit here. The hoster's line only carries the tunnels to par1
# and dus1; everything else -- the site's addresses included -- rides them, as on
# mlh1. The hoster gives private IPv4 behind NAT and no IPv6, so the tunnels are
# WireGuard over UDP, opened from here, instead of the GRE-over-IPv6 links.
#
# Interfaces are matched by MAC: keep the three set as static in Hyper-V.
{
  imports = [
    inputs.self.diskoConfigurations.fr-mrs1
    inputs.self.nixosModules."common-host"
    inputs.self.nixosModules."link-counters"
    inputs.self.nixosModules."local-resolver"
    inputs.self.nixosModules."looking-glass"
    inputs.self.nixosModules."network-fabric"
    inputs.self.nixosModules.bird
  ];

  tiu.commonHost = {
    hostName = "fr-mrs1";
    facterReportPath = ./facter.json;
    secretFile = ../../secrets/fr-mrs1/secrets.yaml;
  };

  # Through our own network, not the hoster's line, which also reaches the Internet:
  # the status page then says whether Marseille is reachable by its tunnels.
  sops.secrets.heartbeat_url.sopsFile = ../../secrets/fr-mrs1/heartbeat.yaml;
  tiu.periodicCurl = {
    enable = true;
    urlFile = config.sops.secrets.heartbeat_url.path;
    interface = "vrf-inet";
  };

  # Hyper-V generation 2 (UEFI): nothing registers a boot entry in its NVRAM, so
  # GRUB goes to the fallback path \EFI\BOOT\BOOTX64.EFI the firmware always tries.
  boot.loader.grub.efiInstallAsRemovable = true;

  tiu.networkFabric = {
    enable = true;
    forceInterfaces = true;
    interfaces = { };
    firewall = {
      notrackTransit = true;
      peerSourceFilters.mrssite = {
        interface = "peer_mrssite";
        ipv4Sources = [
          "191.96.88.20/31"
          "169.254.4.4/30"
        ];
        ipv6Sources = [
          "2a0c:b641:89d::/48"
          "fe80::/10"
        ];
      };
      peerLinkLocalIsolation.mrssite = {
        interface = "peer_mrssite";
        ipv4AllowedDestinations = [ "169.254.4.4/30" ];
      };
    };
    forwarding.manageForeignNextHops = false;

    vrfs.inet = {
      name = "vrf-inet";
      table = 100;
      description = "Forwarding plane: WAN, backbone and the site";
    };

    leakRoutes = [
      {
        vrf = "vrf-inet";
        destination = "0.0.0.0/0";
      }
      # No IPv6 on the WAN: host IPv6 only works through the backbone, from the
      # loopback, while BIRD is up.
      {
        vrf = "vrf-inet";
        destination = "::/0";
      }
    ];

    dummyInterfaces.loopback = {
      name = "dummy";
      networkName = "30-loopback";
      netdevName = "30-loopback";
      description = "Store the global IP addresses";
      vrf = "vrf-inet";
      addresses = [
        "2a0c:b641:890:ffff::4/128"
        "191.96.88.4/32"
      ];
    };

    networks = {
      "30-wan" = {
        matchConfig.PermanentMACAddress = "00:15:5d:0a:03:25"; # eth0
        networkConfig = {
          VRF = "vrf-inet";
          LLDP = true;
          EmitLLDP = true;
        };
        addresses = [
          { Address = "10.13.51.221/22"; }
        ];
        routes = [
          # Fallback default only: the iBGP default from par1/dus1 (metric 32)
          # must win, as on mlh1.
          {
            Gateway = "10.13.48.1";
            PreferredSource = "10.13.51.221";
            Metric = 4096;
          }
          # Pin the WireGuard underlay to the WAN: the iBGP default would send it
          # into the tunnels themselves.
          {
            Gateway = "10.13.48.1";
            PreferredSource = "10.13.51.221";
            Metric = 5;
            Destination = "94.176.160.189/32";
          }
          {
            Gateway = "10.13.48.1";
            PreferredSource = "10.13.51.221";
            Metric = 5;
            Destination = "194.28.99.203/32";
          }
          # Replies sourced from the WAN address would otherwise follow the iBGP
          # default into the backbone. Table 200 holds the WAN path alone,
          # selected by source below, as on mlh1.
          {
            Destination = "10.13.48.0/22";
            Scope = "link";
            Table = 200;
          }
          {
            Gateway = "10.13.48.1";
            Table = 200;
          }
        ];
        # Ahead of the l3mdev rule (1000).
        routingPolicyRules = [
          {
            From = "10.13.51.221";
            Table = 200;
            Priority = 900;
          }
        ];
      };

      "30-wg-fr-par1" = {
        matchConfig.Name = "wg_fr_par1";
        networkConfig.VRF = "vrf-inet";
        # 1500 - 20 IPv4 - 8 UDP - 32 WireGuard = 1440. 1420 = 1480-byte outer
        # packets, which reach par1 unfragmented; fragments to par1 are lost
        # (ping -s 1600 from mrs1, 2026-12-20), so no larger MTU.
        linkConfig = {
          MTUBytes = 1420;
          Multicast = true;
        };
        addresses = [
          { Address = "fe80::5:2/64"; }
          { Address = "169.254.5.2/30"; }
        ];
      };

      "30-wg-de-dus1" = {
        matchConfig.Name = "wg_de_dus1";
        networkConfig.VRF = "vrf-inet";
        # 1500 - 20 IPv4 - 8 UDP - 32 WireGuard = 1440. 1420 = 1480-byte outer
        # packets, which reach par1 unfragmented; fragments to par1 are lost
        # (ping -s 1600 from mrs1, 2026-12-20), so no larger MTU.
        linkConfig = {
          MTUBytes = 1420;
          Multicast = true;
        };
        addresses = [
          { Address = "fe80::6:2/64"; }
          { Address = "169.254.6.2/30"; }
        ];
      };

      # A NIC of its own between us and the site's router (eBGP, private AS),
      # added by Epitech; eth1, their shared student network, stays unmanaged.
      "30-peer-mrssite" = {
        matchConfig.Name = "peer_mrssite";
        networkConfig = {
          VRF = "vrf-inet";
          LLDP = true;
          EmitLLDP = true;
        };
        addresses = [
          { Address = "fe80::103:1/64"; }
          { Address = "169.254.4.5/30"; }
        ];
      };
    };

    netdevs = {
      "30-wg-fr-par1" = {
        netdevConfig = {
          Kind = "wireguard";
          Name = "wg_fr_par1";
          Description = "Backbone link to fr-par1";
        };
        # No ListenPort: we always open the session, from behind the NAT.
        wireguardConfig.PrivateKeyFile = config.sops.secrets.wireguard_private_key.path;
        wireguardPeers = [
          {
            PublicKey = "sSq46RIL+HRm6jRjEM690XpuZKsX6cdKtdG8J/6WZ1s=";
            Endpoint = "94.176.160.189:51820";
            # Keeps the hoster's NAT mapping open so fr-par1 can reach us.
            PersistentKeepalive = 25;
            # Babel multicast and every routed destination; no routes are added
            # (RouteTable= defaults to off), BIRD installs them.
            AllowedIPs = [
              "0.0.0.0/0"
              "::/0"
            ];
          }
        ];
      };

      "30-wg-de-dus1" = {
        netdevConfig = {
          Kind = "wireguard";
          Name = "wg_de_dus1";
          Description = "Backbone link to de-dus1";
        };
        # No ListenPort: we always open the session, from behind the NAT.
        wireguardConfig.PrivateKeyFile = config.sops.secrets.wireguard_private_key.path;
        wireguardPeers = [
          {
            PublicKey = "iMfkS2TzS/8FT1cM6wAhbarLEkQbD7l4GjkWmn3uzg8=";
            Endpoint = "194.28.99.203:51820";
            # Keeps the hoster's NAT mapping open so de-dus1 can reach us.
            PersistentKeepalive = 25;
            # Babel multicast and every routed destination; no routes are added
            # (RouteTable= defaults to off), BIRD installs them.
            AllowedIPs = [
              "0.0.0.0/0"
              "::/0"
            ];
          }
        ];
      };
    };

    mssClamp = {
      extraInterfaces = [
        "wg_fr_par1"
        "wg_de_dus1"
      ];
      # 60 bytes of IPv4/UDP/WireGuard, plus the 20 kept below the 1440 MTU.
      encapsulationOverheadBytes = 80;
    };
  };

  # Named after the peer, as on mlh1: the firewall and BGP sessions use the name.
  systemd.network.links."10-peer-mrssite" = {
    matchConfig.PermanentMACAddress = "00:15:5d:0a:03:27"; # eth2 in the installer
    linkConfig.Name = "peer_mrssite";
  };

  sops.secrets.wireguard_private_key = {
    sopsFile = ../../secrets/fr-mrs1/secrets.yaml;
    owner = "systemd-network";
  };

  tiu.bird = {
    enable = true;
    profile = "backbone";
    backbone = {
      routerId = "191.96.88.4";
      myAs = 208674;
      myIPv6 = "2a0c:b641:890:ffff::4";
      myIPv4 = "191.96.88.4";
      includeLocixFilters = false;
      vrf = "vrf-inet";
      kernelTable = 100;
      kernelScanTime = 200;
      # No full table in the kernel: our space plus the iBGP default, as on mlh1.
      kernelDefaultOnly = true;
      # Every router's multihop timers must agree (mlh1's residential line).
      bfd.multihop = {
        interval = "1 s";
        multiplier = 10;
      };
      staticRouteAction = "unreachable";
      defaultBlackholeRoutes = true;
      imperativeRtbh.enable = true;
      directInterface = "dummy";
      babelInterfaces = [
        "wg_fr_par1"
        "wg_de_dus1"
      ];
      iBgpPeers = [
        {
          protocolName = "iBGP_fr_par1";
          neighbor = "2a0c:b641:890:ffff::3";
          importDefault = true;
          # Out through Paris, the closer exit (23 ms RTT against 32 ms to
          # dus1, 2026-12-20); dus1 takes over when this session goes down.
          preference = 90;
        }
        {
          protocolName = "iBGP_de_dus1";
          neighbor = "2a0c:b641:890:ffff::1";
          importDefault = true;
        }
        # Full mesh: no default from mlh1, it has no exit of its own.
        {
          protocolName = "iBGP_fr_mlh1";
          neighbor = "2a0c:b641:890:ffff::2";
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
          asName = "MRSSITE_AS";
          asNumber = 4225119097;
          netsV4 = {
            name = "MRSSITE_NETS_V4";
            prefixes = [ "191.96.88.20/31+" ];
          };
          netsV6 = {
            name = "MRSSITE_NETS_V6";
            prefixes = [ "2a0c:b641:89d::/48+" ];
          };
          sessions = [
            {
              protocolName = "CLIENT_MRSSITE_V6";
              local = "fe80::103:1%peer_mrssite";
              neighbor = "fe80::103:2%peer_mrssite";
              families = [
                {
                  family = "ipv6";
                  importLimit = 20;
                  maxPrefixLength = 64;
                  netset = "MRSSITE_NETS_V6";
                }
              ];
            }
            {
              protocolName = "CLIENT_MRSSITE_V4";
              local = "169.254.4.5";
              neighbor = "169.254.4.6";
              families = [
                {
                  family = "ipv4";
                  importLimit = 4;
                  maxPrefixLength = 32;
                  netset = "MRSSITE_NETS_V4";
                }
              ];
            }
          ];
        }
      ];
    };
  };
}
