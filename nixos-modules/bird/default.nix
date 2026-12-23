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
  scrubPrivateAsPathLine = ''
    if defined(bgp_path) then bgp_path.delete(PRIVATE_ASNS);
  '';

  # Export filters towards transit only differ in how many times they prepend
  # MY_AS (to make a session a backup for inbound traffic).
  upstreamExportFilterName =
    prepend:
    "filter_to_upstream_scrub_private_asn"
    + lib.optionalString (prepend > 0) "_prepend_${toString prepend}";

  # The unprepended filter always exists; prepended ones only when a peer asks.
  upstreamExportPrepends =
    b:
    lib.unique (
      [ 0 ]
      ++ map (peer: peer.exportPrepend or 0) (lib.filter (peer: !(peer ? exportLine)) b.externalPeers)
    );

  # Announce own static prefixes and tagged customer IPv6 prefixes up to /48 upstream
  upstreamExportFilter =
    prepend:
    let
      beforeAccept =
        scrubPrivateAsPathLine + lib.concatStrings (lib.replicate prepend "bgp_path.prepend(MY_AS);\n");
    in
    ''
      filter ${upstreamExportFilterName prepend} {
    ''
    + ''
      if is_rtbh_allowed_net() then reject;
    ''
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

  upstreamIPv6ImportChecks = ''
    if net = ::/0 then reject;
    if is_my_net() then reject;
    if net.len > 48 then reject;
    if !is_valid_network() then reject;
    if is_bogon_as_path() then reject;
  '';

  # A localOnly peer (IPv6 only) is this router's last resort. Over iBGP its routes
  # would beat another router's own backup transit, whose preference is below iBGP.
  # NO_ADVERTISE keeps BIRD from exporting them to any BGP session.
  upstreamIPv6LocalOnlyFilter = ''
    filter filter_from_upstream_ipv6_local_only {
    ${upstreamIPv6ImportChecks}
        bgp_community.add((65535, 65282));
        accept;
    }
  '';

  commonBgpOptions =
    peer:
    let
      multihop = peer.multihop or false;
    in
    vrfLine "    " peer
    + ''
      strict bind on;
      free bind on;
      passive off;
      enable extended messages on;
    ''
    + optionalProtocolLine multihop "multihop;"
    + optionalProtocolLine (!multihop) "direct;";

  simpleFamilyBlock =
    defaultPreference: peer:
    let
      family = familyName peer.family;
      addPaths = peer ? addPathsTx && peer.addPathsTx;
      nextHopSelf = if (peer ? nextHopSelf) then "next hop self ${peer.nextHopSelf};" else "";
      importLine =
        peer.importLine or (
          if peer.localOnly or false then
            "import filter filter_from_upstream_${family}_local_only;"
          else
            upstreamImportLine family
        );
      exportLine =
        peer.exportLine or "export filter ${upstreamExportFilterName (peer.exportPrepend or 0)};";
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
      ${lib.optionalString keepFiltered "        import keep filtered;\n"}${
        receiveLimitLine (peer.receiveLimit or null)
      }    };
    '';

  # A leak (an IX route server or upstream sending far more than usual) shuts the
  # session down instead of filling the table; `birdc enable <proto>` once fixed.
  receiveLimitLine =
    limit:
    lib.optionalString (limit != null) "        receive limit ${toString limit} action disable;\n";

  externalPeerBlock =
    defaultPreference: peer:
    let
      external = peer.external or false;
    in
    ''
        protocol bgp ${peer.protocolName} {
            local ${peer.local} as MY_AS;
            neighbor ${peer.neighbor} ${lib.optionalString external "external "}as ${toString peer.remoteAs};
            ${
              # LOCAL_PREF given to routes learned here, carried to the other
              # routers over iBGP. It only breaks ties: BIRD compares protocol
              # preference first, so a backup session also needs a lower preference.
              lib.optionalString (peer ? importLocalPref) "default bgp_local_pref ${toString peer.importLocalPref};"
            }

      ${commonBgpOptions peer}
      ${simpleFamilyBlock defaultPreference peer}}
    '';

  routeCollectorPeerBlock =
    defaultPreference: peer:
    externalPeerBlock defaultPreference (
      { exportLine = "export filter filter_to_route_collector_scrub_private_asn;"; } // peer
    );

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
            if is_my_net() then reject;
            if !is_valid_network() then reject;
            if is_bogon_as_path() then reject;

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
            if is_my_net() then reject;
            if !is_valid_network() then reject;
            if is_bogon_as_path() then reject;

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
    family: locix:
    let
      local = if family == "ipv4" then locix.localIPv4 else locix.localIPv6;
      filterPrefix = if family == "ipv4" then "v4" else "v6";
      preference = locix.preference or externalBgpPreference;
      scrubSuffix = "_scrub_private_asn";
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
      ${receiveLimitLine (locix.receiveLimit or null)}    };
      }
    '';

  locixPeerBlock =
    family: peer:
    let
      template = if family == "ipv4" then "locix_rs_v4_scrub_private_asn" else "locix_rs_v6_scrub_private_asn";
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

  # Blackholes added by hand to the kernel table are learned and announced as
  # RTBH: host routes only, inside the given netsets.
  imperativeRtbhProtocols =
    {
      netsetV4,
      netsetV6,
      extraMatch ? "",
    }:
    r:
    let
      imperativeRtbh = r.imperativeRtbh or { };
      table = toString (imperativeRtbh.table or 666);
      scanTime = toString (imperativeRtbh.scanTime or 10);
      kernelProtocol = v: netset: hostLen: ''

        protocol kernel rtbhv${v} {
            scan time ${scanTime};
            learn;
            kernel table ${table};

            ipv${v} {
                table rtbh${v};
                import filter {
                    if dest != RTD_BLACKHOLE then reject;
                    if net ~ ${netset} && net.len = ${hostLen}${extraMatch} then {
                        bgp_large_community.add(RTBH_LC);
                        accept;
                    }
                    reject;
                };
                export none;
            };
            netlink rx buffer 67108864;
        }
      '';
      pipe = v: ''

        protocol pipe rtbh_pipe_v${v} {
            table rtbh${v};
            peer table master${v};
            export all;
            import none;
        }
      '';
    in
    lib.optionalString (imperativeRtbh.enable or false) (
      kernelProtocol "4" netsetV4 "32" + kernelProtocol "6" netsetV6 "128" + pipe "4" + pipe "6"
    );

  bfdTimers =
    t:
    "        interval ${t.interval};\n"
    + "        idle tx interval ${t.idleTxInterval};\n"
    + "        multiplier ${toString t.multiplier};\n";

  # One BFD protocol for the sessions on `interface`, plus multihop timers when
  # given. r.bfd overrides the default timers.
  bfdProtocol =
    r: interface: multihop:
    section "BFD"
    + "protocol bfd {\n"
    + vrfLine "    " r
    + "    interface \"${interface}\" {\n"
    + bfdTimers (bfdTimersOf r)
    + "    };\n"
    + lib.optionalString (multihop != null) (
      "\n    multihop {\n" + bfdTimers multihop + "    };\n"
    )
    + "}\n\n";

  bfdTimersOf =
    r:
    let
      bfd = r.bfd or { };
    in
    {
      interval = bfd.interval or "300 ms";
      multiplier = bfd.multiplier or 5;
      idleTxInterval = bfd.idleTxInterval or "1 s";
    };

  # Multihop sessions run between loopbacks over the backbone tunnels, whose
  # underlay may be far less steady than a directly attached peer.
  backboneBfdProtocol =
    b:
    lib.optionalString ((b.bfd or { }).enable or true) (
      bfdProtocol b "*" (bfdTimersOf b // ((b.bfd or { }).multihop or { }))
    );

  customerBfdProtocol =
    c:
    lib.optionalString ((c.bfd or { }).enable or false) (bfdProtocol c c.bfd.interface null);

  backboneConfig =
    b:
    section "Logging & Global Settings"
    + ''
      log syslog all;
      timeformat protocol iso long;

      router id ${b.routerId};

    ''
    + rtbhTableDefines (b.imperativeRtbh or { })
    + section "Constants"
    + ''
      define MY_AS = ${toString b.myAs};
    ''
    + rtbhConstants
    + ''

      define PRIVATE_ASNS = [ 64512..65534, 4200000000..4294967294 ];
      # Reserved, documentation and private ASNs (AS 0, AS_TRANS, RFC 5398/6996/7300):
      # none belongs in a path learned from the Internet.
      define BOGON_ASNS = [ 0, 23456, 64496..131071, 4200000000..4294967295 ];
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

      define MY_IPV4_BACKBONE_NETSET = [ 191.96.88.1/32, 191.96.88.2/32, 191.96.88.3/32, 191.96.88.4/32 ];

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

      function is_bogon_as_path() -> bool {
          return bgp_path.len > 50 || bgp_path.filter(BOGON_ASNS).len > 0;
      }

      function is_valid_network() -> bool {
          if net.type = NET_IP4 then return !(net ~ IPV4_BOGON_NETSET);
          if net.type = NET_IP6 then return (net ~ [ 2000::/3+ ] && !(net ~ IPV6_BOGON_NETSET));
          return false;
      }

    ''
    + section "Filters"
    + ''
      ${lib.concatMapStrings upstreamExportFilter (upstreamExportPrepends b)}
            # Never install defaults learned from transit/private upstream sessions, nor
            # our own space: at preference 150 it would beat the iBGP path to a customer
            # (80), so a leaked or hijacked customer /48 would win.
            filter filter_from_upstream_ipv4 {
                if net = 0.0.0.0/0 then reject;
                if is_my_net() then reject;
                if net.len > 24 then reject;
                if !is_valid_network() then reject;
                if is_bogon_as_path() then reject;
                accept;
            }

            filter filter_from_upstream_ipv6 {
      ${upstreamIPv6ImportChecks}
                accept;
            }

      ${lib.optionalString (lib.any (peer: peer.localOnly or false) b.externalPeers) upstreamIPv6LocalOnlyFilter}
      ${ibgpFilters}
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
      section "Imperative RTBH"
      + imperativeRtbhProtocols {
        netsetV4 = "MY_IPV4_NETSET";
        netsetV6 = "MY_IPV6_NETSET";
        extraMatch = " && !is_my_backbone_net()";
      } b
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
      interface "${iface.name or iface}" {
          type wired;
          limit ${toString (iface.limit or 8)};
      ${lib.optionalString (iface ? rxcost) "    rxcost ${toString iface.rxcost};\n"}${
        lib.optionalString (iface ? helloInterval) "    hello interval ${iface.helloInterval};\n"
      }};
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
            + locixTemplate "ipv6" (inheritVrf b b.locix)
            + "\n"
            + lib.concatMapStringsSep "\n" (locixPeerBlock "ipv6") b.locix.ipv6Peers
          )
          + lib.optionalString (b.locix.ipv4Peers != [ ]) (
            "\n"
            + section "LocIX Route Servers (IPv4)"
            + locixTemplate "ipv4" (inheritVrf b b.locix)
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
      section "Imperative RTBH"
      + imperativeRtbhProtocols {
        netsetV4 = "MY_IPV4_NETS";
        netsetV6 = "MY_IPV6_NETS";
      } c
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

  # The router data is free-form (types.attrs) and read with `or` defaults, so a
  # misspelt key would silently fall back to the default. Every key the
  # generator reads is listed here; anything else fails the evaluation.
  unknownKeys = path: allowed: attrs: map (k: "${path}.${k}") (lib.subtractLists allowed (lib.attrNames attrs));
  unknownKeysIn =
    path: allowed: list:
    lib.concatLists (lib.imap0 (i: x: unknownKeys "${path}[${toString i}]" allowed x) list);

  bfdTimerKeys = [
    "interval"
    "multiplier"
    "idleTxInterval"
  ];
  imperativeRtbhKeys = [
    "enable"
    "table"
    "scanTime"
  ];
  externalPeerKeys = [
    "protocolName"
    "local"
    "neighbor"
    "external"
    "remoteAs"
    "family"
    "multihop"
    "addPathsTx"
    "nextHopSelf"
    "importLine"
    "exportLine"
    "exportPrepend"
    "importLocalPref"
    "localOnly"
    "preference"
    "receiveLimit"
    "vrf"
  ];

  clientKeyErrors =
    path: client:
    unknownKeys path [ "asName" "asNumber" "netsV4" "netsV6" "sessions" ] client
    ++ unknownKeys "${path}.netsV4" [ "name" "prefixes" ] (client.netsV4 or { })
    ++ unknownKeys "${path}.netsV6" [ "name" "prefixes" ] (client.netsV6 or { })
    ++ lib.concatLists (
      lib.imap0 (
        i: session:
        let
          sessionPath = "${path}.sessions[${toString i}]";
        in
        unknownKeys sessionPath [
          "protocolName"
          "local"
          "neighbor"
          "vrf"
          "bfd"
          "bfdInterface"
          "families"
        ] session
        ++ unknownKeysIn "${sessionPath}.families" [
          "family"
          "netset"
          "importLimit"
          "maxPrefixLength"
          "rtbhPrefixLength"
          "extendedNextHop"
        ] (session.families or [ ])
      ) (client.sessions or [ ])
    );

  backboneKeyErrors =
    b:
    let
      locix = b.locix or { };
    in
    unknownKeys "backbone" [
      "routerId"
      "myAs"
      "myIPv4"
      "myIPv6"
      "vrf"
      "kernelTable"
      "kernelScanTime"
      "kernelDefaultOnly"
      "staticRouteAction"
      "defaultBlackholeRoutes"
      "imperativeRtbh"
      "bfd"
      "directInterface"
      "babelInterfaces"
      "includeLocixFilters"
      "iBgpPeers"
      "externalPeers"
      "routeCollectors"
      "locix"
      "clients"
    ] b
    ++ unknownKeys "backbone.bfd" ([ "enable" "multihop" ] ++ bfdTimerKeys) (b.bfd or { })
    ++ unknownKeys "backbone.bfd.multihop" bfdTimerKeys ((b.bfd or { }).multihop or { })
    ++ unknownKeys "backbone.imperativeRtbh" imperativeRtbhKeys (b.imperativeRtbh or { })
    ++ unknownKeysIn "backbone.babelInterfaces" [ "name" "rxcost" "helloInterval" "limit" ] (
      lib.filter lib.isAttrs (b.babelInterfaces or [ ])
    )
    ++ unknownKeysIn "backbone.iBgpPeers" [
      "protocolName"
      "neighbor"
      "preference"
      "bfd"
      "importDefault"
      "exportDefault"
      "vrf"
    ] (b.iBgpPeers or [ ])
    ++ unknownKeysIn "backbone.externalPeers" externalPeerKeys (b.externalPeers or [ ])
    ++ unknownKeysIn "backbone.routeCollectors" externalPeerKeys (b.routeCollectors or [ ])
    ++ unknownKeys "backbone.locix" [
      "localIPv4"
      "localIPv6"
      "preference"
      "receiveLimit"
      "vrf"
      "ipv4Peers"
      "ipv6Peers"
    ] locix
    ++ unknownKeysIn "backbone.locix.ipv4Peers" [ "protocolName" "neighbor" "remoteAs" ] (
      locix.ipv4Peers or [ ]
    )
    ++ unknownKeysIn "backbone.locix.ipv6Peers" [ "protocolName" "neighbor" "remoteAs" ] (
      locix.ipv6Peers or [ ]
    )
    ++ lib.concatLists (
      lib.imap0 (i: clientKeyErrors "backbone.clients[${toString i}]") (b.clients or [ ])
    );

  customerRouterKeyErrors =
    c:
    unknownKeys "customerRouter" [
      "routerId"
      "myAs"
      "upstreamAs"
      "myIPv4"
      "myIPv6"
      "ipv4Nets"
      "ipv6Nets"
      "ipv4Aggregate"
      "ipv6Aggregate"
      "imperativeRtbh"
      "bfd"
      "upstream"
      "vrf"
    ] c
    ++ unknownKeys "customerRouter.bfd" ([ "enable" "interface" ] ++ bfdTimerKeys) (c.bfd or { })
    ++ unknownKeys "customerRouter.imperativeRtbh" imperativeRtbhKeys (c.imperativeRtbh or { })
    ++ unknownKeys "customerRouter.upstream" [ "local" "neighbor" ] (c.upstream or { });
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
    assertions =
      let
        errors =
          if cfg.profile == "backbone" then
            backboneKeyErrors cfg.backbone
          else
            customerRouterKeyErrors cfg.customerRouter;
      in
      [
        {
          assertion = errors == [ ];
          message = "tiu.bird: unknown keys (misspelt?): ${lib.concatStringsSep ", " errors}";
        }
      ];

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
