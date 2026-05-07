{
  config,
  pkgs,
  lib,
  ...
}:
let
  cfg = config.tiu.trafficShaping;

  shellArgs = lib.concatMapStringsSep " " lib.escapeShellArg;
  requiredTrafficShapingInterfaces = lib.filter (dev: dev != null) [
    cfg.internetInterface
    cfg.peerTrunkInterface
    cfg.tunnelInterface
  ];

  htbClassId = handle: classMinor: "${handle}:${classMinor}";
  localLeafQdisc = "cake diffserv4 triple-isolate overhead 72";
  # CAKE/fq_codel as HTB leaves can leak dropped SKBs on affected kernels.
  peerLeafQdisc = "pfifo limit 1000";

  setupPeerHtb =
    dev: handle: attachment:
    ''
      tc qdisc add dev ${lib.escapeShellArg dev} ${attachment} handle ${handle}: htb default ff
      tc class add dev ${lib.escapeShellArg dev} parent ${handle}: classid ${handle}:1 htb rate ${cfg.aggregateRate} ceil ${cfg.aggregateRate}
      tc class add dev ${lib.escapeShellArg dev} parent ${handle}:1 classid ${htbClassId handle "ff"} htb rate ${cfg.defaultRate} ceil ${cfg.aggregateRate} prio 7
      tc qdisc add dev ${lib.escapeShellArg dev} parent ${htbClassId handle "ff"} ${peerLeafQdisc}
    ''
    + lib.concatMapStringsSep "\n" (peer: ''
      tc class add dev ${lib.escapeShellArg dev} parent ${handle}:1 classid ${htbClassId handle peer.classMinor} htb rate ${peer.rate} ceil ${cfg.aggregateRate} prio ${toString peer.priority} quantum ${toString peer.quantumBytes}
      tc qdisc add dev ${lib.escapeShellArg dev} parent ${htbClassId handle peer.classMinor} ${peerLeafQdisc}
    '') cfg.peers;

  vlanTxFilters = lib.concatMapStringsSep "\n" (
    peer:
    lib.optionalString (peer.vlanId != null && peer.vlanFilterPriority != null) ''
      tc filter add dev ${lib.escapeShellArg cfg.peerTrunkInterface} parent 1: protocol 802.1Q prio ${toString peer.vlanFilterPriority} flower vlan_id ${toString peer.vlanId} classid ${htbClassId "1" peer.classMinor}
    ''
  ) cfg.peers;

  localPriorityFilters = dev: ''
    tc filter add dev ${lib.escapeShellArg dev} parent 1: protocol ip prio 1 flower src_ip ${cfg.localIPv4} classid 1:1
    tc filter add dev ${lib.escapeShellArg dev} parent 1: protocol ip prio 2 flower dst_ip ${cfg.localIPv4} classid 1:1
    tc filter add dev ${lib.escapeShellArg dev} parent 1: protocol ipv6 prio 101 flower src_ip ${cfg.localIPv6} classid 1:1
    tc filter add dev ${lib.escapeShellArg dev} parent 1: protocol ipv6 prio 102 flower dst_ip ${cfg.localIPv6} classid 1:1
    tc filter add dev ${lib.escapeShellArg dev} parent 1: protocol ipv6 prio 103 flower src_ip ${cfg.linkLocalIPv6} classid 1:1
    tc filter add dev ${lib.escapeShellArg dev} parent 1: protocol ipv6 prio 104 flower dst_ip ${cfg.linkLocalIPv6} classid 1:1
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
    ) cfg.tunnelPrefixFilters;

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
  options.tiu.trafficShaping = {
    enable = lib.mkEnableOption "traffic shaping service";

    aggregateRate = lib.mkOption { type = lib.types.str; };
    defaultRate = lib.mkOption { type = lib.types.str; };
    tunnelInterface = lib.mkOption { type = lib.types.str; };
    tunnelIpKey = lib.mkOption {
      type = lib.types.enum [
        "src_ip"
        "dst_ip"
      ];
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
    localIPv4 = lib.mkOption { type = lib.types.str; };
    localIPv6 = lib.mkOption { type = lib.types.str; };
    linkLocalIPv6 = lib.mkOption {
      type = lib.types.str;
      default = "fe80::/10";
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
            rate = lib.mkOption { type = lib.types.str; };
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

        ${setupTunnelShaping cfg.tunnelInterface cfg.tunnelIpKey}

        ${lib.optionalString (cfg.peerTrunkInterface != null) ''
          ${setupPeerHtb cfg.peerTrunkInterface "1" "root"}
          ${vlanTxFilters}
        ''}
      '';
      preStop = trafficShapingCleanup;
    };
  };
}
