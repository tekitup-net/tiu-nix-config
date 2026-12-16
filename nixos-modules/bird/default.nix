{
  config,
  lib,
  pkgs,
  ...
}:
let
  cfg = config.tiu.bird;

  section = title: ''
    ############################
    # ${title}
    ############################

  '';

  optionalProtocolLine = cond: line: lib.optionalString cond "    ${line}\n";

  # Sends a kernel protocol at a table other than main (254).
  kernelTableLine =
    b:
    lib.optionalString (
      (b.kernelTable or null) != null
    ) "    kernel table ${toString b.kernelTable};\n";

  # Restricts a protocol's sockets and interface scope to a VRF. Emitted with the
  # given indentation so it lands inside the protocol block it belongs to.
  vrfLine = indent: b: lib.optionalString ((b.vrf or null) != null) "${indent}vrf \"${b.vrf}\";\n";

  # Peers inherit the router's VRF unless they name one themselves.
  inheritVrf = b: peer: peer // { vrf = peer.vrf or (b.vrf or null); };

  familyName = family: if family == "ipv4" then "ipv4" else "ipv6";
  defaultRoute = family: if family == "ipv4" then "0.0.0.0/0" else "::/0";
  upstreamImportLine = family: "import filter filter_from_upstream_${family};";
  externalBgpPreference = 150;
  iBgpPreference = 80;
  scrubPrivateAsPath = peer: peer.scrubPrivateAsPath or true;
  scrubPrivateAsPathFilterSuffix = enabled: lib.optionalString enabled "_scrub_private_asn";
  scrubPrivateAsPathLine = ''
    if defined(bgp_path) then bgp_path.delete(PRIVATE_ASNS);
  '';

  # An export filter towards transit is identified by whether it also carries
  # RTBH routes, whether it scrubs private ASNs, and how many times it prepends
  # MY_AS (to make a session a backup for inbound traffic).
  upstreamExportVariant = peer: {
    rtbh = (peer.rtbhExport or { }).enable or false;
    scrub = scrubPrivateAsPath peer;
    prepend = peer.exportPrepend or 0;
  };

  upstreamExportFilterName =
    {
      rtbh,
      scrub,
      prepend,
    }:
    "filter_to_upstream"
    + lib.optionalString rtbh "_with_rtbh"
    + scrubPrivateAsPathFilterSuffix scrub
    + lib.optionalString (prepend > 0) "_prepend_${toString prepend}";

  # The four unprepended filters always exist; prepended ones only when a peer
  # asks for them.
  upstreamExportVariants =
    b:
    lib.unique (
      lib.cartesianProduct {
        rtbh = [
          false
          true
        ];
        scrub = [
          false
          true
        ];
        prepend = [ 0 ];
      }
      ++ map upstreamExportVariant (
        lib.filter (peer: !(peer ? exportLine) && (peer.exportPrepend or 0) > 0) b.externalPeers
      )
    );

  # Announce own static prefixes and tagged customer IPv6 prefixes up to /48 upstream
  upstreamExportFilter =
    variant@{
      rtbh,
      scrub,
      prepend,
    }:
    let
      beforeAccept =
        lib.optionalString scrub scrubPrivateAsPathLine
        + lib.concatStrings (lib.replicate prepend "bgp_path.prepend(MY_AS);\n");
    in
    ''
      filter ${upstreamExportFilterName variant} {
    ''
    + (
      if rtbh then
        ''
          if is_rtbh_allowed_net() then {
              bgp_large_community.add(RTBH_LC);
          ${beforeAccept}    accept;
          }
        ''
      else
        ''
          if is_rtbh_allowed_net() then reject;
        ''
    )
    + ''
        if !is_valid_network() then reject;
        if (is_my_net() && source ~ [RTS_STATIC]) then {
        ${beforeAccept}    accept;
        }
        if is_upstream_ipv6_bgp_net() then {
        ${beforeAccept}    accept;
        }
        reject;
      }

    '';

  commonBgpOptions =
    peer:
    let
      gracefulRestart = peer.gracefulRestart or false;
      multihop = peer.multihop or false;
    in
    vrfLine "    " peer
    + ''
      strict bind on;
      free bind on;
      passive off;
      enable extended messages on;
    ''
    + optionalProtocolLine gracefulRestart "graceful restart on;"
    + optionalProtocolLine multihop "multihop;"
    + optionalProtocolLine (!multihop) "direct;";

  simpleFamilyBlock =
    defaultPreference: peer:
    let
      family = familyName peer.family;
      addPaths = peer ? addPathsTx && peer.addPathsTx;
      nextHopSelf = if (peer ? nextHopSelf) then "next hop self ${peer.nextHopSelf};" else "";
      importLine = peer.importLine or (upstreamImportLine family);
      exportLine =
        peer.exportLine or "export filter ${upstreamExportFilterName (upstreamExportVariant peer)};";
      keepFiltered = importLine != "import none;";
      preference = peer.preference or (if keepFiltered then defaultPreference else null);
    in
    ''
          ${family} {
      ${lib.optionalString addPaths "        add paths tx;\n"}${
        lib.optionalString (preference != null) "        preference ${toString preference};\n"
      }        ${importLine}
              ${exportLine}
              ${nextHopSelf}
      ${lib.optionalString keepFiltered "        import keep filtered;\n"}    };
    '';

  externalPeerBlock =
    defaultPreference: peer:
    let
      external = peer.external or false;
    in
    ''
        protocol bgp ${peer.protocolName} {
            ${lib.optionalString (peer.disabled or false) "disabled;"}
            local ${peer.local} as MY_AS;
            neighbor ${peer.neighbor} ${lib.optionalString external "external "}as ${toString peer.remoteAs};
            ${
              # LOCAL_PREF given to routes learned here, carried to the other
              # routers over iBGP; below 100 makes the session a backup outbound.
              lib.optionalString (peer ? importLocalPref) "default bgp_local_pref ${toString peer.importLocalPref};"
            }

      ${commonBgpOptions peer}
      ${simpleFamilyBlock defaultPreference peer}}
    '';

  routeCollectorPeerBlock =
    defaultPreference: peer:
    let
      hasExportLine = peer ? exportLine;
      defaultLikeExportLine =
        hasExportLine && peer.exportLine == "export filter filter_to_route_collector;";
      scrubSuffix = scrubPrivateAsPathFilterSuffix (scrubPrivateAsPath peer);
      normalizedPeer =
        peer
        // lib.optionalAttrs (!hasExportLine || defaultLikeExportLine) {
          exportLine = "export filter filter_to_route_collector${scrubSuffix};";
        };
    in
    externalPeerBlock defaultPreference normalizedPeer;

  iBgpPeerBlock =
    defaultPreference: peer:
    let
      preference = peer.preference or defaultPreference;
      bfd = peer.bfd or true;
      importFilter =
        if peer.importDefault or false then "filter_from_ibgp_with_default" else "filter_from_ibgp";
      exportFilter =
        if peer.exportDefault or false then "filter_to_ibgp_with_default" else "filter_to_ibgp";
    in
    ''
      protocol bgp ${peer.protocolName} {
          ${lib.optionalString (peer.disabled or false) "disabled;"}
          local MY_IPV6 as MY_AS;
          neighbor ${peer.neighbor} as MY_AS;
      ${vrfLine "    " peer}    enable extended messages on;
          graceful restart on;
          multihop;
          ${lib.optionalString bfd "bfd;"}

          strict bind on;
          free bind on;
          passive off;

          ipv4 {
              preference ${toString preference};
              import filter ${importFilter};
              export filter ${exportFilter};
              import keep filtered;
              next hop self;
              extended next hop on;
          };

          ipv6 {
              preference ${toString preference};
              import filter ${importFilter};
              export filter ${exportFilter};
              import keep filtered;
              next hop self;
          };
      }
    '';

  # Default origination between backbone routers: a router with exportDefault
  # on a peer sends it an unreachable default (from ibgp_default_v4/v6), and a
  # peer with importDefault accepts one. Everything else drops defaults as bogons.
  hasIbgpDefaultExport = b: lib.any (peer: peer.exportDefault or false) b.iBgpPeers;

  # kernelDefaultOnly keeps the full table in BIRD but out of the kernel: only our
  # own space, customer routes and defaults reach the FIB. BGP routes only; babel,
  # statics and RTBH are decided above it in the kernel filter.
  kernelDefaultOnlyLine =
    b: netset:
    lib.optionalString (b.kernelDefaultOnly or false)
      "if source = RTS_BGP && net.len != 0 && !(net ~ ${netset}) && !(bgp_large_community ~ [ CUSTOMER_ROUTE_LC ]) then reject;";

  ibgpDefaultStatics = ''

    protocol static ibgp_default_v4 {
        ipv4;
        route 0.0.0.0/0 unreachable;
    }

    protocol static ibgp_default_v6 {
        ipv6;
        route ::/0 unreachable;
    }
  '';

  ibgpFilters =
    let
      fromIbgp = ''
        if has_rtbh_community() then {
            if is_my_backbone_net() then reject;
            if is_my_net() && is_rtbh_prefix_len() then {
                dest = RTD_BLACKHOLE;
                bgp_large_community.add(RTBH_LC);
                accept;
            }
            reject;
        }
        if source = RTS_BGP && is_valid_network() && !is_my_backbone_net() then accept;
        reject;
      '';
      toIbgp = ''
        if is_rtbh_allowed_net() then {
            bgp_large_community.add(RTBH_LC);
            accept;
        }
        if source = RTS_BGP && is_valid_network() && !is_my_backbone_net() then accept;
        reject;
      '';
    in
    ''
      filter filter_from_ibgp {
      ${fromIbgp}}

      filter filter_from_ibgp_with_default {
          if net.len = 0 && source = RTS_BGP then accept;
      ${fromIbgp}}

      filter filter_to_ibgp {
      ${toIbgp}}

      filter filter_to_ibgp_with_default {
          if net.len = 0 && (proto = "ibgp_default_v4" || proto = "ibgp_default_v6") then accept;
      ${toIbgp}}
    '';

  locixFilters = ''
        # LocIX IPv6 IMPORT filter
        # - Accept normal routes
        # - Accept /128 only if blackhole
        filter locix_v6_import {
            if net = ::/0 then reject;
            if !is_valid_network() then reject;

            # Blackhole routes
            if bgp_large_community ~ [ LOCIX_BH ] then {
              if net.len != 128 then reject;
              dest = RTD_BLACKHOLE;
              accept;
            }

            accept;
        }

        # LocIX IPv6 EXPORT filter
        # - Export static own prefixes
        # - Export BGP-learned customer prefixes up to /48
        # - Export accepted RTBH blackholes
        # - Preserve all LocIX communities
        filter locix_v6_export {
            # Blackhole announcements
            if is_rtbh_allowed_net() then {
                bgp_community.delete([ RTBH_COMMUNITY ]);
                bgp_large_community.delete([ RTBH_LC, CUSTOMER_ROUTE_LC ]);
                bgp_large_community.add(LOCIX_BH);
                accept;
            }
            if !is_valid_network() then reject;

            # Normal announcements
            if source = RTS_STATIC && net ~ MY_IPV6_NETSET then {
                accept;
            }
            if is_upstream_ipv6_bgp_net() then {
                accept;
            }

            reject;
        }

        filter locix_v6_export_scrub_private_asn {
            # Blackhole announcements
            if is_rtbh_allowed_net() then {
                bgp_community.delete([ RTBH_COMMUNITY ]);
                bgp_large_community.delete([ RTBH_LC, CUSTOMER_ROUTE_LC ]);
                bgp_large_community.add(LOCIX_BH);
    ${scrubPrivateAsPathLine}
                accept;
            }
            if !is_valid_network() then reject;

            # Normal announcements
            if source = RTS_STATIC && net ~ MY_IPV6_NETSET then {
    ${scrubPrivateAsPathLine}
                accept;
            }
            if is_upstream_ipv6_bgp_net() then {
    ${scrubPrivateAsPathLine}
                accept;
            }

            reject;
        }

        # LocIX IPv4 IMPORT filter
        # - Accept normal routes
        # - Accept /32 only if blackhole
        filter locix_v4_import {
            if net = 0.0.0.0/0 then reject;
            if !is_valid_network() then reject;

            # Blackhole routes
            if bgp_large_community ~ [ LOCIX_BH ] then {
              if net.len != 32 then reject;
              dest = RTD_BLACKHOLE;
              accept;
            }

            accept;
        }

        # LocIX IPv4 EXPORT filter
        # - Preserve all LocIX communities
        filter locix_v4_export {
            # Blackhole announcements
            if is_rtbh_allowed_net() then {
                bgp_community.delete([ RTBH_COMMUNITY ]);
                bgp_large_community.delete([ RTBH_LC, CUSTOMER_ROUTE_LC ]);
                bgp_large_community.add(LOCIX_BH);
                accept;
            }
            if !is_valid_network() then reject;

            if source = RTS_STATIC && net ~ MY_IPV4_NETSET then {
                accept;
            }
            if source = RTS_BGP && bgp_large_community ~ [ CUSTOMER_ROUTE_LC ] && net ~ MY_IPV4_NETSET then {
                accept;
            }

            reject;
        }

        filter locix_v4_export_scrub_private_asn {
            # Blackhole announcements
            if is_rtbh_allowed_net() then {
                bgp_community.delete([ RTBH_COMMUNITY ]);
                bgp_large_community.delete([ RTBH_LC, CUSTOMER_ROUTE_LC ]);
                bgp_large_community.add(LOCIX_BH);
    ${scrubPrivateAsPathLine}
                accept;
            }
            if !is_valid_network() then reject;

            if source = RTS_STATIC && net ~ MY_IPV4_NETSET then {
    ${scrubPrivateAsPathLine}
                accept;
            }
            if source = RTS_BGP && bgp_large_community ~ [ CUSTOMER_ROUTE_LC ] && net ~ MY_IPV4_NETSET then {
    ${scrubPrivateAsPathLine}
                accept;
            }

            reject;
        }
  '';

  locixTemplate =
    family: scrub: locix:
    let
      local = if family == "ipv4" then locix.localIPv4 else locix.localIPv6;
      filterPrefix = if family == "ipv4" then "v4" else "v6";
      preference = locix.preference or externalBgpPreference;
      scrubSuffix = scrubPrivateAsPathFilterSuffix scrub;
    in
    ''
      template bgp locix_rs_${filterPrefix}${scrubSuffix} {
          local ${local} as MY_AS;
          neighbor as LOCIX_AS;

      ${vrfLine "    " locix}    strict bind on;
          free bind on;
          passive off;
          enable extended messages on;
          direct;

          ${family} {
              preference ${toString preference};
              import filter locix_${filterPrefix}_import;
              export filter locix_${filterPrefix}_export${scrubSuffix};
              import keep filtered;
              next hop self ibgp;
          };
      }
    '';

  locixPeerBlock =
    family: peer:
    let
      template =
        if family == "ipv4" then
          "locix_rs_v4${scrubPrivateAsPathFilterSuffix (scrubPrivateAsPath peer)}"
        else
          "locix_rs_v6${scrubPrivateAsPathFilterSuffix (scrubPrivateAsPath peer)}";
    in
    ''
      protocol bgp ${peer.protocolName} from ${template} {
          neighbor ${peer.neighbor}${
            lib.optionalString (peer ? remoteAs) " as ${toString peer.remoteAs}"
          };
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
    + lib.optionalString (
      client ? netsV4
    ) "define ${client.netsV4.name} = [ ${lib.concatStringsSep ", " client.netsV4.prefixes} ];\n"
    + lib.optionalString (
      client ? netsV6
    ) "define ${client.netsV6.name} = [ ${lib.concatStringsSep ", " client.netsV6.prefixes} ];\n";

  clientFamilyBlock =
    client: family: familyCfg:
    let
      familyExtendedNextHop = familyCfg.extendedNextHop or false;
      rtbhPrefixLength = familyCfg.rtbhPrefixLength or (if family == "ipv4" then 32 else 128);
      rejectTooLong = lib.optionalString (
        familyCfg ? maxPrefixLength
      ) "                    if net.len > ${toString familyCfg.maxPrefixLength} then reject;\n";
      normalImport =
        rejectTooLong
        + "                    if net ~ ${familyCfg.netset} then {\n"
        + "                        bgp_large_community.add(CUSTOMER_ROUTE_LC);\n"
        + "                        accept;\n"
        + "                    }\n"
        + "                    reject;\n";
      extendedNextHop = family == "ipv4" && familyExtendedNextHop;
    in
    ''
            ${family} {
                import limit ${toString familyCfg.importLimit} action disable;
                import filter {
                    if bgp_path.first != ${client.asName} then reject;
                    if bgp_path ~ [= * MY_AS * =] then reject;
                    if has_rtbh_community() then {
                        if is_my_backbone_net() then reject;
                        if net ~ ${familyCfg.netset} && net.len = ${toString rtbhPrefixLength} then {
                            dest = RTD_BLACKHOLE;
                            bgp_large_community.add(RTBH_LC);
                            accept;
                        }
                        reject;
                    }
      ${normalImport}
                };
                export filter { if net = ${defaultRoute family} then accept; reject; };
                import keep filtered;
                next hop self;
      ${lib.optionalString extendedNextHop "          extended next hop on;\n"}      };
    '';

  clientSessionBlock = client: session: ''
      protocol bgp ${session.protocolName} from client_ebgp {
          local ${session.local} as MY_AS;
          neighbor ${session.neighbor} as ${client.asName};

      ${vrfLine "    " session}    enable extended messages on;
          ${lib.optionalString (session.bfd or false) "bfd;"}

          direct;

          strict bind on;
          free bind on;
          passive off;

    ${lib.concatMapStrings (family: clientFamilyBlock client family.family family) session.families}}
  '';

  clientBlocks =
    b: clients:
    lib.concatMapStringsSep "\n" (
      client:
      clientNetsetDefines client
      + "\n"
      + lib.concatMapStringsSep "\n" (
        session: clientSessionBlock client (inheritVrf b session)
      ) client.sessions
    ) clients;

  rtbhTableDefines =
    imperativeRtbh:
    lib.optionalString (imperativeRtbh.enable or false) ''
      ipv4 table rtbh4;
      ipv6 table rtbh6;

    '';

  rtbhConstants = ''
    define RTBH_LC = (208674, 666, 666);
    define RTBH_COMMUNITY = (65535, 666);
    define CUSTOMER_ROUTE_LC = (MY_AS, 100, 1);
  '';

  backboneImperativeRtbhProtocols =
    b:
    let
      imperativeRtbh = b.imperativeRtbh or { };
      table = toString (imperativeRtbh.table or 666);
      scanTime = toString (imperativeRtbh.scanTime or 10);
    in
    lib.optionalString (imperativeRtbh.enable or false) ''

      protocol kernel rtbhv4 {
          scan time ${scanTime};
          learn;
          kernel table ${table};

          ipv4 {
              table rtbh4;
              import filter {
                  if dest != RTD_BLACKHOLE then reject;
                  if net ~ MY_IPV4_NETSET && net.len = 32 && !is_my_backbone_net() then {
                      bgp_large_community.add(RTBH_LC);
                      accept;
                  }
                  reject;
              };
              export none;
          };
          netlink rx buffer 67108864;
      }

      protocol kernel rtbhv6 {
          scan time ${scanTime};
          learn;
          kernel table ${table};

          ipv6 {
              table rtbh6;
              import filter {
                  if dest != RTD_BLACKHOLE then reject;
                  if net ~ MY_IPV6_NETSET && net.len = 128 && !is_my_backbone_net() then {
                      bgp_large_community.add(RTBH_LC);
                      accept;
                  }
                  reject;
              };
              export none;
          };
          netlink rx buffer 67108864;
      }

      protocol pipe rtbh_pipe_v4 {
          table rtbh4;
          peer table master4;
          export all;
          import none;
      }

      protocol pipe rtbh_pipe_v6 {
          table rtbh6;
          peer table master6;
          export all;
          import none;
      }
    '';

  backboneBfdProtocol =
    b:
    let
      bfd = b.bfd or { };
      interval = bfd.interval or "300 ms";
      multiplier = bfd.multiplier or 5;
      idleTxInterval = bfd.idleTxInterval or "1 s";
      # Multihop sessions run between loopbacks over the backbone tunnels, whose
      # underlay may be far less steady than a directly attached peer.
      multihop = bfd.multihop or { };
      multihopInterval = multihop.interval or interval;
      multihopMultiplier = multihop.multiplier or multiplier;
      multihopIdleTxInterval = multihop.idleTxInterval or idleTxInterval;
    in
    lib.optionalString (bfd.enable or true) (
      section "BFD"
      + "protocol bfd {\n"
      + vrfLine "    " b
      + ''
            interface "*" {
                interval ${interval};
                idle tx interval ${idleTxInterval};
                multiplier ${toString multiplier};
            };

            multihop {
                interval ${multihopInterval};
                idle tx interval ${multihopIdleTxInterval};
                multiplier ${toString multihopMultiplier};
            };
        }

      ''
    );

  customerBfdProtocol =
    c:
    let
      bfd = c.bfd or { };
      interval = bfd.interval or "300 ms";
      multiplier = bfd.multiplier or 5;
      idleTxInterval = bfd.idleTxInterval or "1 s";
    in
    lib.optionalString (bfd.enable or false) (
      section "BFD"
      + ''
        protocol bfd {
            interface "${bfd.interface}" {
                interval ${interval};
                idle tx interval ${idleTxInterval};
                multiplier ${toString multiplier};
            };
        }

      ''
    );

  customerImperativeRtbhProtocols =
    c:
    let
      imperativeRtbh = c.imperativeRtbh or { };
      table = toString (imperativeRtbh.table or 666);
      scanTime = toString (imperativeRtbh.scanTime or 10);
    in
    lib.optionalString (imperativeRtbh.enable or false) ''

      protocol kernel rtbhv4 {
          scan time ${scanTime};
          learn;
          kernel table ${table};

          ipv4 {
              table rtbh4;
              import filter {
                  if dest != RTD_BLACKHOLE then reject;
                  if net ~ MY_IPV4_NETS && net.len = 32 then {
                      bgp_large_community.add(RTBH_LC);
                      accept;
                  }
                  reject;
              };
              export none;
          };
          netlink rx buffer 67108864;
      }

      protocol kernel rtbhv6 {
          scan time ${scanTime};
          learn;
          kernel table ${table};

          ipv6 {
              table rtbh6;
              import filter {
                  if dest != RTD_BLACKHOLE then reject;
                  if net ~ MY_IPV6_NETS && net.len = 128 then {
                      bgp_large_community.add(RTBH_LC);
                      accept;
                  }
                  reject;
              };
              export none;
          };
          netlink rx buffer 67108864;
      }

      protocol pipe rtbh_pipe_v4 {
          table rtbh4;
          peer table master4;
          export all;
          import none;
      }

      protocol pipe rtbh_pipe_v6 {
          table rtbh6;
          peer table master6;
          export all;
          import none;
      }
    '';

  backboneConfig =
    b:
    section "Logging & Global Settings"
    + ''
      log syslog all;
      timeformat protocol iso long;

      router id ${b.routerId};

      # thread group worker {
      #   threads ${toString b.threads};
      #   default on;
      # };

    ''
    + rtbhTableDefines (b.imperativeRtbh or { })
    + section "Constants"
    + ''
      define MY_AS = ${toString b.myAs};
    ''
    + rtbhConstants
    + ''

      define PRIVATE_ASNS = [ 64512..65534, 4200000000..4294967294 ];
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

      define IPV4_BOGON_NETSET = [
          0.0.0.0/0,
          0.0.0.0/8+,
          10.0.0.0/8+,
          100.64.0.0/10+,
          127.0.0.0/8+,
          169.254.0.0/16+,
          172.16.0.0/12+,
          192.0.0.0/29+,
          192.0.0.8/32,
          192.0.0.170/31+,
          192.0.2.0/24+,
          192.88.99.0/24+,
          192.168.0.0/16+,
          198.18.0.0/15+,
          198.51.100.0/24+,
          203.0.113.0/24+,
          224.0.0.0/4+,
          240.0.0.0/4+
      ];

      define IPV6_BOGON_NETSET = [
          ::/128,
          ::1/128,
          ::ffff:0:0/96+,
          64:ff9b:1::/48+,
          100::/64+,
          100:0:0:1::/64+,
          2001:2::/48+,
          2001:db8::/32+,
          3fff::/20+,
          5f00::/16+,
          fc00::/7+,
          fe80::/10+
      ];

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
            ${lib.optionalString (b.kernelPersist or false) "persist;"}
      ${vrfLine "    " b}${kernelTableLine b}
            ipv6 {
                import none;

                export filter {
                    if dest = RTD_BLACKHOLE && net ~ MY_IPV6_NETSET && net.len = 128 && !(net ~ MY_IPV6_BACKBONE_NETSET) && (bgp_large_community ~ [ RTBH_LC ] || (source = RTS_PIPE && proto = "rtbh_pipe_v6")) then accept;
                    if source = RTS_STATIC && net ~ MY_IPV6_NETSET then accept;
                    if source = RTS_STATIC then reject;
      ${kernelDefaultOnlyLine b "MY_IPV6_NETSET"}
                    krt_prefsrc = MY_IPV6;
                    accept;
                };
            };
            netlink rx buffer 67108864;
        }

        protocol kernel krnv4 {
            scan time ${toString b.kernelScanTime};
            ${lib.optionalString (b.kernelPersist or false) "persist;"}
      ${vrfLine "    " b}${kernelTableLine b}
            ipv4 {
                import none;

                export filter {
                    if dest = RTD_BLACKHOLE && net ~ MY_IPV4_NETSET && net.len = 32 && !(net ~ MY_IPV4_BACKBONE_NETSET) && (bgp_large_community ~ [ RTBH_LC ] || (source = RTS_PIPE && proto = "rtbh_pipe_v4")) then accept;
                    if source = RTS_STATIC && net ~ MY_IPV4_NETSET then accept;
                    if source = RTS_STATIC then reject;
      ${kernelDefaultOnlyLine b "MY_IPV4_NETSET"}
                    krt_prefsrc = MY_IPV4;
                    accept;
                };
            };
            netlink rx buffer 67108864;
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
    # Preference 1: the blackhole is a last resort, below any iBGP-learned default.
    + lib.optionalString b.defaultBlackholeRoutes ''

      protocol static default_route_ipv4 {
          ipv4 { preference 1; };
          route 0.0.0.0/0 blackhole;
      }

      protocol static default_route_ipv6 {
          ipv6 { preference 1; };
          route ::/0 blackhole;
      }
    ''
    + lib.optionalString (hasIbgpDefaultExport b) ibgpDefaultStatics
    + backboneBfdProtocol b
    + section "Functions"
    + ''
      function is_my_net() -> bool {
          return (net ~ MY_IPV6_NETSET || net ~ MY_IPV4_NETSET);
      }

      function is_upstream_ipv6_bgp_net() -> bool {
          return (net ~ MY_IPV6_NETSET && net.len <= 48 && source = RTS_BGP && bgp_large_community ~ [ CUSTOMER_ROUTE_LC ]);
      }

      function is_my_backbone_net() -> bool {
          return (net ~ MY_IPV6_BACKBONE_NETSET || net ~ MY_IPV4_BACKBONE_NETSET);
      }

      function has_rtbh_community() -> bool {
          return (bgp_community ~ [ RTBH_COMMUNITY ] || bgp_large_community ~ [ RTBH_LC ]);
      }

      function is_rtbh_pipe_route() -> bool {
          return (source = RTS_PIPE && (proto = "rtbh_pipe_v4" || proto = "rtbh_pipe_v6"));
      }

      function is_rtbh_prefix_len() -> bool {
          if net.type = NET_IP4 then return net.len = 32;
          if net.type = NET_IP6 then return net.len = 128;
          return false;
      }

      function is_rtbh_allowed_net() -> bool {
          return (
              dest = RTD_BLACKHOLE &&
              is_my_net() &&
              is_rtbh_prefix_len() &&
              !is_my_backbone_net() &&
              (bgp_large_community ~ [ RTBH_LC ] || is_rtbh_pipe_route())
          );
      }

      function is_valid_network() -> bool {
          if net.type = NET_IP4 then return !(net ~ IPV4_BOGON_NETSET);
          if net.type = NET_IP6 then return (net ~ [ 2000::/3+ ] && !(net ~ IPV6_BOGON_NETSET));
          return false;
      }

    ''
    + section "Filters"
    + ''
      ${lib.concatMapStrings upstreamExportFilter (upstreamExportVariants b)}
            # Never install defaults learned from transit/private upstream sessions.
            filter filter_from_upstream_ipv4 {
                if net = 0.0.0.0/0 then reject;
                if net.len > 24 then reject;
                if !is_valid_network() then reject;
                accept;
            }

            filter filter_from_upstream_ipv6 {
                if net = ::/0 then reject;
                if net.len > 48 then reject;
                if !is_valid_network() then reject;
                accept;
            }

      ${ibgpFilters}
            filter filter_to_route_collector {
                if !is_valid_network() then reject;
                if net.type = NET_IP4 && net.len > 24 then reject;
                if net.type = NET_IP6 && net.len > 48 then reject;
                accept;
            }

            filter filter_to_route_collector_scrub_private_asn {
                if !is_valid_network() then reject;
                if net.type = NET_IP4 && net.len > 24 then reject;
                if net.type = NET_IP6 && net.len > 48 then reject;
      ${scrubPrivateAsPathLine}
                accept;
            }

    ''
    + lib.optionalString b.includeLocixFilters (locixFilters + "\n")
    + lib.optionalString ((b.imperativeRtbh or { }).enable or false) (
      section "Imperative RTBH" + backboneImperativeRtbhProtocols b
    )
    + section "Other routers of the network"
    + ''
      protocol direct {
      ${vrfLine "    " b}    ipv4;
          ipv6;
          interface "${b.directInterface}";
      }

      protocol babel {
      ${vrfLine "    " b}
    ''
    + lib.concatMapStrings (iface: ''
      # wired, not tunnel: the only difference in BIRD is that tunnel adds an
      # RTT-based cost (and rtt cost 0 is overridden back to it). Every jitter
      # step changed the metric to the loopbacks and re-resolved the whole iBGP
      # table behind them (~100k route updates/s on mlh1).
      interface "${iface}" {
          type wired;
          limit 8;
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
    + lib.concatMapStringsSep "\n" (peer: iBgpPeerBlock iBgpPreference (inheritVrf b peer)) b.iBgpPeers
    +
      lib.optionalString
        (
          b.externalPeers != [ ]
          || b.routeCollectors != [ ]
          || b.locix.ipv4Peers != [ ]
          || b.locix.ipv6Peers != [ ]
        )
        (
          "\n"
          + section "Upstream / Private Peers"
          + lib.concatMapStringsSep "\n" (
            peer: externalPeerBlock externalBgpPreference (inheritVrf b peer)
          ) b.externalPeers
          + lib.optionalString (b.routeCollectors != [ ]) (
            "\n"
            + section "Route Collector"
            + lib.concatMapStringsSep "\n" (
              peer: routeCollectorPeerBlock externalBgpPreference (inheritVrf b peer)
            ) b.routeCollectors
          )
          + lib.optionalString (b.locix.ipv6Peers != [ ]) (
            "\n"
            + section "LocIX Route Servers (IPv6)"
            + locixTemplate "ipv6" false (inheritVrf b b.locix)
            + "\n"
            + locixTemplate "ipv6" true (inheritVrf b b.locix)
            + "\n"
            + lib.concatMapStringsSep "\n" (locixPeerBlock "ipv6") b.locix.ipv6Peers
          )
          + lib.optionalString (b.locix.ipv4Peers != [ ]) (
            "\n"
            + section "LocIX Route Servers (IPv4)"
            + locixTemplate "ipv4" false (inheritVrf b b.locix)
            + "\n"
            + locixTemplate "ipv4" true (inheritVrf b b.locix)
            + "\n"
            + lib.concatMapStringsSep "\n" (locixPeerBlock "ipv4") b.locix.ipv4Peers
          )
        )
    + lib.optionalString (b.clients != [ ]) (
      "\n" + section "eBGP: Private AS Customers" + clientTemplate + "\n" + clientBlocks b b.clients
    );

  customerRouterConfig =
    c:
    section "Logging & Global Settings"
    + ''
      log syslog all;
      timeformat protocol iso long;

      router id ${c.routerId};

      # thread group worker {
      #   threads ${toString c.threads};
      #   default on;
      # };

    ''
    + rtbhTableDefines (c.imperativeRtbh or { })
    + section "Constants"
    + ''
      define MY_AS = ${toString c.myAs};
      define FR_MLH1_AS = ${toString c.upstreamAs};
    ''
    + rtbhConstants
    + ''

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
          netlink rx buffer 67108864;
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
          netlink rx buffer 67108864;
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
    + lib.optionalString ((c.imperativeRtbh or { }).enable or false) (
      section "Imperative RTBH" + customerImperativeRtbhProtocols c
    )
    + customerBfdProtocol c
    + section "Functions"
    + ''
      function is_rtbh_pipe_route() -> bool {
          return (source = RTS_PIPE && (proto = "rtbh_pipe_v4" || proto = "rtbh_pipe_v6"));
      }

      function is_rtbh_allowed_net() -> bool {
          return (
              dest = RTD_BLACKHOLE &&
              (
                  (net.type = NET_IP4 && net ~ MY_IPV4_NETS && net.len = 32) ||
                  (net.type = NET_IP6 && net ~ MY_IPV6_NETS && net.len = 128)
              ) &&
              (bgp_large_community ~ [ RTBH_LC ] || is_rtbh_pipe_route())
          );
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
          ${lib.optionalString ((c.bfd or { }).enable or false) "bfd;"}

          strict bind on;
          free bind on;
          passive off;

          ipv4 {
              import filter { if net = 0.0.0.0/0 then accept; reject; };
              export filter {
                  if is_rtbh_allowed_net() then {
                      bgp_large_community.add(RTBH_LC);
                      accept;
                  }
                  if net ~ MY_IPV4_NETS && source = RTS_STATIC then accept;
                  reject;
              };
              import keep filtered;
              next hop self;
              extended next hop on;
          };

          ipv6 {
              import filter { if net = ::/0 then accept; reject; };
              export filter {
                  if is_rtbh_allowed_net() then {
                      bgp_large_community.add(RTBH_LC);
                      accept;
                  }
                  if net ~ MY_IPV6_NETS && source = RTS_STATIC then accept;
                  reject;
              };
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
      package = pkgs.bird2;
      config =
        if cfg.profile == "backbone" then
          backboneConfig cfg.backbone
        else
          customerRouterConfig cfg.customerRouter;
    };

    systemd.services.bird =
      let
        waitInterfaces =
          if cfg.profile == "backbone" then
            [ cfg.backbone.directInterface ]
            ++ lib.concatMap (
              client:
              lib.concatMap (session: lib.optional (session.bfd or false) session.bfdInterface) client.sessions
            ) cfg.backbone.clients
          else
            let
              bfd = cfg.customerRouter.bfd or { };
            in
            lib.optional (bfd.enable or false) bfd.interface;
        vrfInterfaces =
          if cfg.profile == "backbone" then
            lib.optional ((cfg.backbone.vrf or null) != null) cfg.backbone.vrf
          else
            lib.optional ((cfg.customerRouter.vrf or null) != null) cfg.customerRouter.vrf;
        waitForAddresses =
          map (interface: "systemd-networkd-wait-online@${interface}:degraded.service") waitInterfaces
          ++ map (interface: "systemd-networkd-wait-online@${interface}:carrier.service") vrfInterfaces;
      in
      lib.mkIf (waitForAddresses != [ ]) {
        wants = waitForAddresses;
        after = waitForAddresses;
      };
  };
}
