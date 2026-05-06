{
  inputs,
  pkgs,
  config,
  lib,
  ...
}:
let
  trafficShaping = {
    aggregateRate = "400mbit";
    defaultRate = "1kbit";
    internetInterface = "ens19";
    internetRate = "700mbit";
    tunnelInterface = "gre_de_dus1";
    peerTrunkInterface = "ens20";
    localIPv4 = "191.96.88.2/32";
    localIPv6 = "2a0c:b641:890:ffff::2/128";
    linkLocalIPv6 = "fe80::/10";
    peers = [
      {
        interface = "peer_tekitup";
        vlanId = 110;
        classMinor = "10";
        rate = "100mbit";
        priority = 0;
        quantumBytes = 3028;
        vlanFilterPriority = 10;
      }
      {
        interface = "peer_bentgnu";
        vlanId = 100;
        classMinor = "20";
        rate = "50mbit";
        priority = 1;
        quantumBytes = 1514;
        vlanFilterPriority = 20;
      }
      {
        interface = "peer_chrydel";
        vlanId = 101;
        classMinor = "30";
        rate = "50mbit";
        priority = 1;
        quantumBytes = 1514;
        vlanFilterPriority = 30;
      }
      {
        interface = "peer_vmbr0";
        vlanId = 102;
        classMinor = "40";
        rate = "50mbit";
        priority = 1;
        quantumBytes = 1514;
        vlanFilterPriority = 40;
      }
    ];
    tunnelPrefixFilters = [
      {
        family = "ipv4";
        prefix = "191.96.88.16/32";
        classMinor = "20";
        priority = 10;
      }
      {
        family = "ipv6";
        prefix = "2a0c:b641:89b::/48";
        classMinor = "20";
        priority = 20;
      }
      {
        family = "ipv4";
        prefix = "191.96.88.17/32";
        classMinor = "20";
        priority = 30;
      }
      {
        family = "ipv6";
        prefix = "2a0c:b641:899::/48";
        classMinor = "20";
        priority = 40;
      }
      {
        family = "ipv4";
        prefix = "191.96.88.128/25";
        classMinor = "30";
        priority = 50;
      }
      {
        family = "ipv4";
        prefix = "191.96.88.0/25";
        classMinor = "10";
        priority = 60;
      }
      {
        family = "ipv6";
        prefix = "2a0c:b641:891::/48";
        classMinor = "10";
        priority = 70;
      }
    ];
  };

  mssClamping = rec {
    # 1500 outer MTU - IPv6 - UDP - IPv4 - GRE.
    grePayloadMtu = 1500 - 40 - 8 - 20 - 4;
    ipv4Mss = grePayloadMtu - 20 - 20;
    ipv6Mss = grePayloadMtu - 40 - 20;
  };

  shellArgs = lib.concatMapStringsSep " " lib.escapeShellArg;
  requiredTrafficShapingInterfaces = [
    trafficShaping.internetInterface
    trafficShaping.peerTrunkInterface
    trafficShaping.tunnelInterface
  ];

  htbClassId = handle: classMinor: "${handle}:${classMinor}";
  localLeafQdisc = "cake diffserv4 triple-isolate overhead 72";
  # CAKE/fq_codel as HTB leaves can leak dropped SKBs on affected kernels.
  peerLeafQdisc = "pfifo limit 1000";

  setupPeerHtb =
    dev: handle: attachment:
    ''
      tc qdisc add dev ${lib.escapeShellArg dev} ${attachment} handle ${handle}: htb default ff
      tc class add dev ${lib.escapeShellArg dev} parent ${handle}: classid ${handle}:1 htb rate ${trafficShaping.aggregateRate} ceil ${trafficShaping.aggregateRate}
      tc class add dev ${lib.escapeShellArg dev} parent ${handle}:1 classid ${htbClassId handle "ff"} htb rate ${trafficShaping.defaultRate} ceil ${trafficShaping.aggregateRate} prio 7
      tc qdisc add dev ${lib.escapeShellArg dev} parent ${htbClassId handle "ff"} ${peerLeafQdisc}
    ''
    + lib.concatMapStringsSep "\n" (peer: ''
      tc class add dev ${lib.escapeShellArg dev} parent ${handle}:1 classid ${htbClassId handle peer.classMinor} htb rate ${peer.rate} ceil ${trafficShaping.aggregateRate} prio ${toString peer.priority} quantum ${toString peer.quantumBytes}
      tc qdisc add dev ${lib.escapeShellArg dev} parent ${htbClassId handle peer.classMinor} ${peerLeafQdisc}
    '') trafficShaping.peers;

  vlanTxFilters = lib.concatMapStringsSep "\n" (peer: ''
    tc filter add dev ${lib.escapeShellArg trafficShaping.peerTrunkInterface} parent 1: protocol 802.1Q prio ${toString peer.vlanFilterPriority} flower vlan_id ${toString peer.vlanId} classid ${htbClassId "1" peer.classMinor}
  '') trafficShaping.peers;

  localPriorityFilters = dev: ''
    tc filter add dev ${lib.escapeShellArg dev} parent 1: protocol ip prio 1 flower src_ip ${trafficShaping.localIPv4} classid 1:1
    tc filter add dev ${lib.escapeShellArg dev} parent 1: protocol ip prio 2 flower dst_ip ${trafficShaping.localIPv4} classid 1:1
    tc filter add dev ${lib.escapeShellArg dev} parent 1: protocol ipv6 prio 101 flower src_ip ${trafficShaping.localIPv6} classid 1:1
    tc filter add dev ${lib.escapeShellArg dev} parent 1: protocol ipv6 prio 102 flower dst_ip ${trafficShaping.localIPv6} classid 1:1
    tc filter add dev ${lib.escapeShellArg dev} parent 1: protocol ipv6 prio 103 flower src_ip ${trafficShaping.linkLocalIPv6} classid 1:1
    tc filter add dev ${lib.escapeShellArg dev} parent 1: protocol ipv6 prio 104 flower dst_ip ${trafficShaping.linkLocalIPv6} classid 1:1
  '';

  tunnelPrefixFilters =
    dev: ipKey:
    lib.concatMapStringsSep "\n" (
      filter:
      let
        protocol = if filter.family == "ipv4" then "ip" else "ipv6";
        priority = filter.priority + (if filter.family == "ipv4" then 0 else 100);
      in
      ''
        tc filter add dev ${lib.escapeShellArg dev} parent 10: protocol ${protocol} prio ${toString priority} flower ${ipKey} ${filter.prefix} classid ${htbClassId "10" filter.classMinor}
      ''
    ) trafficShaping.tunnelPrefixFilters;

  setupTunnelShaping = dev: ipKey: ''
    tc qdisc add dev ${lib.escapeShellArg dev} root handle 1: prio bands 2 priomap 1 1 1 1 1 1 1 1 1 1 1 1 1 1 1 1
    tc qdisc add dev ${lib.escapeShellArg dev} parent 1:1 ${localLeafQdisc}
    ${setupPeerHtb dev "10" "parent 1:2"}
    ${localPriorityFilters dev}
    ${tunnelPrefixFilters dev ipKey}
  '';

  setupInterfaceSmoothing = dev: rate: ''
    tc qdisc add dev ${lib.escapeShellArg dev} root cake bandwidth ${rate} besteffort flowblind ethernet
  '';

  trafficShapingCleanup = ''
    for dev in ${shellArgs requiredTrafficShapingInterfaces}; do
      if [ -e "/sys/class/net/$dev" ]; then
        tc qdisc del dev "$dev" root 2>/dev/null || true
      fi
    done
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
    pkgs.mtr
    pkgs.tcpdump
    pkgs.traceroute
    pkgs.whois
  ];

  environment.persistence."/persist" = {
    directories = [
      "/var/lib/comin"
    ];
  };

  boot.initrd.systemd.enable = true;
  boot.kernelPackages = pkgs.linuxPackages_latest;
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
        29035 # ip6tnl_de_dus1
        29574 # ip6tnl_fr_par1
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
            PreferredSource = "2001:861:4f46:24b0::17";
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
        ];
        networkConfig = {
          Tunnel = [
            "ip6tnl_de_dus1"
            "ip6tnl_fr_par1"
          ];
        };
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
            "peer_vmbr0"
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
      "30-peer-vmbr0" = {
        matchConfig = {
          Name = "peer_vmbr0";
        };
        addresses = [
          {
            Address = "fe80::102:1/64";
          }
          {
            Address = "169.254.1.13/30";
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
      "30-ip6tnl-de-dus1" = {
        matchConfig = {
          Name = "ip6tnl_de_dus1";
        };
        addresses = [
          {
            Address = "169.254.1.2/30";
          }
        ];
        linkConfig = {
          MTUBytes = 1452;
        };
        networkConfig = {
          Tunnel = [
            "gre_de_dus1"
          ];
        };
      };
      "30-gre-fr-par1" = {
        matchConfig = {
          Name = "gre_fr_par1";
        };
        addresses = [
          {
            Address = "fe80::2:2/64";
          }
        ];
        linkConfig = {
          MTUBytes = 1500;
          Multicast = "yes";
        };
      };
      "30-ip6tnl-fr-par1" = {
        matchConfig = {
          Name = "ip6tnl_fr_par1";
        };
        addresses = [
          {
            Address = "169.254.2.2/30";
          }
        ];
        linkConfig = {
          MTUBytes = 1452;
        };
        networkConfig = {
          Tunnel = [
            "gre_fr_par1"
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
      "30-ip6tnl-de-dus1" = {
        netdevConfig = {
          Kind = "ip6tnl";
          Name = "ip6tnl_de_dus1";
          Description = "Outer IPv4 tunnel for GRE";
        };
        tunnelConfig = {
          Mode = "ipip6";
          Local = "2001:861:4f46:24b0::17";
          Remote = "2a0c:b640:10::203";
          FooOverUDP = true;
          FOUDestinationPort = 29035;
        };
      };
      "30-gre-fr-par" = {
        netdevConfig = {
          Kind = "gre";
          Name = "gre_fr_par1";
          Description = "Interface for IGP";
        };
        tunnelConfig = {
          Local = "169.254.2.2";
          Remote = "169.254.2.1";
          DiscoverPathMTU = false;
          IgnoreDontFragment = true;
        };
      };
      "30-ip6tnl-fr-par1" = {
        netdevConfig = {
          Kind = "ip6tnl";
          Name = "ip6tnl_fr_par1";
          Description = "Outer IPv4 tunnel for GRE";
        };
        tunnelConfig = {
          Mode = "ipip6";
          Local = "2001:861:4f46:24b0::17";
          Remote = "2a0c:b641:14f:ffff:176:160:190:11";
          FooOverUDP = true;
          FOUDestinationPort = 29574;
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
      "30-peer-vmbr0" = {
        netdevConfig = {
          Kind = "vlan";
          Name = "peer_vmbr0";
        };
        vlanConfig = {
          Id = 102;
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
    enable = true;
    description = "Tunnel and customer egress traffic shaping for fr-mlh1";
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

      ${setupInterfaceSmoothing trafficShaping.internetInterface trafficShaping.internetRate}

      ${setupTunnelShaping trafficShaping.tunnelInterface "src_ip"}

      ${setupPeerHtb trafficShaping.peerTrunkInterface "1" "root"}
      ${vlanTxFilters}
    '';
    preStop = trafficShapingCleanup;
  };

  system.stateVersion = "25.11"; # Did you read the comment?
}
