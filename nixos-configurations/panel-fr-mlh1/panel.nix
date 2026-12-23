{ config, pkgs, ... }:
let
  url = "panel.tekitup.net";
in
{
  # What the students use instead of Proxmox: https://github.com/sebastianflint/pve-panel
  # The admin pages only listen on the machine itself:
  #   ssh -L 3001:localhost:3001 alarsan68@191.96.88.69, then http://localhost:3001
  systemd.services.pve-panel = {
    description = "Panel of the student VMs";
    wantedBy = [ "multi-user.target" ];
    wants = [ "network-online.target" ];
    after = [ "network-online.target" ];
    environment = {
      NODE_ENV = "production";
      HOST = "127.0.0.1";
      ADMIN_HOST = "127.0.0.1";
      DB_PATH = "/var/lib/pve-panel/panel.db";
      PANEL_NAME = "TekitUp";
      PANEL_PUBLIC_URL = "https://${url}";
      # The rights of this token are the real limit of what the panel can do: see, start,
      # stop, console and snapshots, on the pool below. Terraform creates and deletes the VMs.
      PVE_URL = "https://pve.tekitup.net";
      PVE_TOKEN_ID = "panel@pve!panel";
      PVE_POOL = "customers";
      INITIAL_ADMIN_EMAIL = "noc@tekitup.net";
      INITIAL_ADMIN_REQUIRE_2FA = "true";
    };
    serviceConfig = {
      ExecStart = "${pkgs.callPackage ./package.nix { }}/bin/pve-panel";
      # JWT_SECRET, PVE_TOKEN_SECRET and INITIAL_ADMIN_PASSWORD.
      EnvironmentFile = config.sops.secrets."panel.env".path;
      User = "pve-panel";
      StateDirectory = "pve-panel";
      StateDirectoryMode = "0700";
      WorkingDirectory = "/var/lib/pve-panel";
      UMask = "0077";
      Restart = "always";
      RestartSec = 5;
      CapabilityBoundingSet = "";
      NoNewPrivileges = true;
      LockPersonality = true;
      PrivateDevices = true;
      PrivateTmp = true;
      ProtectClock = true;
      ProtectControlGroups = true;
      ProtectHome = true;
      ProtectKernelLogs = true;
      ProtectKernelModules = true;
      ProtectKernelTunables = true;
      ProtectProc = "invisible";
      ProtectSystem = "strict";
      RestrictAddressFamilies = [
        "AF_INET"
        "AF_INET6"
        "AF_UNIX"
      ];
      RestrictNamespaces = true;
      RestrictSUIDSGID = true;
      SystemCallArchitectures = "native";
    };
  };

  users.users.pve-panel = {
    isSystemUser = true;
    group = "pve-panel";
  };
  users.groups.pve-panel = { };

  sops.secrets."panel.env" = {
    sopsFile = ../../secrets/panel-fr-mlh1/panel.env;
    format = "dotenv";
    restartUnits = [ "pve-panel.service" ];
  };

  services.nginx = {
    enable = true;
    recommendedTlsSettings = true;
    virtualHosts.${url} = {
      enableACME = true;
      forceSSL = true;
      locations."/" = {
        proxyPass = "http://127.0.0.1:3000";
        proxyWebsockets = true;
        # The panel believes the first address of X-Forwarded-For. Send only the real one,
        # or a visitor could change it at each try and guess passwords without limit.
        extraConfig = ''
          proxy_set_header Host $host;
          proxy_set_header X-Forwarded-For $remote_addr;
          proxy_set_header X-Forwarded-Proto $scheme;
          proxy_read_timeout 1h; # an idle console stays open
        '';
      };
    };
  };

  security.acme = {
    acceptTerms = true;
    defaults.email = "noc@tekitup.net";
  };

  networking.firewall.allowedTCPPorts = [
    80
    443
  ];

  environment.persistence."/persist".directories = [
    "/var/lib/acme"
    {
      directory = "/var/lib/pve-panel";
      user = "pve-panel";
      group = "pve-panel";
      mode = "0700";
    }
  ];
}
