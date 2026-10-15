{
  config,
  lib,
  pkgs,
  ...
}:
let
  cfg = config.tiu.conntrackWatch;

  watchCommand = pkgs.writeShellApplication {
    name = "tiu-conntrack-watch";
    runtimeInputs = [
      pkgs.conntrack-tools
      pkgs.coreutils
      pkgs.gawk
    ];
    text = ''
      count=$(cat /proc/sys/net/netfilter/nf_conntrack_count)
      max=$(cat /proc/sys/net/netfilter/nf_conntrack_max)
      percent=$((count * 100 / max))
      if [ "$percent" -lt ${toString cfg.thresholdPercent} ]; then
        exit 0
      fi

      dump=$(mktemp)
      trap 'rm -f "$dump" "$dump.flows"' EXIT
      conntrack -L -f ipv4 >"$dump" 2>/dev/null || true
      conntrack -L -f ipv6 >>"$dump" 2>/dev/null || true

      echo "conntrack at $percent% ($count/$max), $(grep -c UNREPLIED "$dump" || true) unreplied"

      # Original-direction fields only: the first src=, dst= and dport= of a line.
      awk '{
        s = d = p = ""
        for (i = 1; i <= NF; i++) {
          if (s == "" && $i ~ /^src=/) s = substr($i, 5)
          else if (d == "" && $i ~ /^dst=/) d = substr($i, 5)
          else if (p == "" && $i ~ /^dport=/) p = substr($i, 7)
        }
        print s, d, $1 "/" (p == "" ? "-" : p)
      }' "$dump" >"$dump.flows"

      report() {
        echo "top ${toString cfg.topCount} $1:"
        # awk keeps reading past the top entries: head would SIGPIPE sort under pipefail.
        awk -v field="$2" '{ print $field }' "$dump.flows" | sort | uniq -c | sort -rn \
          | awk -v n=${toString cfg.topCount} 'NR <= n { printf "  %8d %s\n", $1, $2 }'
      }
      report sources 1
      report destinations 2
      report protocol/dport 3
    '';
  };
in
{
  options.tiu.conntrackWatch = {
    enable = lib.mkEnableOption "logging of the busiest flows when the conntrack table fills up";

    thresholdPercent = lib.mkOption {
      type = lib.types.ints.between 1 100;
      default = 70;
      description = "Table fill level, in percent of nf_conntrack_max, from which a report is logged.";
    };

    topCount = lib.mkOption {
      type = lib.types.ints.positive;
      default = 10;
      description = "Number of sources, destinations and protocol/port pairs listed per report.";
    };

    interval = lib.mkOption {
      type = lib.types.str;
      default = "1min";
      description = "Interval between checks, expressed as a systemd time span.";
    };
  };

  config = lib.mkIf cfg.enable {
    systemd.services.tiu-conntrack-watch = {
      description = "Log the busiest conntrack flows when the table fills up";

      serviceConfig = {
        Type = "oneshot";
        ExecStart = lib.getExe watchCommand;
        Nice = 19;
        IOSchedulingClass = "idle";
        CapabilityBoundingSet = [ "CAP_NET_ADMIN" ];
        LockPersonality = true;
        MemoryDenyWriteExecute = true;
        NoNewPrivileges = true;
        PrivateTmp = true;
        ProtectControlGroups = true;
        ProtectHome = true;
        ProtectKernelModules = true;
        ProtectSystem = "strict";
        RestrictAddressFamilies = [
          "AF_NETLINK"
          "AF_UNIX"
        ];
        RestrictSUIDSGID = true;
      };
    };

    systemd.timers.tiu-conntrack-watch = {
      description = "Check the conntrack fill level every ${cfg.interval}";
      wantedBy = [ "timers.target" ];

      timerConfig = {
        Unit = "tiu-conntrack-watch.service";
        OnBootSec = cfg.interval;
        OnUnitActiveSec = cfg.interval;
        AccuracySec = "1s";
      };
    };
  };
}
