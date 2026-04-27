{
  inputs,
  pkgs,
  config,
  lib,
  ...
}:
let
  trafficShaping = {
    # Shape customer traffic before it can fill the GRE/WireGuard path.
    # Peer quantums follow the same 2:1:1 ratio as the base allocations, so
    # borrowed bandwidth is shared proportionally instead of by strict priority.
    aggregateRate = "400mbit";
    defaultRate = "1kbit";
    peerTrunkInterface = "ens20";
    peerIngressIfb = "ifb_peer_rx";
    peers = [
      {
        interface = "peer_tekitup";
        vlanId = 110;
        mark = "0x200110";
        classId = "1:10";
        rate = "100mbit";
        priority = 0;
        quantumBytes = 3028;
        filterPriority = 10;
      }
      {
        interface = "peer_bentgnu";
        vlanId = 100;
        mark = "0x200100";
        classId = "1:20";
        rate = "50mbit";
        priority = 1;
        quantumBytes = 1514;
        filterPriority = 20;
      }
      {
        interface = "peer_chrydel";
        vlanId = 101;
        mark = "0x200101";
        classId = "1:30";
        rate = "50mbit";
        priority = 1;
        quantumBytes = 1514;
        filterPriority = 30;
      }
    ];
  };

  mssClamping = rec {
    # 1500 outer MTU - IPv6 - UDP - WireGuard - IPv4 - GRE.
    grePayloadMtu = 1500 - 40 - 8 - 32 - 20 - 4;
    ipv4Mss = grePayloadMtu - 20 - 20;
    ipv6Mss = grePayloadMtu - 40 - 20;
  };

  shellArgs = lib.concatMapStringsSep " " lib.escapeShellArg;
  peerInterfaces = map (peer: peer.interface) trafficShaping.peers;
  requiredTrafficShapingInterfaces = [
    trafficShaping.peerTrunkInterface
    trafficShaping.peerIngressIfb
  ]
  ++ peerInterfaces;

  setupHtb =
    dev: rate: extra_cake:
    ''
      tc qdisc del dev ${lib.escapeShellArg dev} root 2>/dev/null || true
      tc qdisc add dev ${lib.escapeShellArg dev} root handle 1: htb default ff
      tc class add dev ${lib.escapeShellArg dev} parent 1: classid 1:1 htb rate ${rate} ceil ${rate}
      tc class add dev ${lib.escapeShellArg dev} parent 1:1 classid 1:ff htb rate ${trafficShaping.defaultRate} ceil ${rate} prio 7
      tc qdisc add dev ${lib.escapeShellArg dev} parent 1:ff cake diffserv4 triple-isolate ${shellArgs extra_cake}
    ''
    + lib.concatMapStringsSep "\n" (peer: ''
      tc class add dev ${lib.escapeShellArg dev} parent 1:1 classid ${peer.classId} htb rate ${peer.rate} ceil ${rate} prio ${toString peer.priority} quantum ${toString peer.quantumBytes}
      tc qdisc add dev ${lib.escapeShellArg dev} parent ${peer.classId} cake diffserv4 triple-isolate ${shellArgs extra_cake}
    '') trafficShaping.peers;

  vlanTxFilters = lib.concatMapStringsSep "\n" (peer: ''
    tc filter add dev ${lib.escapeShellArg trafficShaping.peerTrunkInterface} parent 1: protocol 802.1Q prio ${toString peer.filterPriority} flower vlan_id ${toString peer.vlanId} classid ${peer.classId}
  '') trafficShaping.peers;

  ifbRxFilters = lib.concatMapStringsSep "\n" (peer: ''
    tc filter add dev ${lib.escapeShellArg trafficShaping.peerIngressIfb} parent 1: protocol all prio ${toString peer.filterPriority} handle ${peer.mark}/0xffffffff fw classid ${peer.classId}
  '') trafficShaping.peers;

  vlanIngressRedirects = lib.concatMapStringsSep "\n" (peer: ''
    tc qdisc del dev ${lib.escapeShellArg peer.interface} clsact 2>/dev/null || true
    tc qdisc add dev ${lib.escapeShellArg peer.interface} clsact
    tc filter add dev ${lib.escapeShellArg peer.interface} ingress matchall \
      action skbedit mark ${peer.mark}/0xffffffff pipe \
      action mirred egress redirect dev ${lib.escapeShellArg trafficShaping.peerIngressIfb}
  '') trafficShaping.peers;

  trafficShapingCleanup = ''
    for dev in ${shellArgs peerInterfaces}; do
      if [ -e "/sys/class/net/$dev" ]; then
        tc qdisc del dev "$dev" clsact 2>/dev/null || true
      fi
    done

    if [ -e ${lib.escapeShellArg "/sys/class/net/${trafficShaping.peerTrunkInterface}"} ]; then
      tc qdisc del dev ${lib.escapeShellArg trafficShaping.peerTrunkInterface} root 2>/dev/null || true
    fi

    if [ -e ${lib.escapeShellArg "/sys/class/net/${trafficShaping.peerIngressIfb}"} ]; then
      tc qdisc del dev ${lib.escapeShellArg trafficShaping.peerIngressIfb} root 2>/dev/null || true
    fi
  '';
