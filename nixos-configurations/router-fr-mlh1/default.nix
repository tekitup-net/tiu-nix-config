{ inputs, config, ... }:
{
  imports = [
    inputs.self.diskoConfigurations.router-fr-mlh1
    inputs.self.nixosModules."common-host"
    inputs.self.nixosModules."link-counters"
    inputs.self.nixosModules."local-resolver"
    inputs.self.nixosModules."network-fabric"
    inputs.self.nixosModules.bird
  ];

  tiu.commonHost = {
    hostName = "router-fr-mlh1";
    facterReportPath = ./facter.json;
    secretFile = ../../secrets/router-fr-mlh1/secrets.yaml;
  };

  sops.secrets.heartbeat_url.sopsFile = ../../secrets/router-fr-mlh1/heartbeat.yaml;
  tiu.periodicCurl = {
    enable = true;
    urlFile = config.sops.secrets.heartbeat_url.path;
  };

  tiu.networkFabric = {
    enable = true;
    forceInterfaces = true;
    interfaces = { };
    firewall = {
      bfdPorts = [ 3784 ];
      enableBabel = false;
      # Rolled out here first: no VRF and a single upstream session.
      notrackTransit = true;
    };
    forwarding.manageForeignNextHops = false;

    dummyInterfaces.dummy = {
      name = "dummy0";
      networkName = "30-dummy";
      netdevName = "30-dummy";
      addresses = [
        "191.96.88.64/32"
        "2a0c:b641:891:ffff::1/128"
      ];
    };

    networks = {
      "30-management" = {
        matchConfig.PermanentMACAddress = "bc:24:11:79:d9:c1";
        networkConfig = {
          MulticastDNS = true;
          # With a public address here, traffic from the Internet went around OPNsense.
          IPv6AcceptRA = false;
          LLDP = true;
          EmitLLDP = true;
        };

        addresses = [
          { Address = "10.30.10.218/24"; }
        ];
      };

      "30-trunk" = {
        matchConfig = {
          PermanentMACAddress = "bc:24:11:77:66:07";
          Kind = "!vlan";
        };
        networkConfig = {
          LLDP = true;
          EmitLLDP = true;
        };
        networkConfig.VLAN = [
          "peer_fr_mlh1"
          "opnsense_wan"
          "vm_191_126"
          "vm_191_67"
          "vm_191_68"
          "vm_191_69"
          "vm_191_70"
        ];
      };

      "30-peer-fr-mlh1" = {
        matchConfig.Name = "peer_fr_mlh1";
        networkConfig = {
          LLDP = true;
          EmitLLDP = true;
        };
        addresses = [
          { Address = "fe80::110:2/64"; }
        ];
      };

      "30-vm-191-126" = {
        matchConfig.Name = "vm_191_126";
        networkConfig = {
          LLDP = true;
          EmitLLDP = true;
        };
        addresses = [
          { Address = "169.254.1.9/32"; }
        ];
        routes = [
          {
            # Smolder took .118 on 2027-01-02 (swap with a member's server): the
            # interface keeps its old name, renaming it would recreate the VLAN.
            Destination = "191.96.88.118/32";
            Gateway = "191.96.88.118";
            GatewayOnLink = true;
            # Without it, changing the address above drops this route for good:
            # .126 was cut from 2026-12-22 to 2026-12-23.
            PreferredSource = "169.254.1.9";
          }
        ];
      };

      "30-vm-191-67" = {
        matchConfig.Name = "vm_191_67";
        networkConfig = {
          LLDP = true;
          EmitLLDP = true;
        };
        addresses = [
          { Address = "169.254.1.13/32"; }
          { Address = "fe80::202:1/64"; }
        ];
        routes = [
          {
            Destination = "191.96.88.67/32";
            Gateway = "191.96.88.67";
            GatewayOnLink = true;
            PreferredSource = "169.254.1.13";
          }
          {
            Destination = "2a0c:b641:891:202::/64";
            Gateway = "fe80::202:2";
          }
        ];
      };

      "30-vm-191-68" = {
        matchConfig.Name = "vm_191_68";
        networkConfig = {
          LLDP = true;
          EmitLLDP = true;
        };
        addresses = [
          { Address = "169.254.1.17/32"; }
          { Address = "fe80::203:1/64"; }
        ];
        routes = [
          {
            Destination = "191.96.88.68/32";
            Gateway = "191.96.88.68";
            GatewayOnLink = true;
            PreferredSource = "169.254.1.17";
          }
          {
            Destination = "2a0c:b641:891:203::/64";
            Gateway = "fe80::203:2";
          }
        ];
      };

      "30-vm-191-69" = {
        matchConfig.Name = "vm_191_69";
        networkConfig = {
          LLDP = true;
          EmitLLDP = true;
        };
        addresses = [
          { Address = "169.254.1.21/32"; }
          { Address = "fe80::204:1/64"; }
        ];
        routes = [
          {
            Destination = "191.96.88.69/32";
            Gateway = "191.96.88.69";
            GatewayOnLink = true;
            PreferredSource = "169.254.1.21";
          }
          {
            Destination = "2a0c:b641:891:204::/64";
            Gateway = "fe80::204:2";
          }
        ];
      };

      "30-vm-191-70" = {
        matchConfig.Name = "vm_191_70";
        networkConfig = {
          LLDP = true;
          EmitLLDP = true;
        };
        addresses = [
          { Address = "169.254.1.25/32"; }
          { Address = "fe80::205:1/64"; }
        ];
        routes = [
          {
            Destination = "191.96.88.70/32";
            Gateway = "191.96.88.70";
            GatewayOnLink = true;
            PreferredSource = "169.254.1.25";
          }
          {
            Destination = "2a0c:b641:891:205::/64";
            Gateway = "fe80::205:2";
          }
        ];
      };

      "30-opnsense-wan" = {
        matchConfig.Name = "opnsense_wan";
        networkConfig = {
          LLDP = true;
          EmitLLDP = true;
        };
        addresses = [
          { Address = "169.254.1.1/30"; }
          { Address = "fe80::200:1/64"; }
        ];
        routes = [
          {
            Gateway = "169.254.1.2";
            Destination = "191.96.88.64/26";
          }
          {
            Gateway = "fe80::200:2";
            Destination = "2a0c:b641:891::/48";
          }
        ];
      };
    };

    vlans = {
      "peer-fr-mlh1" = {
        name = "peer_fr_mlh1";
        id = 110;
      };
      "opnsense-wan" = {
        name = "opnsense_wan";
        id = 200;
      };
      "vm-191-126" = {
        name = "vm_191_126";
        id = 201;
      };
      "vm-191-67" = {
        name = "vm_191_67";
        id = 202;
      };
      "vm-191-68" = {
        name = "vm_191_68";
        id = 203;
      };
      "vm-191-69" = {
        name = "vm_191_69";
        id = 204;
      };
      "vm-191-70" = {
        name = "vm_191_70";
        id = 205;
      };
    };
  };

  # OPNsense gets every address of our blocks that has no route of its own here, and sends
  # the unused ones back: each packet went around until its TTL ran out.
  networking.nftables.tables.no-loop = {
    family = "inet";
    content = ''
      chain forward {
        type filter hook forward priority filter; policy accept;
        iifname "opnsense_wan" oifname "opnsense_wan" counter drop
        # The management card (ens18) is for this machine only.
        iifname "ens18" counter drop
        oifname "ens18" counter drop
      }
    '';
  };

  tiu.bird = {
    enable = true;
    profile = "customer-router";
    customerRouter = {
      routerId = "191.96.88.64";
      myAs = 4284758580;
      upstreamAs = 208674;
      myIPv4 = "191.96.88.64";
      myIPv6 = "2a0c:b641:891:ffff::1";
      ipv4Nets = [ "191.96.88.64/26+" ];
      ipv6Nets = [ "2a0c:b641:891::/48+" ];
      ipv4Aggregate = "191.96.88.64/26";
      ipv6Aggregate = "2a0c:b641:891::/48";
      imperativeRtbh.enable = true;
      bfd = {
        enable = true;
        interface = "peer_fr_mlh1";
      };
      upstream = {
        local = "fe80::110:2%peer_fr_mlh1";
        neighbor = "fe80::110:1%peer_fr_mlh1";
      };
    };
  };
}
