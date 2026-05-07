{ config, lib, ... }:
let
  cfg = config.tiu.networkFabric;

  optionalAttr = cond: name: value: lib.optionalAttrs cond { ${name} = value; };

  addressAttrs = addresses: map (address: { Address = address; }) addresses;

  disableIPv4ReversePathFilter = networks:
    lib.mapAttrs (_: network:
      network
      // {
        networkConfig = (network.networkConfig or { }) // {
          IPv4ReversePathFilter = "no";
        };
      }
    ) networks;

  generatedInterfaceNetworks =
    lib.mapAttrs' (
      name: _:
      lib.nameValuePair "40-${name}" {
        networkConfig.IPv4ReversePathFilter = "no";
      }
    ) config.networking.interfaces;

  generatedDummyNetworks =
    lib.mapAttrs' (
      name: dummy:
      lib.nameValuePair (if dummy.networkName == null then "30-${name}" else dummy.networkName) {
        matchConfig.Name = dummy.name;
        addresses = addressAttrs dummy.addresses;
      }
    ) cfg.dummyInterfaces;

  generatedDummyNetdevs =
    lib.mapAttrs' (
      name: dummy:
      lib.nameValuePair (if dummy.netdevName == null then "30-${name}" else dummy.netdevName) {
        netdevConfig =
          {
            Kind = "dummy";
            Name = dummy.name;
          }
          // lib.optionalAttrs (dummy.description != null) {
            Description = dummy.description;
          };
      }
    ) cfg.dummyInterfaces;

  generatedVlanNetdevs =
    lib.mapAttrs' (
      name: vlan:
      lib.nameValuePair (if vlan.netdevName == null then "30-${name}" else vlan.netdevName) {
        netdevConfig = {
          Kind = "vlan";
          Name = vlan.name;
        };
        vlanConfig.Id = vlan.id;
      }
    ) cfg.vlans;

  generatedTunnelNetworks = lib.listToAttrs (
    lib.concatLists (
      lib.mapAttrsToList (
        name: tunnel:
        [
          (lib.nameValuePair (if tunnel.gre.networkName == null then "30-gre-${name}" else tunnel.gre.networkName) {
            matchConfig.Name = tunnel.gre.name;
            addresses = addressAttrs tunnel.gre.addresses;
            linkConfig =
              {
                MTUBytes = tunnel.gre.mtuBytes;
              }
              // lib.optionalAttrs tunnel.gre.multicast {
                Multicast = "yes";
              };
          })
          (lib.nameValuePair (if tunnel.ip6tnl.networkName == null then "30-ip6tnl-${name}" else tunnel.ip6tnl.networkName) {
            matchConfig.Name = tunnel.ip6tnl.name;
            addresses = addressAttrs tunnel.ip6tnl.addresses;
            linkConfig.MTUBytes = tunnel.ip6tnl.mtuBytes;
            networkConfig.Tunnel = [
              tunnel.gre.name
            ];
          })
        ]
      ) cfg.tunnels
    )
  );

  generatedTunnelNetdevs = lib.listToAttrs (
    lib.concatLists (
      lib.mapAttrsToList (
        name: tunnel:
        [
          (lib.nameValuePair (if tunnel.gre.netdevName == null then "30-gre-${name}" else tunnel.gre.netdevName) {
            netdevConfig = {
              Kind = "gre";
              Name = tunnel.gre.name;
              Description = tunnel.gre.description;
            };
            tunnelConfig = {
              Local = tunnel.gre.local;
              Remote = tunnel.gre.remote;
              DiscoverPathMTU = false;
              IgnoreDontFragment = true;
            };
          })
          (lib.nameValuePair (if tunnel.ip6tnl.netdevName == null then "30-ip6tnl-${name}" else tunnel.ip6tnl.netdevName) {
            netdevConfig = {
              Kind = "ip6tnl";
              Name = tunnel.ip6tnl.name;
              Description = tunnel.ip6tnl.description;
            };
            tunnelConfig = {
              Mode = "ipip6";
              Local = tunnel.ip6tnl.local;
              Remote = tunnel.ip6tnl.remote;
              FooOverUDP = true;
              FOUDestinationPort = tunnel.ip6tnl.fouDestinationPort;
            };
          })
        ]
      ) cfg.tunnels
    )
  );

  tunnelUdpPorts = lib.mapAttrsToList (_: tunnel: tunnel.ip6tnl.fouDestinationPort) cfg.tunnels;
  firewallUdpPorts =
    lib.unique (
      cfg.firewall.extraUDPPorts
      ++ lib.optionals cfg.firewall.enableBfd cfg.firewall.bfdPorts
      ++ lib.optionals cfg.firewall.enableBabel [
        6696
      ]
      ++ tunnelUdpPorts
    );

  mssClampInterfaces =
    cfg.mssClamp.extraInterfaces ++ lib.mapAttrsToList (_: tunnel: tunnel.gre.name) cfg.tunnels;
  grePayloadMtu =
    cfg.mssClamp.outerMtuBytes
    - cfg.mssClamp.ipv6HeaderBytes
    - cfg.mssClamp.udpHeaderBytes
    - cfg.mssClamp.ipv4HeaderBytes
    - cfg.mssClamp.greHeaderBytes;
  ipv4Mss = grePayloadMtu - cfg.mssClamp.ipv4HeaderBytes - cfg.mssClamp.tcpHeaderBytes;
  ipv6Mss = grePayloadMtu - cfg.mssClamp.ipv6HeaderBytes - cfg.mssClamp.tcpHeaderBytes;
  mssClampRules = lib.concatMapStringsSep "\n" (
    dev:
    let
      nftDev = builtins.toJSON dev;
    in
    ''
      iifname ${nftDev} meta nfproto ipv4 meta l4proto tcp tcp flags & syn == syn tcp option maxseg size gt ${toString ipv4Mss} tcp option maxseg size set ${toString ipv4Mss}
      oifname ${nftDev} meta nfproto ipv4 meta l4proto tcp tcp flags & syn == syn tcp option maxseg size gt ${toString ipv4Mss} tcp option maxseg size set ${toString ipv4Mss}
      iifname ${nftDev} meta nfproto ipv6 meta l4proto tcp tcp flags & syn == syn tcp option maxseg size gt ${toString ipv6Mss} tcp option maxseg size set ${toString ipv6Mss}
      oifname ${nftDev} meta nfproto ipv6 meta l4proto tcp tcp flags & syn == syn tcp option maxseg size gt ${toString ipv6Mss} tcp option maxseg size set ${toString ipv6Mss}
    ''
  ) mssClampInterfaces;
