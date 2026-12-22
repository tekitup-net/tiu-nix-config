{
  config,
  lib,
  pkgs,
  ...
}:
let
  cfg = config.tiu.networkFabric;

  optionalAttr =
    cond: name: value:
    lib.optionalAttrs cond { ${name} = value; };

  addressAttrs = addresses: map (address: { Address = address; }) addresses;

  # Merged into a network's networkConfig to enslave the link to a VRF.
  vrfNetworkConfig = vrf: lib.optionalAttrs (vrf != null) { VRF = vrf; };

  disableIPv4ReversePathFilter =
    networks:
    lib.mapAttrs (
      _: network:
      network
      // {
        networkConfig = (network.networkConfig or { }) // {
          IPv4ReversePathFilter = "no";
        };
      }
    ) networks;

  acceptDegradedAsOnline =
    networks:
    lib.mapAttrs (
      _: network:
      network
      // {
        linkConfig = (network.linkConfig or { }) // {
          RequiredForOnline = (network.linkConfig or { }).RequiredForOnline or "degraded";
        };
      }
    ) networks;

  # networkd probes IPv4 link-local addresses for duplicates by default, and takes
  # them off the link for seconds while it does: each networkd restart reset the
  # clients' IPv4 BGP sessions. Their /30s have a single peer.
  skipLinkLocalProbe = lib.mapAttrs (
    _: network:
    network
    // lib.optionalAttrs (network ? addresses) {
      addresses = map (
        entry:
        lib.optionalAttrs (lib.hasPrefix "169.254." (entry.Address or "")) {
          DuplicateAddressDetection = "none";
        }
        // entry
      ) network.addresses;
    }
  );

  # Peers we cannot dial (behind a NAT): only their own packets tell us where they are.
  hasRoamingWireguardPeer = lib.any (
    netdev: lib.any (peer: !(peer ? Endpoint)) (netdev.wireguardPeers or [ ])
  ) (lib.attrValues cfg.netdevs);

  generatedInterfaceNetworks = lib.mapAttrs' (
    name: _:
    lib.nameValuePair "40-${name}" {
      networkConfig.IPv4ReversePathFilter = "no";
    }
  ) config.networking.interfaces;

  generatedVrfNetdevs = lib.mapAttrs' (
    name: vrf:
    lib.nameValuePair (if vrf.netdevName == null then "25-${name}" else vrf.netdevName) {
      netdevConfig = {
        Kind = "vrf";
        Name = vrf.name;
      }
      // lib.optionalAttrs (vrf.description != null) {
        Description = vrf.description;
      };
      vrfConfig.Table = vrf.table;
    }
  ) cfg.vrfs;

  # "<destination> dev <vrf>" routes: the packet is looked up a second time in the
  # target VRF's table. This is how the default VRF gets a default route without
  # holding any BGP-learned route itself.
  vrfLeakRoutes =
    vrf:
    map (
      leak:
      {
        Destination = leak.destination;
        Table = leak.table;
      }
      // lib.optionalAttrs (leak.metric != null) {
        Metric = leak.metric;
      }
      // lib.optionalAttrs (leak.preferredSource != null) {
        PreferredSource = leak.preferredSource;
      }
    ) (lib.filter (leak: leak.vrf == vrf.name) cfg.leakRoutes);

  generatedVrfNetworks = lib.mapAttrs' (
    name: vrf:
    lib.nameValuePair (if vrf.networkName == null then "25-${name}" else vrf.networkName) {
      matchConfig.Name = vrf.name;
      networkConfig.LinkLocalAddressing = "no";
      # A VRF device never reaches "degraded": it carries no address of its own.
      linkConfig.RequiredForOnline = "carrier";
      routes = vrfLeakRoutes vrf;
    }
  ) cfg.vrfs;

  vrfTableByName =
    name:
    let
      matching = lib.filter (vrf: vrf.name == name) (lib.attrValues cfg.vrfs);
    in
    if matching == [ ] then null else (lib.head matching).table;

  # Enslaving a link into a VRF flaps it, and the kernel does not reliably
  # recreate the IPv6 RTF_LOCAL host route for addresses that were already
  # configured when the enslavement lands. Nothing re-adds it afterwards: the
  # address survives, so traffic to the loopback matches the plain device route
  # and is forwarded into the dummy instead of being delivered locally, which
  # silently kills every session terminating on the loopback. Declare the local
  # routes so delivery never depends on how that race resolves.
  localHostRoutes =
    dummy:
    let
      table = if dummy.vrf == null then null else vrfTableByName dummy.vrf;
    in
    lib.optionals (table != null) (
      map (address: {
        Destination = address;
        Type = "local";
        Table = table;
        # The kernel's own local route sits at metric 0, but IPv6 rewrites a
        # userspace metric of 0 to 1024, which would lose to both the metric 256
        # device route and anything BIRD installs for the same prefix. Ask for
        # the lowest metric the kernel will keep so local delivery wins outright.
        Metric = 1;
      }) dummy.addresses
    );

  generatedDummyNetworks = lib.mapAttrs' (
    name: dummy:
    lib.nameValuePair (if dummy.networkName == null then "30-${name}" else dummy.networkName) {
      matchConfig.Name = dummy.name;
      addresses = addressAttrs dummy.addresses;
      # This is a logical routed loopback, not a customer-facing link. Match lo
      # so locally originated encapsulated traffic is not needlessly capped at
      # 1500 bytes before it reaches the 2876-byte GRE links.
      linkConfig.MTUBytes = dummy.mtuBytes;
      networkConfig = vrfNetworkConfig dummy.vrf;
      routes = localHostRoutes dummy;
    }
  ) cfg.dummyInterfaces;

  generatedDummyNetdevs = lib.mapAttrs' (
    name: dummy:
    lib.nameValuePair (if dummy.netdevName == null then "30-${name}" else dummy.netdevName) {
      netdevConfig = {
        Kind = "dummy";
        Name = dummy.name;
      }
      // lib.optionalAttrs (dummy.description != null) {
        Description = dummy.description;
      };
    }
  ) cfg.dummyInterfaces;

  generatedVlanNetdevs = lib.mapAttrs' (
    name: vlan:
    lib.nameValuePair (if vlan.netdevName == null then "30-${name}" else vlan.netdevName) {
      netdevConfig = {
        Kind = "vlan";
        Name = vlan.name;
      };
      vlanConfig.Id = vlan.id;
    }
  ) cfg.vlans;

  # With a 1500-byte underlay, ip6tnl has 1460 bytes after the outer IPv6
  # header. IPv4 fragments are aligned to eight-byte units, so each full
  # fragment carries 1440 bytes. Two fragments therefore reassemble a
  # 2900-byte GRE packet, leaving 2876 bytes after IPv4 and GRE headers.
  ip6tnlMtu = link: link.physicalMtuBytes - link.outerIPv6HeaderBytes;
  fragmentDataBytes = link: builtins.div (ip6tnlMtu link - link.intermediateIPv4HeaderBytes) 8 * 8;
  greMtu = link: link.maximumOuterPacketCount * fragmentDataBytes link - link.greHeaderBytes;

  generatedBackboneLinkNetworks = lib.listToAttrs (
    lib.concatLists (
      lib.mapAttrsToList (name: link: [
        (lib.nameValuePair (if link.networkName == null then "30-gre-${name}" else link.networkName) {
          matchConfig.Name = link.interfaceName;
          addresses = addressAttrs link.addresses;
          networkConfig = vrfNetworkConfig link.vrf;
          linkConfig = {
            MTUBytes = greMtu link;
          }
          // lib.optionalAttrs link.multicast {
            Multicast = "yes";
          };
        })
        (lib.nameValuePair
          (if link.transport.networkName == null then "30-ip6tnl-${name}" else link.transport.networkName)
          {
            matchConfig.Name = link.transport.interfaceName;
            addresses = addressAttrs link.transport.addresses;
            linkConfig.MTUBytes = ip6tnlMtu link;
            networkConfig = {
              Tunnel = [
                link.interfaceName
              ];
            }
            // vrfNetworkConfig link.transport.vrf;
          }
        )
      ]) cfg.backboneLinks
    )
  );

  generatedBackboneLinkNetdevs = lib.listToAttrs (
    lib.concatLists (
      lib.mapAttrsToList (name: link: [
        (lib.nameValuePair (if link.netdevName == null then "30-gre-${name}" else link.netdevName) {
          netdevConfig = {
            Kind = "gre";
            Name = link.interfaceName;
            Description = link.description;
          };
          tunnelConfig = {
            Local = link.endpoints.local;
            Remote = link.endpoints.remote;
            DiscoverPathMTU = false;
            IgnoreDontFragment = true;
          };
        })
        (lib.nameValuePair
          (if link.transport.netdevName == null then "30-ip6tnl-${name}" else link.transport.netdevName)
          {
            netdevConfig = {
              Kind = "ip6tnl";
              Name = link.transport.interfaceName;
              Description = link.transport.description;
            };
            tunnelConfig = {
              Mode = "ipip6";
              Local = link.transport.endpoints.local;
              Remote = link.transport.endpoints.remote;
              EncapsulationLimit = "none";
            };
          }
        )
      ]) cfg.backboneLinks
    )
  );

  firewallUdpPorts = lib.unique (
    cfg.firewall.extraUDPPorts
    ++ lib.optionals cfg.firewall.enableBfd cfg.firewall.bfdPorts
    ++ lib.optionals cfg.firewall.enableBabel [
      6696
    ]
  );

  mssClampInterfaces =
    cfg.mssClamp.extraInterfaces ++ lib.mapAttrsToList (_: link: link.interfaceName) cfg.backboneLinks;
  mssClampRulesFor =
    direction:
    lib.concatMapStringsSep "\n"
      (
        item:
        let
          dev = item.interfaceName;
          nftDev = builtins.toJSON dev;
          ipv4Mss = item.physicalMtuBytes - item.encapsulationOverheadBytes - 20 - 20;
          ipv6Mss = item.physicalMtuBytes - item.encapsulationOverheadBytes - 40 - 20;
        in
        ''
          ${direction} ${nftDev} meta nfproto ipv4 meta l4proto tcp tcp flags & syn == syn tcp option maxseg size gt ${toString ipv4Mss} tcp option maxseg size set ${toString ipv4Mss}
          ${direction} ${nftDev} meta nfproto ipv6 meta l4proto tcp tcp flags & syn == syn tcp option maxseg size gt ${toString ipv6Mss} tcp option maxseg size set ${toString ipv6Mss}
        ''
      )
      (
        (lib.mapAttrsToList (_: link: {
          inherit (link) interfaceName physicalMtuBytes encapsulationOverheadBytes;
        }) cfg.backboneLinks)
        ++ map (interfaceName: {
          inherit interfaceName;
          physicalMtuBytes = cfg.mssClamp.physicalMtuBytes;
          encapsulationOverheadBytes = cfg.mssClamp.encapsulationOverheadBytes;
        }) cfg.mssClamp.extraInterfaces
      );
  mssClampIngressRules = mssClampRulesFor "iifname";
  mssClampEgressRules = mssClampRulesFor "oifname";

  # Every address networkd assigns on this host, generated networks included,
  # without its prefix length: tracking 185.1.155.74/24 would track the IX LAN.
  hostAddresses = lib.unique (
    lib.concatMap (
      network:
      map (address: builtins.head (lib.splitString "/" address)) (
        (network.address or [ ])
        ++ lib.filter (address: address != null) (
          map (entry: entry.Address or null) (network.addresses or [ ])
        )
      )
    ) (lib.attrValues config.systemd.network.networks)
  );
  hostAddresses4 = lib.filter (address: !lib.hasInfix ":" address) hostAddresses;
  hostAddresses6 = lib.filter (
    address: lib.hasInfix ":" address && !lib.hasPrefix "fe80:" address
  ) hostAddresses;
  notrackAcceptRule =
    family: addresses:
    lib.optionalString (addresses != [ ]) "    ${family} daddr { ${lib.concatStringsSep ", " addresses} } accept";

  peerSourceFilterSetName =
    name: family:
    "peer_source_${lib.replaceStrings [ "-" "." ":" ] [ "_" "_" "_" ] name}_${family}_sources";
  peerSourceFilterSets = lib.concatStringsSep "\n" (
    lib.flatten (
      lib.mapAttrsToList (name: peer: [
        (lib.optionalString (peer.ipv4Sources != [ ]) ''
          set ${peerSourceFilterSetName name "ipv4"} {
            type ipv4_addr
            flags interval
            elements = { ${lib.concatStringsSep ", " peer.ipv4Sources} }
          }
        '')
        (lib.optionalString (peer.ipv6Sources != [ ]) ''
          set ${peerSourceFilterSetName name "ipv6"} {
            type ipv6_addr
            flags interval
            elements = { ${lib.concatStringsSep ", " peer.ipv6Sources} }
          }
        '')
      ]) cfg.firewall.peerSourceFilters
    )
  );
  peerSourceFilterRules = lib.concatStringsSep "\n" (
    lib.flatten (
      lib.mapAttrsToList (
        name: peer:
        let
          nftInterface = builtins.toJSON peer.interface;
          ipv4SetName = peerSourceFilterSetName name "ipv4";
          ipv6SetName = peerSourceFilterSetName name "ipv6";
        in
        [
          (
            if peer.ipv4Sources == [ ] then
              "iifname ${nftInterface} meta nfproto ipv4 drop"
            else
              "iifname ${nftInterface} meta nfproto ipv4 ip saddr != @${ipv4SetName} drop"
          )
          (
            if peer.ipv6Sources == [ ] then
              "iifname ${nftInterface} meta nfproto ipv6 drop"
            else
              "iifname ${nftInterface} meta nfproto ipv6 ip6 saddr != @${ipv6SetName} drop"
          )
        ]
      ) cfg.firewall.peerSourceFilters
    )
  );
  peerLinkLocalIsolationSetName =
    name:
    "peer_link_local_${lib.replaceStrings [ "-" "." ":" ] [ "_" "_" "_" ] name}_ipv4_destinations";
  peerLinkLocalIsolationSets = lib.concatStringsSep "\n" (
    lib.mapAttrsToList (name: peer: ''
      set ${peerLinkLocalIsolationSetName name} {
        type ipv4_addr
        flags interval
        elements = { ${lib.concatStringsSep ", " peer.ipv4AllowedDestinations} }
      }
    '') cfg.firewall.peerLinkLocalIsolation
  );
  peerLinkLocalIsolationRules = lib.concatStringsSep "\n" (
    lib.mapAttrsToList (
      name: peer:
      let
        nftInterface = builtins.toJSON peer.interface;
        ipv4SetName = peerLinkLocalIsolationSetName name;
      in
      "iifname ${nftInterface} ip daddr 169.254.0.0/16 ip daddr != @${ipv4SetName} drop"
    ) cfg.firewall.peerLinkLocalIsolation
  );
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

    vrfs = lib.mkOption {
      type = lib.types.attrsOf (
        lib.types.submodule {
          options = {
            name = lib.mkOption { type = lib.types.str; };
            table = lib.mkOption {
              type = lib.types.int;
              description = "Kernel routing table this VRF owns.";
            };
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
          };
        }
      );
      default = { };
      description = ''
        VRF devices generated as both netdev and network units. Named "25-*" so they
        exist before the "30-*" links that enslave themselves to them.
      '';
    };

    leakRoutes = lib.mkOption {
      type = lib.types.listOf (
        lib.types.submodule {
          options = {
            vrf = lib.mkOption {
              type = lib.types.str;
              description = "Name of the VRF device the lookup is handed to.";
            };
            destination = lib.mkOption { type = lib.types.str; };
            table = lib.mkOption {
              type = lib.types.str;
              default = "main";
              description = "Table the leak route itself is installed in.";
            };
            metric = lib.mkOption {
              type = lib.types.nullOr lib.types.int;
              default = null;
            };
            preferredSource = lib.mkOption {
              type = lib.types.nullOr lib.types.str;
              default = null;
              description = ''
                Source address for traffic taking this leak.

                IPv6 only. The kernel rejects a prefsrc on an IPv4 leak route with
                "Invalid prefsrc address", and networkd then retries until it marks
                the link failed -- taking the leak route with it, so the table is
                left with no IPv4 default at all. Verified that this happens whether
                the address sits on a device inside the VRF or on the VRF device
                itself, and with Scope=global; there is no working IPv4 form.
                IPv4 therefore always uses whatever inet_select_addr() picks from the
                VRF's slaves, which is the transit interface address.

                Prefer a transit address over a loopback here: a loopback is only
                reachable while its covering prefix is being announced, so sourcing
                the management plane from it defeats the point of separating it.
              '';
            };
          };
        }
      );
      default = [ ];
      description = ''
        Routes of the form "<destination> dev <vrf> table <table>", resolving the
        destination in the target VRF's table instead of the table they live in.
      '';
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
            mtuBytes = lib.mkOption {
              type = lib.types.ints.unsigned;
              default = 65536;
              description = "MTU for the logical dummy interface.";
            };
            vrf = lib.mkOption {
              type = lib.types.nullOr lib.types.str;
              default = null;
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

    backboneLinks = lib.mkOption {
      type = lib.types.attrsOf (
        lib.types.submodule {
          options = {
            physicalMtuBytes = lib.mkOption {
              type = lib.types.ints.positive;
              default = 1500;
              description = "MTU of the public IPv6 underlay.";
            };
            maximumOuterPacketCount = lib.mkOption {
              type = lib.types.ints.positive;
              default = 2;
              description = "Maximum full-sized outer IPv6 packets used for one logical packet.";
            };
            encapsulationOverheadBytes = lib.mkOption {
              type = lib.types.ints.positive;
              default = 64;
              description = "Outer IPv6, intermediate IPv4, and GRE overhead used for MSS and shaping.";
            };
            outerIPv6HeaderBytes = lib.mkOption {
              type = lib.types.ints.positive;
              default = 40;
              internal = true;
            };
            intermediateIPv4HeaderBytes = lib.mkOption {
              type = lib.types.ints.positive;
              default = 20;
              internal = true;
            };
            greHeaderBytes = lib.mkOption {
              type = lib.types.ints.positive;
              default = 4;
              internal = true;
            };
            interfaceName = lib.mkOption { type = lib.types.str; };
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
              default = "Logical backbone interface for IGP";
            };
            addresses = lib.mkOption { type = lib.types.listOf lib.types.str; };
            multicast = lib.mkOption {
              type = lib.types.bool;
              default = true;
            };
            vrf = lib.mkOption {
              type = lib.types.nullOr lib.types.str;
              default = null;
            };
            endpoints = lib.mkOption {
              type = lib.types.submodule {
                options = {
                  local = lib.mkOption { type = lib.types.str; };
                  remote = lib.mkOption { type = lib.types.str; };
                };
              };
            };
            transport = lib.mkOption {
              type = lib.types.submodule {
                options = {
                  type = lib.mkOption {
                    type = lib.types.enum [ "gre-over-ip6" ];
                    default = "gre-over-ip6";
                    description = "Current transport; later transports keep the logical link model.";
                  };
                  interfaceName = lib.mkOption { type = lib.types.str; };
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
                    default = "Fragmentable IPv4 intermediary for GRE over IPv6";
                  };
                  addresses = lib.mkOption { type = lib.types.listOf lib.types.str; };
                  endpoints = lib.mkOption {
                    type = lib.types.submodule {
                      options = {
                        local = lib.mkOption { type = lib.types.str; };
                        remote = lib.mkOption { type = lib.types.str; };
                      };
                    };
                  };
                  vrf = lib.mkOption {
                    type = lib.types.nullOr lib.types.str;
                    default = null;
                  };
                };
              };
            };
          };
        }
      );
      default = { };
      description = "Transport-neutral logical backbone links and their current GRE-over-IPv6 transport.";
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
      peerSourceFilters = lib.mkOption {
        type = lib.types.attrsOf (
          lib.types.submodule {
            options = {
              interface = lib.mkOption { type = lib.types.str; };
              ipv4Sources = lib.mkOption {
                type = lib.types.listOf lib.types.str;
                default = [ ];
                description = "Allowed IPv4 source prefixes for packets ingressing from this peer.";
              };
              ipv6Sources = lib.mkOption {
                type = lib.types.listOf lib.types.str;
                default = [ ];
                description = "Allowed IPv6 source prefixes for packets ingressing from this peer.";
              };
            };
          }
        );
        default = { };
        description = "Ingress source-prefix filters for peering interfaces.";
      };
      peerLinkLocalIsolation = lib.mkOption {
        type = lib.types.attrsOf (
          lib.types.submodule {
            options = {
              interface = lib.mkOption { type = lib.types.str; };
              ipv4AllowedDestinations = lib.mkOption {
                type = lib.types.nonEmptyListOf lib.types.str;
                description = "Allowed IPv4 link-local destination prefixes for packets ingressing from this peer.";
              };
            };
          }
        );
        default = { };
        description = "Ingress destination filters that keep IPv4 link-local peering ranges isolated per interface.";
      };
      notrackTransit = lib.mkOption {
        type = lib.types.bool;
        default = false;
        description = "Skip connection tracking for packets that are not addressed to this host.";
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
      physicalMtuBytes = lib.mkOption {
        type = lib.types.int;
        default = 1500;
      };
      encapsulationOverheadBytes = lib.mkOption {
        type = lib.types.int;
        default = 64;
      };
    };
  };

  config = lib.mkIf cfg.enable {
    networking = {
      interfaces = if cfg.forceInterfaces then lib.mkForce cfg.interfaces else cfg.interfaces;
      firewall.allowedUDPPorts = firewallUdpPorts;
      # These match on the ingress interface, so they hook prerouting rather than
      # input/forward: once a link is enslaved to a VRF, iifname in the input and
      # forward hooks reads as the VRF device, not the interface, and the rules
      # silently stop matching. prerouting runs before that swap and covers the
      # local-delivery and forwarded paths in a single chain.
      nftables.tables."peer-source-filter" = lib.mkIf (cfg.firewall.peerSourceFilters != { }) {
        family = "inet";
        content = ''
          ${peerSourceFilterSets}

          chain prerouting {
            type filter hook prerouting priority filter; policy accept;
          ${peerSourceFilterRules}
          }
        '';
      };
      nftables.tables."peer-isolation" = lib.mkIf (cfg.firewall.peerLinkLocalIsolation != { }) {
        family = "inet";
        content = ''
          ${peerLinkLocalIsolationSets}

          chain prerouting {
            type filter hook prerouting priority filter; policy accept;
          ${peerLinkLocalIsolationRules}
          }
        '';
      };
      # Nothing filters or translates forwarded traffic, so tracking it only lets
      # transit floods and scans fill the table the input chain relies on. Local
      # delivery must stay tracked, and inside a VRF neither fib form finds every
      # local address on its own: without iif the lookup misses the VRF's local
      # table, with iif it only matches addresses on the ingress link -- so the
      # loopbacks, and any address reached through another link, are listed.
      # Tunnel underlay packets only pass input as established, so they must
      # never be untracked; they arrive on the link carrying their address.
      nftables.tables."transit-notrack" = lib.mkIf cfg.firewall.notrackTransit {
        family = "inet";
        content = ''
          chain prerouting {
            type filter hook prerouting priority raw; policy accept;
            fib daddr type local accept
            fib daddr . iif type local accept
        ${notrackAcceptRule "ip" hostAddresses4}
        ${notrackAcceptRule "ip6" hostAddresses6}
            ip6 daddr { fe80::/10, ff00::/8 } accept
            ip daddr { 224.0.0.0/4, 255.255.255.255 } accept
            counter notrack
          }
        '';
      };
      nftables.tables."mss-clamp" = lib.mkIf (cfg.mssClamp.enable && mssClampInterfaces != [ ]) {
        family = "inet";
        content = ''
          # Ingress clamping hooks prerouting for the same reason as above; oifname
          # keeps working in forward, so the egress half stays where it was.
          chain prerouting {
            type filter hook prerouting priority mangle; policy accept;

          ${mssClampIngressRules}
          }

          chain forward {
            type filter hook forward priority mangle; policy accept;

          ${mssClampEgressRules}
          }
        '';
      };
    };

    # On restart networkd re-sends each tunnel's parameters after applying
    # MTUBytes, and the kernel then recomputes the ip6tnl MTU from the underlay.
    # It gives no signal once done, hence setting it repeatedly for 10 seconds.
    systemd.services.backbone-tunnel-mtu = lib.mkIf (cfg.backboneLinks != { }) {
      description = "Restore the backbone ip6tnl MTUs after networkd starts";
      wantedBy = [ "systemd-networkd.service" ];
      partOf = [ "systemd-networkd.service" ];
      after = [ "systemd-networkd.service" ];
      path = [ pkgs.iproute2 ];
      serviceConfig.Type = "exec";
      script = ''
        for _ in {1..10}; do
          sleep 1
      ''
      + lib.concatMapStrings (link: ''
        ip link set dev ${link.transport.interfaceName} mtu ${toString (ip6tnlMtu link)} || :
      '') (lib.attrValues cfg.backboneLinks)
      + ''
        done
      '';
    };

    # networkd replaces the WireGuard peers when it restarts, which forgets where a
    # roaming one is: the tunnel stayed silent for 15 s, until that peer redialled.
    systemd.services.wireguard-endpoints = lib.mkIf hasRoamingWireguardPeer {
      description = "Keep the learned WireGuard endpoints across networkd restarts";
      wantedBy = [
        "multi-user.target"
        "systemd-networkd.service"
      ];
      partOf = [ "systemd-networkd.service" ];
      after = [ "systemd-networkd.service" ];
      path = [ pkgs.wireguard-tools ];
      serviceConfig = {
        Type = "oneshot";
        RemainAfterExit = true;
        RuntimeDirectory = "wireguard-endpoints";
        RuntimeDirectoryMode = "0700";
        RuntimeDirectoryPreserve = true;
      };
      preStop = "wg show all endpoints > /run/wireguard-endpoints/saved";
      # networkd gives no signal once it has set the peers, hence the 5 seconds.
      script = ''
        [ -s /run/wireguard-endpoints/saved ] || exit 0
        for _ in {1..25}; do
          while read -r dev peer endpoint; do
            [ "$endpoint" != "(none)" ] || continue
            if wg show "$dev" endpoints | grep -qF "$peer"$'\t(none)'; then
              wg set "$dev" peer "$peer" endpoint "$endpoint" || :
            fi
          done < /run/wireguard-endpoints/saved
          sleep 0.2
        done
      '';
    };

    systemd.network = {
      networks = lib.mkMerge [
        (acceptDegradedAsOnline (
          disableIPv4ReversePathFilter (
            generatedVrfNetworks
            // generatedDummyNetworks
            // generatedBackboneLinkNetworks
            // skipLinkLocalProbe cfg.networks
          )
        ))
        (acceptDegradedAsOnline generatedInterfaceNetworks)
      ];
      netdevs =
        generatedVrfNetdevs
        // generatedDummyNetdevs
        // generatedVlanNetdevs
        // generatedBackboneLinkNetdevs
        // cfg.netdevs;
      config = lib.mkIf cfg.forwarding.enable {
        networkConfig = {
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
