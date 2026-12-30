{ pkgs, ... }:
{
  # A page with the traffic of each backbone link, redrawn every minute. The routers
  # and links are listed in weathermap.py; the routers need the link-counters module.
  systemd.services.weathermap = {
    description = "Draw the backbone weathermap";
    wantedBy = [ "multi-user.target" ];
    wants = [ "network-online.target" ];
    after = [ "network-online.target" ];
    serviceConfig = {
      ExecStart = "${pkgs.python3Minimal}/bin/python3 -I ${pkgs.callPackage ./source.nix { }}/weathermap.py /run/weathermap";
      User = "weathermap";
      Restart = "always";
      RestartSec = 10;
      RuntimeDirectory = "weathermap";
      RuntimeDirectoryPreserve = true;
      ProtectSystem = "strict";
      ProtectHome = true;
      PrivateTmp = true;
      NoNewPrivileges = true;
      CapabilityBoundingSet = "";
      RestrictAddressFamilies = [ "AF_INET" ];
      MemoryMax = "200M";
    };
  };
  users.users.weathermap = {
    isSystemUser = true;
    group = "weathermap";
  };
  users.groups.weathermap = { };

  services.nginx.virtualHosts.weathermap = {
    serverName = "weathermap.tekitup.net";
    enableACME = true;
    forceSSL = true;
    root = "/run/weathermap";
    extraConfig = "add_header Cache-Control no-cache;";
  };
}