in
{
  options.tiu.networkFabric = {
    enable = lib.mkEnableOption "shared network fabric generation";

    interfaces = lib.mkOption {
      type = lib.types.attrs;
      default = { };
      description = "Host-specific networking.interfaces entries.";
    };

    forceInterfaces = lib.mkOption {
      type = lib.types.bool;
      default = false;
      description = "Force networking.interfaces to exactly the configured attrset.";
    };

    networks = lib.mkOption {
      type = lib.types.attrsOf lib.types.attrs;
      default = { };
      description = "Additional raw systemd.network.networks entries.";
    };

    netdevs = lib.mkOption {
      type = lib.types.attrsOf lib.types.attrs;
      default = { };
      description = "Additional raw systemd.network.netdevs entries.";
    };

    dummyInterfaces = lib.mkOption {
      type = lib.types.attrsOf (
        lib.types.submodule {
          options = {
            name = lib.mkOption { type = lib.types.str; };
            networkName = lib.mkOption {
              type = lib.types.nullOr lib.types.str;
              default = null;
            };
            netdevName = lib.mkOption {
              type = lib.types.nullOr lib.types.str;
              default = null;
            };
            description = lib.mkOption {
              type = lib.types.nullOr lib.types.str;
              default = null;
            };
            addresses = lib.mkOption {
              type = lib.types.listOf lib.types.str;
              default = [ ];
            };
          };
        }
      );
      default = { };
      description = "Dummy interfaces generated as both netdev and network units.";
    };

    vlans = lib.mkOption {
      type = lib.types.attrsOf (
        lib.types.submodule {
          options = {
            name = lib.mkOption { type = lib.types.str; };
            id = lib.mkOption { type = lib.types.int; };
            netdevName = lib.mkOption {
              type = lib.types.nullOr lib.types.str;
              default = null;
            };
          };
        }
      );
      default = { };
      description = "VLAN netdevs generated from host data.";
    };

    tunnels = lib.mkOption {
      type = lib.types.attrsOf (
        lib.types.submodule {
          options = {
            gre = lib.mkOption {
              type = lib.types.submodule {
                options = {
                  name = lib.mkOption { type = lib.types.str; };
                  networkName = lib.mkOption {
                    type = lib.types.nullOr lib.types.str;
                    default = null;
                  };
                  netdevName = lib.mkOption {
                    type = lib.types.nullOr lib.types.str;
                    default = null;
                  };
                  description = lib.mkOption {
                    type = lib.types.str;
                    default = "Interface for IGP";
                  };
                  local = lib.mkOption { type = lib.types.str; };
                  remote = lib.mkOption { type = lib.types.str; };
                  addresses = lib.mkOption { type = lib.types.listOf lib.types.str; };
                  mtuBytes = lib.mkOption {
                    type = lib.types.int;
                    default = 1500;
                  };
                  multicast = lib.mkOption {
                    type = lib.types.bool;
                    default = true;
                  };
                };
              };
            };

            ip6tnl = lib.mkOption {
              type = lib.types.submodule {
                options = {
                  name = lib.mkOption { type = lib.types.str; };
                  networkName = lib.mkOption {
                    type = lib.types.nullOr lib.types.str;
                    default = null;
                  };
                  netdevName = lib.mkOption {
                    type = lib.types.nullOr lib.types.str;
                    default = null;
                  };
                  description = lib.mkOption {
                    type = lib.types.str;
                    default = "Outer IPv4 tunnel for GRE";
                  };
                  local = lib.mkOption { type = lib.types.str; };
                  remote = lib.mkOption { type = lib.types.str; };
                  addresses = lib.mkOption { type = lib.types.listOf lib.types.str; };
                  fouDestinationPort = lib.mkOption { type = lib.types.port; };
                  mtuBytes = lib.mkOption {
                    type = lib.types.int;
                    default = 1452;
                  };
                };
              };
            };
          };
        }
      );
      default = { };
      description = "GRE-over-ip6tnl tunnel endpoints.";
    };

    firewall = {
      enableBfd = lib.mkOption {
        type = lib.types.bool;
        default = true;
      };
      bfdPorts = lib.mkOption {
        type = lib.types.listOf lib.types.port;
        default = [ 4784 ];
      };
      enableBabel = lib.mkOption {
        type = lib.types.bool;
        default = true;
      };
      extraUDPPorts = lib.mkOption {
        type = lib.types.listOf lib.types.port;
        default = [ ];
      };
    };

    forwarding = {
      enable = lib.mkOption {
        type = lib.types.bool;
        default = true;
      };
      manageForeignNextHops = lib.mkOption {
        type = lib.types.nullOr lib.types.bool;
        default = null;
      };
    };

    mssClamp = {
      enable = lib.mkOption {
        type = lib.types.bool;
        default = true;
      };
      extraInterfaces = lib.mkOption {
        type = lib.types.listOf lib.types.str;
        default = [ ];
      };
      outerMtuBytes = lib.mkOption {
        type = lib.types.int;
        default = 1500;
      };
      ipv6HeaderBytes = lib.mkOption {
        type = lib.types.int;
        default = 40;
      };
      udpHeaderBytes = lib.mkOption {
        type = lib.types.int;
        default = 8;
      };
      ipv4HeaderBytes = lib.mkOption {
        type = lib.types.int;
        default = 20;
      };
      greHeaderBytes = lib.mkOption {
        type = lib.types.int;
        default = 4;
      };
      tcpHeaderBytes = lib.mkOption {
        type = lib.types.int;
        default = 20;
      };
    };
  };

  config = lib.mkIf cfg.enable {
    networking = {
      interfaces = if cfg.forceInterfaces then lib.mkForce cfg.interfaces else cfg.interfaces;
      firewall.allowedUDPPorts = firewallUdpPorts;
      nftables.tables."mss-clamp" = lib.mkIf (cfg.mssClamp.enable && mssClampInterfaces != [ ]) {
        family = "inet";
        content = ''
          chain forward {
            type filter hook forward priority mangle; policy accept;

          ${mssClampRules}
          }
        '';
      };
    };

    systemd.network = {
      networks = lib.mkMerge [
        (disableIPv4ReversePathFilter (
          generatedDummyNetworks // generatedTunnelNetworks // cfg.networks
        ))
        generatedInterfaceNetworks
      ];
      netdevs = generatedDummyNetdevs // generatedVlanNetdevs // generatedTunnelNetdevs // cfg.netdevs;
      config = lib.mkIf cfg.forwarding.enable {
        networkConfig =
          {
            IPv6Forwarding = true;
            IPv4Forwarding = true;
            ManageForeignRoutes = false;
            ManageForeignRoutingPolicyRules = false;
          }
          // lib.optionalAttrs (cfg.forwarding.manageForeignNextHops != null) {
            ManageForeignNextHops = cfg.forwarding.manageForeignNextHops;
          };
      };
    };
  };
}
