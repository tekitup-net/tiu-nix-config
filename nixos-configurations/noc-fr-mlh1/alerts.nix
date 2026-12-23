{
  config,
  lib,
  pkgs,
  ...
}:
let
  onlyMulhouse = config.tiu.alerts.onlyMulhouse;
  # weathermap.py too: it knows the links and reads the counters.
  scripts = lib.fileset.toSource {
    root = ./.;
    fileset = lib.fileset.unions [
      ./alerts.py
      ./weathermap.py
    ];
  };
in
{
  options.tiu.alerts.onlyMulhouse = lib.mkEnableOption "only watching Mulhouse, from outside, and ringing phones";

  # Alerts on Discord, the worst also on iPhones through Bark. What is watched is listed in
  # alerts.py. If all of Mulhouse is cut off the NOC can tell nobody: de-dus1 does.
  config.systemd.services.alerts = {
    description = "Alert about what is down";
    wantedBy = [ "multi-user.target" ];
    wants = [ "network-online.target" ];
    after = [ "network-online.target" ];
    path = [ pkgs.fping ];
    serviceConfig = {
      ExecStart = "${pkgs.python3}/bin/python3 ${scripts}/alerts.py ${
        if onlyMulhouse then "--watch-mulhouse" else "%d/webhook"
      } %d/keys";
      LoadCredential = [
        "keys:/run/secrets/bark_keys"
      ]
      ++ lib.optional (!onlyMulhouse) "webhook:/run/secrets/discord_webhook";
      DynamicUser = true;
      Restart = "always";
      RestartSec = 10;
      ProtectSystem = "strict";
      ProtectHome = true;
      NoNewPrivileges = true;
      CapabilityBoundingSet = "";
      MemoryMax = "200M";
    };
  };
}
