{ config, lib, ... }:
let
  cfg = config.tiu.bird;

  section = title: ''
    ############################
    # ${title}
    ############################

  '';

  optionalLine = cond: line: lib.optionalString cond "    ${line}\n";
  optionalProtocolLine = cond: line: lib.optionalString cond "    ${line}\n";

  familyName = family: if family == "ipv4" then "ipv4" else "ipv6";
  defaultRoute = family: if family == "ipv4" then "0.0.0.0/0" else "::/0";
  upstreamImportLine = family: "import filter filter_from_upstream_${family};";

  commonBgpOptions =
    peer:
    let
      gracefulRestart = peer.gracefulRestart or false;
      multihop = peer.multihop or false;
    in
    ''
      strict bind on;
      free bind on;
      passive off;
      enable extended messages on;
    ''
    + optionalProtocolLine gracefulRestart "graceful restart on;"
    + optionalProtocolLine multihop "multihop;"
    + optionalProtocolLine (!multihop) "direct;";

  simpleFamilyBlock =
    peer:
    let
      family = familyName peer.family;
      addPaths = peer ? addPathsTx && peer.addPathsTx;
      importLine = peer.importLine or (upstreamImportLine family);
      exportLine = peer.exportLine or "export filter filter_to_upstream;";
      keepFiltered = importLine != "import none;";
    in
    ''
        ${family} {
    ${lib.optionalString addPaths "        add paths tx;\n"}        ${importLine}
            ${exportLine}
    ${lib.optionalString keepFiltered "        import keep filtered;\n"}    };
    '';

  externalPeerBlock =
    peer:
    let
      external = peer.external or false;
    in
    ''
      protocol bgp ${peer.protocolName} {
          local ${peer.local} as MY_AS;
          neighbor ${peer.neighbor} ${lib.optionalString external "external "}as ${toString peer.remoteAs};

    ${commonBgpOptions peer}
    ${simpleFamilyBlock peer}}
    '';

  iBgpPeerBlock =
    peer:
    ''
      protocol bgp ${peer.protocolName} {
          local MY_IPV6 as MY_AS;
          neighbor ${peer.neighbor} as MY_AS;
          enable extended messages on;
          graceful restart on;

          strict bind on;
          free bind on;
          passive off;

          ipv4 {
              import where source = RTS_BGP && is_valid_network() && !is_my_backbone_net();
              export where source = RTS_BGP && is_valid_network() && !is_my_backbone_net();
              import keep filtered;
              next hop self;
              extended next hop on;
          };

          ipv6 {
              import where source = RTS_BGP && is_valid_network() && !is_my_backbone_net();
              export where source = RTS_BGP && is_valid_network() && !is_my_backbone_net();
              import keep filtered;
              next hop self;
          };
      }
    '';

  locixFilters = ''
    # LocIX IPv6 IMPORT filter
    # - Accept normal routes
    # - Accept /128 only if blackhole
    filter locix_v6_import {
        if net = ::/0 then reject;

        # Blackhole routes
        if bgp_large_community ~ [ LOCIX_BH ] then {
          dest = RTD_BLACKHOLE;
          accept;
        }

        accept;
    }

    # LocIX IPv6 EXPORT filter
    # - Export static own prefixes
    # - Export BGP-learned own prefixes up to /48
    # - Export /128 blackholes
    # - Preserve all LocIX communities
    filter locix_v6_export {
        # Blackhole announcements
        if source = RTS_STATIC && net.len >= 64 && net ~ [ 2a0c:b641:890:bad::/64 ] then {
            bgp_large_community.add(LOCIX_BH);
            accept;
        }

        # Normal announcements
        if source = RTS_STATIC && net ~ MY_IPV6_NETSET then accept;
        if is_upstream_ipv6_bgp_net() then accept;

        reject;
    }

    # LocIX IPv4 IMPORT filter
    # - Accept normal routes
    # - Accept /32 only if blackhole
    filter locix_v4_import {
        if net = 0.0.0.0/0 then reject;

        # Blackhole routes
        if bgp_large_community ~ [ LOCIX_BH ] then {
          dest = RTD_BLACKHOLE;
          accept;
        }

        accept;
    }

    # LocIX IPv4 EXPORT filter
    # - Preserve all LocIX communities
    filter locix_v4_export {
        # Blackhole announcements
        # if source = RTS_STATIC && net.len >= 64 && net ~ [ 2a0c:b641:890:bad::/64 ] then {
        #     bgp_large_community.add(LOCIX_BH);
        #     accept;
        # }

        if net ~ MY_IPV4_NETSET then accept;

        reject;
    }
  '';

  locixTemplate =
    family:
    locix:
    let
      local = if family == "ipv4" then locix.localIPv4 else locix.localIPv6;
      filterPrefix = if family == "ipv4" then "v4" else "v6";
    in
    ''
      template bgp locix_rs_${filterPrefix} {
          local ${local} as MY_AS;
          neighbor as LOCIX_AS;

          strict bind on;
          free bind on;
          passive off;
          enable extended messages on;
          direct;

          ${family} {
              import filter locix_${filterPrefix}_import;
              export filter locix_${filterPrefix}_export;
              import keep filtered;
          };
      }
    '';

  locixPeerBlock =
    family: peer:
    let
      template = if family == "ipv4" then "locix_rs_v4" else "locix_rs_v6";
    in
    ''
      protocol bgp ${peer.protocolName} from ${template} {
          neighbor ${peer.neighbor}${lib.optionalString (peer ? remoteAs) " as ${toString peer.remoteAs}"};
      }
    '';

  clientTemplate = ''
    template bgp client_ebgp {
        local as MY_AS;

        direct;

        strict bind on;
        free bind on;
        passive off;
    }
  '';

  clientNetsetDefines =
    client:
    ''
      define ${client.asName} = ${toString client.asNumber};
    ''
    + lib.optionalString (client ? netsV4) "define ${client.netsV4.name} = [ ${lib.concatStringsSep ", " client.netsV4.prefixes} ];\n"
    + lib.optionalString (client ? netsV6) "define ${client.netsV6.name} = [ ${lib.concatStringsSep ", " client.netsV6.prefixes} ];\n";

  clientFamilyBlock =
    family:
    familyCfg:
    let
      familyExtendedNextHop = familyCfg.extendedNextHop or false;
      rejectTooLong = lib.optionalString (familyCfg ? maxPrefixLength) ''
            if net.len > ${toString familyCfg.maxPrefixLength} then reject;
      '';
      extendedNextHop = family == "ipv4" && familyExtendedNextHop;
    in
    ''
          ${family} {
              import limit ${toString familyCfg.importLimit};
              import filter {
    ${rejectTooLong}            if net ~ ${familyCfg.netset} then accept;
                  reject;
              };
              export filter { if net = ${defaultRoute family} then accept; reject; };
              import keep filtered;
              next hop self;
    ${lib.optionalString extendedNextHop "          extended next hop on;\n"}      };
    '';

  clientSessionBlock =
    client: session:
    ''
      protocol bgp ${session.protocolName} from client_ebgp {
          local ${session.local} as MY_AS;
          neighbor ${session.neighbor} as ${client.asName};

          enable extended messages on;

          direct;

          strict bind on;
          free bind on;
          passive off;

    ${lib.concatMapStrings (family: clientFamilyBlock family.family family) session.families}}
    '';

  clientBlocks =
    clients:
    lib.concatMapStringsSep "\n" (
      client:
      clientNetsetDefines client
      + "\n"
      + lib.concatMapStringsSep "\n" (session: clientSessionBlock client session) client.sessions
    ) clients;

  backboneConfig =
    b:
    section "Logging & Global Settings"
    + ''
      log syslog all;
      timeformat protocol iso long;

      router id ${b.routerId};

    ''
    + section "Constants"
    + ''
      define MY_AS = ${toString b.myAs};
    ''
    + lib.optionalString b.includeLocixFilters ''

      define LOCIX_AS = 202409;

      define LOCIX_BH = (202409, 666, 666);
    ''
    + ''

      define MY_IPV6 = ${b.myIPv6};

      define MY_IPV4 = ${b.myIPv4};

      define MY_IPV6_NET = 2a0c:b641:890::/44;

      define MY_IPV6_NET_48 = 2a0c:b641:890::/48;

      define MY_IPV4_NET = 191.96.88.0/24;

      define MY_IPV6_NETSET = [ 2a0c:b641:890::/44+ ];

      define MY_IPV4_NETSET = [ 191.96.88.0/24+ ];

      define MY_IPV6_BACKBONE_NETSET = [ 2a0c:b641:890:ffff::/64+ ];

      define MY_IPV4_BACKBONE_NETSET = [ 191.96.88.1/32, 191.96.88.2/32, 191.96.88.3/32 ];

    ''
    + section "Device Protocol"
    + ''
      protocol device {
          scan time 10;
      }

    ''
    + section "Kernel"
    + ''
      protocol kernel krnv6 {
          scan time ${toString b.kernelScanTime};
    ${optionalLine b.kernelPersistLearn "persist;"}${optionalLine b.kernelPersistLearn "learn;"}
          ipv6 {
              import none;

              export filter {
                  if source = RTS_STATIC && net ~ MY_IPV6_NETSET then accept;
                  if source = RTS_STATIC then reject;
                  krt_prefsrc = MY_IPV6;
                  accept;
              };
          };
          netlink rx buffer 16777216;
      }

      protocol kernel krnv4 {
          scan time ${toString b.kernelScanTime};
    ${optionalLine b.kernelPersistLearn "persist;"}${optionalLine b.kernelPersistLearn "learn;"}
          ipv4 {
              import none;

              export filter {
                  if source = RTS_STATIC && net ~ MY_IPV4_NETSET then accept;
                  if source = RTS_STATIC then reject;
                  krt_prefsrc = MY_IPV4;
                  accept;
              };
          };
          netlink rx buffer 16777216;
      }

    ''
    + section "Static Routes"
    + ''
      # Main aggregate announcement
      protocol static announce_ipv6 {
          ipv6;
          route MY_IPV6_NET ${b.staticRouteAction};
          route MY_IPV6_NET_48 ${b.staticRouteAction};
      }

      protocol static announce_ipv4 {
          ipv4;
          route MY_IPV4_NET ${b.staticRouteAction};
      }
    ''
    + lib.optionalString b.defaultBlackholeRoutes ''

      protocol static default_route_ipv4 {
          ipv4;
          route 0.0.0.0/0 blackhole;
      }

      protocol static default_route_ipv6 {
          ipv6;
          route ::/0 blackhole;
      }
    ''
    + ''

      #protocol bfd {}

    ''
    + section "Functions"
    + ''
      function is_my_net() -> bool {
          return (net ~ MY_IPV6_NETSET || net ~ MY_IPV4_NETSET);
      }

      function is_upstream_ipv6_bgp_net() -> bool {
          return (net ~ MY_IPV6_NETSET && net.len <= 48 && source = RTS_BGP);
      }

      function is_my_backbone_net() -> bool {
          return (net ~ MY_IPV6_BACKBONE_NETSET || net ~ MY_IPV4_BACKBONE_NETSET);
      }

      function is_valid_network() -> bool {
        # FIXME: TODO
          return true;
        }

    ''
    + section "Filters"
    + ''
      # Announce own static prefixes and BGP-learned IPv6 prefixes up to /48 upstream
      filter filter_to_upstream {
          if (is_my_net() && source ~ [RTS_STATIC]) then accept;
          if is_upstream_ipv6_bgp_net() then accept;
          reject;
      }

      # Never install defaults learned from transit/private upstream sessions.
      filter filter_from_upstream_ipv4 {
          if net = 0.0.0.0/0 then reject;
          accept;
      }

      filter filter_from_upstream_ipv6 {
          if net = ::/0 then reject;
          accept;
      }

    ''
    + lib.optionalString b.includeLocixFilters (locixFilters + "\n")
    + section "Other routers of the network"
    + ''
      protocol direct {
          ipv4;
          ipv6;
          interface "${b.directInterface}";
      }

      protocol babel {
    ''
    + lib.concatMapStrings (iface: ''
          interface "${iface}" {
              type tunnel;
              limit 4;
          };
    '') b.babelInterfaces
    + ''

          ipv4 {
              import where is_my_backbone_net();
              export where (source = RTS_DEVICE || source = RTS_BABEL) && is_my_backbone_net();
              import keep filtered;
          };

          ipv6 {
              import where is_my_backbone_net();
              export where (source = RTS_DEVICE || source = RTS_BABEL) && is_my_backbone_net();
              import keep filtered;
          };
      }

    ''
    + lib.concatMapStringsSep "\n" iBgpPeerBlock b.iBgpPeers
    + lib.optionalString (b.externalPeers != [ ] || b.routeCollectors != [ ] || b.locix.ipv4Peers != [ ] || b.locix.ipv6Peers != [ ])
      (
        "\n"
        + section "Upstream / Private Peers"
        + lib.concatMapStringsSep "\n" externalPeerBlock b.externalPeers
        + lib.optionalString (b.routeCollectors != [ ]) ("\n" + section "Route Collector" + lib.concatMapStringsSep "\n" externalPeerBlock b.routeCollectors)
        + lib.optionalString (b.locix.ipv6Peers != [ ])
          (
            "\n"
            + section "LocIX Route Servers (IPv6)"
            + locixTemplate "ipv6" b.locix
            + "\n"
            + lib.concatMapStringsSep "\n" (locixPeerBlock "ipv6") b.locix.ipv6Peers
          )
        + lib.optionalString (b.locix.ipv4Peers != [ ])
          (
            "\n"
            + section "LocIX Route Servers (IPv4)"
            + locixTemplate "ipv4" b.locix
            + "\n"
            + lib.concatMapStringsSep "\n" (locixPeerBlock "ipv4") b.locix.ipv4Peers
          )
      )
    + lib.optionalString (b.clients != [ ])
      (
        "\n"
        + section "eBGP: Private AS Customers"
        + clientTemplate
        + "\n"
        + clientBlocks b.clients
      );

  customerRouterConfig =
    c:
    section "Logging & Global Settings"
    + ''
      log syslog all;
      timeformat protocol iso long;

      router id ${c.routerId};

    ''
    + section "Constants"
    + ''
      define MY_AS = ${toString c.myAs};
      define FR_MLH1_AS = ${toString c.upstreamAs};

      define MY_IPV4 = ${c.myIPv4};
      define MY_IPV6 = ${c.myIPv6};

      define MY_IPV4_NETS = [ ${lib.concatStringsSep ", " c.ipv4Nets} ];
      define MY_IPV6_NETS = [ ${lib.concatStringsSep ", " c.ipv6Nets} ];

    ''
    + section "Device Protocol"
    + ''
      protocol device {
          scan time 10;
      }

    ''
    + section "Kernel"
    + ''
      protocol kernel krnv4 {
          scan time 200;
          persist;

          ipv4 {
              import none;
              export filter {
                  krt_prefsrc = MY_IPV4;
                  if net = 0.0.0.0/0 then accept;
                  reject;
              };
          };
          netlink rx buffer 16777216;
      }

      protocol kernel krnv6 {
          scan time 200;
          persist;

          ipv6 {
              import none;
              export filter {
                  krt_prefsrc = MY_IPV6;
                  if net = ::/0 then accept;
                  reject;
              };
          };
          netlink rx buffer 16777216;
      }

    ''
    + section "Static Routes"
    + ''
      protocol static announce_ipv4 {
          ipv4;
          route ${c.ipv4Aggregate} unreachable;
      }

      protocol static announce_ipv6 {
          ipv6;
          route ${c.ipv6Aggregate} unreachable;
      }

    ''
    + section "eBGP: Upstream fr-mlh1"
    + ''
      protocol bgp UPSTREAM_FR_MLH1 {
          local ${c.upstream.local} as MY_AS;
          neighbor ${c.upstream.neighbor} as FR_MLH1_AS;

          enable extended messages on;
          graceful restart on;
          direct;

          strict bind on;
          free bind on;
          passive off;

          ipv4 {
              import filter { if net = 0.0.0.0/0 then accept; reject; };
              export filter { if net ~ MY_IPV4_NETS && source = RTS_STATIC then accept; reject; };
              import keep filtered;
              next hop self;
              extended next hop on;
          };

          ipv6 {
              import filter { if net = ::/0 then accept; reject; };
              export filter { if net ~ MY_IPV6_NETS && source = RTS_STATIC then accept; reject; };
              import keep filtered;
              next hop self;
          };
      }
    '';
in
{
  options.tiu.bird = {
    enable = lib.mkEnableOption "generated BIRD configuration";

    profile = lib.mkOption {
      type = lib.types.enum [
        "backbone"
        "customer-router"
      ];
      description = "Generated BIRD router profile.";
    };

    backbone = lib.mkOption {
      type = lib.types.attrs;
      default = { };
      description = "Structured AS208674 backbone router data.";
    };

    customerRouter = lib.mkOption {
      type = lib.types.attrs;
      default = { };
      description = "Structured downstream customer router data.";
    };
  };

  config = lib.mkIf cfg.enable {
    services.bird = {
      enable = true;
      autoReload = true;
      checkConfig = true;
      config =
        if cfg.profile == "backbone" then
          backboneConfig cfg.backbone
        else
          customerRouterConfig cfg.customerRouter;
    };
  };
}
