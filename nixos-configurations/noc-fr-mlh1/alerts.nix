{ lib, pkgs, ... }:
let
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
  # Alerts on Discord. What is watched is listed in alerts.py. If all of Mulhouse is cut
  # off they only leave once it is back: something elsewhere must watch Mulhouse.
  systemd.services.alerts = {
    description = "Alert Discord about routers, BGP sessions, links and the website";
    wantedBy = [ "multi-user.target" ];
    wants = [ "network-online.target" ];
    after = [ "network-online.target" ];
    path = [ pkgs.fping ];
    serviceConfig = {
      ExecStart = "${pkgs.python3}/bin/python3 ${scripts}/alerts.py %d/webhook";
      LoadCredential = "webhook:/run/secrets/discord_webhook";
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
