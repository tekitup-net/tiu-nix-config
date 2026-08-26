{
  config,
  lib,
  pkgs,
  ...
}:
let
  cfg = config.tiu.periodicCurl;

  curlCommand = pkgs.writeShellApplication {
    name = "tiu-periodic-curl";
    runtimeInputs = [ pkgs.curl ];
    text = ''
      exec curl ${
        lib.escapeShellArgs (
          [
            "--fail"
            "--location"
            "--silent"
            "--show-error"
            "--max-time"
            (toString cfg.maxTimeSeconds)
            "--output"
            "/dev/null"
          ]
          ++ lib.optionals (cfg.interface != null) [
            "--interface"
            "if!${cfg.interface}"
          ]
          ++ cfg.extraArgs
          ++ [ cfg.url ]
        )
      }
    '';
  };
in
{
  options.tiu.periodicCurl = {
    enable = lib.mkEnableOption "periodic curl timer";

    url = lib.mkOption {
      type = lib.types.str;
      description = "URL or address to curl periodically.";
      example = "https://example.com/health";
    };

    interval = lib.mkOption {
      type = lib.types.str;
      default = "30s";
      description = "Interval between curl runs, expressed as a systemd time span.";
    };

    maxTimeSeconds = lib.mkOption {
      type = lib.types.ints.positive;
      default = 10;
      description = "Maximum number of seconds a single curl run may take.";
    };

    extraArgs = lib.mkOption {
      type = lib.types.listOf lib.types.str;
      default = [ ];
      description = "Additional arguments passed to curl before the target URL.";
    };

    interface = lib.mkOption {
      type = lib.types.nullOr lib.types.str;
      default = null;
      description = "Optional interface to which curl binds its outbound connection.";
    };
  };

  config = lib.mkIf cfg.enable {
    systemd.services.tiu-periodic-curl = {
      description = "Curl ${cfg.url}";
      wants = [ "network-online.target" ];
      after = [ "network-online.target" ];

      serviceConfig = {
        Type = "oneshot";
        ExecStart = lib.getExe curlCommand;
        DynamicUser = true;
        LockPersonality = true;
        MemoryDenyWriteExecute = true;
        NoNewPrivileges = true;
        PrivateTmp = true;
        ProtectControlGroups = true;
        ProtectHome = true;
        ProtectKernelModules = true;
        ProtectKernelTunables = true;
        ProtectSystem = "strict";
        RestrictAddressFamilies = [
          "AF_INET"
          "AF_INET6"
          "AF_UNIX"
        ];
        RestrictSUIDSGID = true;
      };
    };

    systemd.timers.tiu-periodic-curl = {
      description = "Curl ${cfg.url} every ${cfg.interval}";
      wantedBy = [ "timers.target" ];

      timerConfig = {
        Unit = "tiu-periodic-curl.service";
        OnBootSec = cfg.interval;
        OnUnitActiveSec = cfg.interval;
        AccuracySec = "1s";
        RandomizedDelaySec = "0s";
      };
    };
  };
}
