{
  config,
  pkgs,
  lib,
  ...
}:
let
  cfg = config.tiu.trafficShaping;

  shellArgs = lib.concatMapStringsSep " " lib.escapeShellArg;
  requiredTrafficShapingInterfaces =
    lib.filter (dev: dev != null) [
      cfg.internetInterface
      cfg.peerTrunkInterface
    ]
    ++ map (tunnel: tunnel.interface) cfg.tunnels;

  htbClassId = handle: classMinor: "${handle}:${classMinor}";
  rateFromMbit = mbit: "${toString mbit}mbit";
  peerRate =
    aggregateRateMbit: peer:
    if peer.rate != null then
      peer.rate
    else
      rateFromMbit (builtins.div (aggregateRateMbit * peer.ratePermille) 1000);
  localLeafQdisc = "cake diffserv4 triple-isolate overhead ${toString cfg.encapsulationOverheadBytes}";
  # CAKE/fq_codel as HTB leaves can leak dropped SKBs on affected kernels.
  peerLeafQdisc = "pfifo limit 1000";

  setupPeerHtb =
    dev: handle: attachment: aggregateRateMbit:
    let
      aggregateRate = rateFromMbit aggregateRateMbit;
    in
    ''
      tc qdisc add dev ${lib.escapeShellArg dev} ${attachment} handle ${handle}: htb default ff
      tc class add dev ${lib.escapeShellArg dev} parent ${handle}: classid ${handle}:1 htb rate ${aggregateRate} ceil ${aggregateRate}
      tc class add dev ${lib.escapeShellArg dev} parent ${handle}:1 classid ${htbClassId handle "ff"} htb rate ${cfg.defaultRate} ceil ${aggregateRate} prio 7
      tc qdisc add dev ${lib.escapeShellArg dev} parent ${htbClassId handle "ff"} ${peerLeafQdisc}
    ''
    + lib.concatMapStringsSep "\n" (peer: ''
      tc class add dev ${lib.escapeShellArg dev} parent ${handle}:1 classid ${htbClassId handle peer.classMinor} htb rate ${peerRate aggregateRateMbit peer} ceil ${aggregateRate} prio ${toString peer.priority} quantum ${toString peer.quantumBytes}
      tc qdisc add dev ${lib.escapeShellArg dev} parent ${htbClassId handle peer.classMinor} ${peerLeafQdisc}
    '') cfg.peers;

  vlanTxFilters = lib.concatMapStringsSep "\n" (
    peer:
    lib.optionalString (peer.vlanId != null && peer.vlanFilterPriority != null) ''
      tc filter add dev ${lib.escapeShellArg cfg.peerTrunkInterface} parent 1: protocol 802.1Q prio ${toString peer.vlanFilterPriority} flower vlan_id ${toString peer.vlanId} classid ${htbClassId "1" peer.classMinor}
    ''
  ) cfg.peers;

  absolutePriorityFilters =
    dev:
    lib.concatMapStringsSep "\n" (
      item:
      let
        protocol = if item.prefix.family == "ipv4" then "ip" else "ipv6";
        priority = (if item.prefix.family == "ipv4" then 1 else 101) + (item.index * 2);
      in
      ''
        tc filter add dev ${lib.escapeShellArg dev} parent 1: protocol ${protocol} prio ${toString priority} flower src_ip ${item.prefix.prefix} classid 1:1
        tc filter add dev ${lib.escapeShellArg dev} parent 1: protocol ${protocol} prio ${toString (priority + 1)} flower dst_ip ${item.prefix.prefix} classid 1:1
      ''
    ) (lib.imap0 (index: prefix: { inherit index prefix; }) cfg.absolutePriorityPrefixes);

  tunnelPrefixFilters =
    dev: matchKeys:
    lib.concatMapStringsSep "\n" (
      key:
      lib.concatMapStringsSep "\n" (
        filter:
        let
          protocol = if filter.family == "ipv4" then "ip" else "ipv6";
          priority = filter.priority + (if filter.family == "ipv4" then 0 else 100) + (key.index * 1000);
        in
        ''
          tc filter add dev ${lib.escapeShellArg dev} parent 10: protocol ${protocol} prio ${toString priority} flower ${key.ipKey} ${filter.prefix} classid ${htbClassId "10" filter.classMinor}
        ''
      ) cfg.tunnelPrefixFilters
    ) (lib.imap0 (index: ipKey: { inherit index ipKey; }) matchKeys);

  setupTunnelShaping = tunnel: ''
    tc qdisc add dev ${lib.escapeShellArg tunnel.interface} root handle 1: prio bands 2 priomap 1 1 1 1 1 1 1 1 1 1 1 1 1 1 1 1
    tc qdisc add dev ${lib.escapeShellArg tunnel.interface} parent 1:1 ${localLeafQdisc}
    ${setupPeerHtb tunnel.interface "10" "parent 1:2" tunnel.aggregateRateMbit}
    ${absolutePriorityFilters tunnel.interface}
    ${tunnelPrefixFilters tunnel.interface tunnel.matchKeys}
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
  options.tiu.trafficShaping = {
    enable = lib.mkEnableOption "traffic shaping service";

    defaultRate = lib.mkOption { type = lib.types.str; };
    encapsulationOverheadBytes = lib.mkOption {
      type = lib.types.ints.positive;
      default = 64;
      description = "GRE-over-IPv4-over-IPv6 overhead charged by CAKE.";
    };
    tunnels = lib.mkOption {
      type = lib.types.listOf (
        lib.types.submodule {
          options = {
            interface = lib.mkOption { type = lib.types.str; };
            aggregateRateMbit = lib.mkOption { type = lib.types.ints.positive; };
            matchKeys = lib.mkOption {
              type = lib.types.listOf (
                lib.types.enum [
                  "src_ip"
                  "dst_ip"
                ]
              );
              default = [
                "src_ip"
                "dst_ip"
              ];
            };
          };
        }
      );
      default = [ ];
    };
    internetInterface = lib.mkOption {
      type = lib.types.nullOr lib.types.str;
      default = null;
    };
    internetRate = lib.mkOption {
      type = lib.types.nullOr lib.types.str;
      default = null;
    };
    peerTrunkInterface = lib.mkOption {
      type = lib.types.nullOr lib.types.str;
      default = null;
    };
    peerTrunkAggregateRateMbit = lib.mkOption {
      type = lib.types.nullOr lib.types.ints.positive;
      default = null;
    };
    absolutePriorityPrefixes = lib.mkOption {
      type = lib.types.listOf (
        lib.types.submodule {
          options = {
            family = lib.mkOption {
              type = lib.types.enum [
                "ipv4"
                "ipv6"
              ];
            };
            prefix = lib.mkOption { type = lib.types.str; };
          };
        }
      );
      default = [ ];
      description = "Prefixes that bypass HTB peer classes and use the absolute-priority tunnel band.";
    };
    peers = lib.mkOption {
      type = lib.types.listOf (
        lib.types.submodule {
          options = {
            interface = lib.mkOption {
              type = lib.types.nullOr lib.types.str;
              default = null;
            };
            vlanId = lib.mkOption {
              type = lib.types.nullOr lib.types.int;
              default = null;
            };
            classMinor = lib.mkOption { type = lib.types.str; };
            rate = lib.mkOption {
              type = lib.types.nullOr lib.types.str;
              default = null;
            };
            ratePermille = lib.mkOption {
              type = lib.types.nullOr lib.types.ints.positive;
              default = null;
            };
            priority = lib.mkOption { type = lib.types.int; };
            quantumBytes = lib.mkOption { type = lib.types.int; };
            vlanFilterPriority = lib.mkOption {
              type = lib.types.nullOr lib.types.int;
              default = null;
            };
          };
        }
      );
    };
    tunnelPrefixFilters = lib.mkOption {
      type = lib.types.listOf (
        lib.types.submodule {
          options = {
            family = lib.mkOption {
              type = lib.types.enum [
                "ipv4"
                "ipv6"
              ];
            };
            prefix = lib.mkOption { type = lib.types.str; };
            classMinor = lib.mkOption { type = lib.types.str; };
            priority = lib.mkOption { type = lib.types.int; };
          };
        }
      );
      default = [ ];
    };
  };

  config = lib.mkIf cfg.enable {
    assertions = [
      {
        assertion = cfg.internetInterface == null || cfg.internetRate != null;
        message = "tiu.trafficShaping.internetRate must be set when internetInterface is set.";
      }
      {
        assertion = cfg.tunnels != [ ];
        message = "tiu.trafficShaping.tunnels must contain at least one tunnel shaper.";
      }
      {
        assertion = cfg.peerTrunkInterface == null || cfg.peerTrunkAggregateRateMbit != null;
        message = "tiu.trafficShaping.peerTrunkAggregateRateMbit must be set when peerTrunkInterface is set.";
      }
      {
        assertion = lib.all (peer: peer.rate != null || peer.ratePermille != null) cfg.peers;
        message = "Every tiu.trafficShaping.peers entry must set either rate or ratePermille.";
      }
    ];

    systemd.services."${config.networking.hostName}-traffic-shaping" = {
      enable = true;
      description = "Traffic shaping for ${config.networking.hostName}";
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

        ${lib.optionalString (cfg.internetInterface != null) (
          setupInterfaceSmoothing cfg.internetInterface cfg.internetRate
        )}

        ${lib.concatMapStringsSep "\n" setupTunnelShaping cfg.tunnels}

        ${lib.optionalString (cfg.peerTrunkInterface != null) ''
          ${setupPeerHtb cfg.peerTrunkInterface "1" "root" cfg.peerTrunkAggregateRateMbit}
          ${vlanTxFilters}
        ''}
      '';
      preStop = trafficShapingCleanup;
    };
  };
}