in
{
  imports = [
    inputs.sops-nix.nixosModules.sops
    inputs.disko.nixosModules.disko
    inputs.self.diskoConfigurations.fr-mlh1
    inputs.srvos.nixosModules.server
    inputs.srvos.nixosModules.mixins-terminfo
    inputs.srvos.nixosModules.mixins-nix-experimental
    inputs.srvos.nixosModules.mixins-trusted-nix-caches
    inputs.self.nixosModules.impermanence
    inputs.self.nixosModules.shell
    inputs.comin.nixosModules.comin
  ];
  hardware.facter.reportPath = ./facter.json;
  sops = {
    age.keyFile = "/nix/persist/sops-nix-key.txt";
    defaultSopsFile = ../../secrets/common.yaml;
    secrets = {
      ssh_host_key = {
        sopsFile = ../../secrets/fr-mlh1/secrets.yaml;
      };
      wg_key = {
        sopsFile = ../../secrets/fr-mlh1/secrets.yaml;
      };
      passwd_alarsan68 = {
        sopsFile = ../../secrets/fr-mlh1/secrets.yaml;
        neededForUsers = true;
      };
    };
  };

  services.comin = {
    enable = true;
    remotes = [
      {
        name = "origin";
        url = "https://git.sr.ht/~albertlarsan68/tiu-nix-config";
      }
    ];
  };

  environment.systemPackages = [
    pkgs.traceroute
    pkgs.tcpdump
    pkgs.whois
  ];

  environment.persistence."/persist" = {
    directories = [
      "/var/lib/comin"
    ];
  };

  boot.initrd.systemd.enable = true;
  boot.kernelPackages = pkgs.linuxPackages_latest;
  boot.kernelModules = [ "ifb" ];
  boot.kernel.sysctl = {
    "net.core.rmem_max" = 16777216;
    "net.core.rmem_default" = 16777216;
  };

  fileSystems."/persist".neededForBoot = true;
  fileSystems."/var/log".neededForBoot = true;

  system.nixos-init.enable = true;
  services.userborn.enable = true;
  system.etc.overlay.enable = true;

  nix.settings.auto-optimise-store = true;
  nix.daemonCPUSchedPolicy = "batch";
  services.qemuGuest.enable = true;
  srvos.boot.consoles = [ "tty0" ];

  users.mutableUsers = false;
  users.users.alarsan68 = {
    openssh.authorizedKeys.keys = [
      "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIKoBEnt0UE86CL8VMzXukzpAgG4Qk0Sx9DBOv4BnVIIy alarsan68"
      "sk-ssh-ed25519@openssh.com AAAAGnNrLXNzaC1lZDI1NTE5QG9wZW5zc2guY29tAAAAIMnUlaku3VnrDbhErcWNdc5HlAKeW4MD1xGwNqv1gAy8AAAABHNzaDo= Yubikey 5CN Cles"
      "ssh-rsa AAAAB3NzaC1yc2EAAAADAQABAAACAQDF5Ti/vojxgZD0a50a7rsfEHvEBKfmuOltQbUisr0QN966RKJK422b8robGUzG/FJIi7oJVYkqN82xHOeez967d2MIrDRCRhk32n5Tc4HLkZYsD8zskY1Sg0ivyumuDprDccFI10JVNq2nDQInKRE95/Gdp+D35ndScQH62hQyHSrBB9Exgq/OUZx0gvb/olnzmmonPVQz/6JoMoQ+DuHkhlVY5e8bruQqsSfABpLyc1uOciEACBuvVjO+PtOgVyCGYOqN9lKnOKcfWCm96/rtobg9bKCK7oVgfju02cXfabxuiomoYr8wsjuSIAgbAm7Wu2JiFmFwL3z23C5AbKu/bZwPnvjxW/KahHs06vpbxqS20bLN9ROqt9vgY7sg3apBguAja03koYCEVWmOaB3vd5dU+mSjqjJlAlSBQLdWtFNOR12Pg0PjFQJqo4LnC2fxrhFvzVFuerHWSVGlU/MwI7cC1VkvfOFnEHnUlLMAzL9z90p8xfYJvPpQjCbALc85o0TaM/qm/n7ffp6sB9/MK8slszIasQVAst4mJjL6lKPDuN37fzi2YFzRbTor2ptxJbo+MhmfM0RETRb3AuI17tqjFn8/4j2+AaxD1lyG5j8vUnCtd0ZKuk907F19fLmKF7DQOGUIrtp47jEN0/zYLCQQeqQ6vEg+xVJQwjQc/Q== cardno:23_839_811"
    ];
    linger = true;
    isNormalUser = true;
    extraGroups = [
      "wheel"
      "bird"
    ];
    description = "Albert Larsan";
    hashedPasswordFile = config.sops.secrets.passwd_alarsan68.path;
  };
  networking = {
    useNetworkd = true;
    hostName = "fr-mlh1";
    domain = "tekitup.fr";
    networkmanager.enable = false;
    enableIPv6 = true;
    nftables = {
      enable = true;
      tables."mss-clamp" = {
        family = "inet";
        content = ''
          chain forward {
            type filter hook forward priority mangle; policy accept;

            iifname "gre_de_dus1" meta nfproto ipv4 meta l4proto tcp tcp flags & syn == syn tcp option maxseg size gt ${toString mssClamping.ipv4Mss} tcp option maxseg size set ${toString mssClamping.ipv4Mss}
            oifname "gre_de_dus1" meta nfproto ipv4 meta l4proto tcp tcp flags & syn == syn tcp option maxseg size gt ${toString mssClamping.ipv4Mss} tcp option maxseg size set ${toString mssClamping.ipv4Mss}
            iifname "gre_de_dus1" meta nfproto ipv6 meta l4proto tcp tcp flags & syn == syn tcp option maxseg size gt ${toString mssClamping.ipv6Mss} tcp option maxseg size set ${toString mssClamping.ipv6Mss}
            oifname "gre_de_dus1" meta nfproto ipv6 meta l4proto tcp tcp flags & syn == syn tcp option maxseg size gt ${toString mssClamping.ipv6Mss} tcp option maxseg size set ${toString mssClamping.ipv6Mss}
          }
        '';
      };
    };
    useDHCP = false;
    firewall = {
      rejectPackets = true;
      checkReversePath = "loose";
      allowedUDPPorts = [
        3784 # eBFD
        4784 # iBFD
        6696 # Babel
        29035 # wg_de_dus1
      ];
      allowedTCPPorts = [
        179 # BGP
      ];
    };
    interfaces = lib.mkForce { };
    # interfaces = {
    #   "lo" = {
    #     useDHCP = false;
    #     ipv6 = {
    #       addresses = [
    #         {
    #           address = "2a0c:b641:890:ffff::2";
    #           prefixLength = 128;
    #         }
    #         {
    #           address = "191.96.88.2";
    #           prefixLength = 32;
    #         }
    #       ];
    #     };
    #   };
    #   "ens18" = {
    #     useDHCP = false;
    #   };
    #   "ens19" = {
    #     useDHCP = false;
    #   };
    #   "ens20" = {
    #     useDHCP = false;
    #   };
    #   "ens21" = {
    #     useDHCP = false;
    #   };
    # };
    wireguard = {
      enable = true;
      interfaces = {
        "wg_de_dus1" = {
          allowedIPsAsRoutes = false;
          # dynamicEndpointRefreshSeconds = 3600;
          listenPort = 29035;
          ips = [
            "169.254.1.2/30"
          ];
          peers = [
            {
              allowedIPs = [
                "169.254.1.1/32"
              ];
              name = "de-dus1.tekitup.fr";
              endpoint = "[2a0c:b641:870::31]:29035";
              persistentKeepalive = 25;
              publicKey = "EkJ9etbe26sVE3MLeruogUpe8tyt6h9FPo/OK7RZGGE=";
            }
          ];
          privateKeyFile = config.sops.secrets.wg_key.path;
          fwMark = "0x10001";
        };
        # "wg-tekitup" = {
        #   allowedIPsAsRoutes = true;
        #   dynamicEndpointRefreshSeconds = 3600;
        #   listenPort = 30001;
        #
        #   ips = [
        #     "fe80:1234:5678::1/64"
        #   ];
        #   peers = [
        #     {
        #       allowedIPs = [
        #         "2a0c:b641:891::/48"
        #         "2a0c:b641:89b::/48"
        #         "fe80:1234:5678::2/128"
        #       ];
        #       name = "FW-MUL-TIU-OPNSENSE";
        #       endpoint = "[2001:861:4f46:24b0:be24:11ff:fe61:3589]:30001";
        #       persistentKeepalive = 25;
        #       publicKey = "vEY6DnZ9mMjzbxDgWTnsUmeN15kEyUQiuMvpzafB7iw=";
        #     }
        #   ];
        #   privateKeyFile = config.sops.secrets.wg_key.path;
        # };
      };
    };

  };
  systemd.network = {
    networks = {
      "30-loopback" = {
        matchConfig = {
          Name = "dummy";
        };
        addresses = [
          {
            Address = "2a0c:b641:890:ffff::2/128";
          }
          {
            Address = "191.96.88.2/32";
          }
        ];
      };
      "30-management" = {
        matchConfig = {
          PermanentMACAddress = "bc:24:11:81:f2:34";
        };
        addresses = [
          {
            Address = "10.30.10.217/24";
          }
        ];
      };
      "30-wan" = {
        matchConfig = {
          PermanentMACAddress = "bc:24:11:92:6a:ed";
        };
        addresses = [
          {
            Address = "10.66.86.17/24";
          }
          {
            Address = "2001:861:4f46:24b0::17/64";
          }
        ];
        routes = [
          {
            Gateway = "10.66.86.254";
            Metric = 2147483647;
            PreferredSource = "10.66.86.17";
          }
          {
            Gateway = "fe80::4615:24ff:fe1c:3554";
            Metric = 2147483647;
          }
          {
            Gateway = "10.66.86.254";
            Table = "wan";
            PreferredSource = "10.66.86.17";
          }
          {
            Gateway = "fe80::4615:24ff:fe1c:3554";
            Table = "wan";
          }
        ];
        routingPolicyRules = [
          {
            FirewallMark = 65537;
            Table = "wan";
            Family = "both";
          }
        ];
      };
      "30-peering" = {
        matchConfig = {
          PermanentMACAddress = "bc:24:11:3f:d2:cb";
          Kind = "!vlan";
        };
        networkConfig = {
          VLAN = [
            "peer_tekitup"
            "peer_bentgnu"
            "peer_chrydel"
          ];
        };
      };
      "30-peer-tekitup" = {
        matchConfig = {
          Name = "peer_tekitup";
        };
        addresses = [
          {
            Address = "fe80::110:1/64";
          }
        ];
      };
      "30-peer-bentgnu" = {
        matchConfig = {
          Name = "peer_bentgnu";
        };
        addresses = [
          {
            Address = "fe80::100:1/64";
          }
          {
            Address = "169.254.1.9/30";
          }
        ];
      };
      "30-peer-chrydel" = {
        matchConfig = {
          Name = "peer_chrydel";
        };
        addresses = [
          {
            Address = "169.254.1.5/30";
          }
        ];
      };
      "30-gre-de-dus1" = {
        matchConfig = {
          Name = "gre_de_dus1";
        };
        addresses = [
          {
            Address = "fe80::1:2/64";
          }
        ];
        linkConfig = {
          MTUBytes = 1500;
          Multicast = "yes";
        };
      };
      "30-ifb-peer-rx" = {
        matchConfig.Name = trafficShaping.peerIngressIfb;
        linkConfig = {
          ActivationPolicy = "always-up";
          RequiredForOnline = "no";
        };
      };
      "40-wg_de_dus1" = {
        matchConfig.Name = "wg_de_dus1";
        networkConfig = {
          Tunnel = [
            "gre_de_dus1"
          ];
        };
      };
    };
    netdevs = {
      "30-loopback" = {
        netdevConfig = {
          Kind = "dummy";
          Name = "dummy";
          Description = "Store the global IP addresses";
        };
      };
      "30-gre-de-dus1" = {
        netdevConfig = {
          Kind = "gre";
          Name = "gre_de_dus1";
          Description = "Interface for IGP";
        };
        tunnelConfig = {
          Local = "169.254.1.2";
          Remote = "169.254.1.1";
          DiscoverPathMTU = false;
          IgnoreDontFragment = true;
        };
      };
      "30-peer-tekitup" = {
        netdevConfig = {
          Kind = "vlan";
          Name = "peer_tekitup";
        };
        vlanConfig = {
          Id = 110;
        };
      };
      "30-peer-bentgnu" = {
        netdevConfig = {
          Kind = "vlan";
          Name = "peer_bentgnu";
        };
        vlanConfig = {
          Id = 100;
        };
      };
      "30-peer-chrydel" = {
        netdevConfig = {
          Kind = "vlan";
          Name = "peer_chrydel";
        };
        vlanConfig = {
          Id = 101;
        };
      };
      "30-ifb-peer-rx" = {
        netdevConfig = {
          Kind = "ifb";
          Name = trafficShaping.peerIngressIfb;
          Description = "Ingress shaping concentrator for customer VLANs";
        };
      };
    };

    config = {
      networkConfig = {
        IPv6Forwarding = true;
        IPv4Forwarding = true;
        ManageForeignRoutes = false;
        ManageForeignRoutingPolicyRules = false;
        ManageForeignNextHops = false;
      };
      routeTables = {
        wan = 106686;
      };
    };
  };

  services = {
    openssh.startWhenNeeded = true;
    openssh.hostKeys = [
      {
        inherit (config.sops.secrets.ssh_host_key) path;
        type = "ed25519";
      }
    ];

    bird = {
      enable = true;
      autoReload = true;
      checkConfig = true;
      config = builtins.readFile ./bird.conf;
      # package = pkgs.bird2;
    };
  };

  systemd.services.fr-mlh1-traffic-shaping = {
    description = "Traffic shaping for fr-mlh1 customer VLANs";
    after = [ "systemd-networkd.service" ];
    wants = [ "systemd-networkd.service" ];
    wantedBy = [ "multi-user.target" ];
    path = [
      pkgs.iproute2
    ];
    serviceConfig = {
      Type = "oneshot";
      RemainAfterExit = true;
    };
    script = ''
      set -euo pipefail

      for dev in ${shellArgs requiredTrafficShapingInterfaces}; do
        for _ in $(seq 1 30); do
          [ -e "/sys/class/net/$dev" ] && break
          sleep 1
        done
        [ -e "/sys/class/net/$dev" ] || {
          echo "Required traffic-shaping interface $dev did not appear" >&2
          exit 1
        }
      done

      ${trafficShapingCleanup}

      ${setupHtb trafficShaping.peerIngressIfb trafficShaping.aggregateRate [
        "overhead"
        "104"
      ]}
      ${ifbRxFilters}
      ${vlanIngressRedirects}

      ${setupHtb trafficShaping.peerTrunkInterface trafficShaping.aggregateRate [
        "ethernet"
        "ether-vlan"
      ]}
      ${vlanTxFilters}
    '';
    preStop = trafficShapingCleanup;
  };

  system.stateVersion = "25.11"; # Did you read the comment?
}
