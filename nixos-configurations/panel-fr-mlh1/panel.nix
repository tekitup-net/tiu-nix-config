{
  config,
  lib,
  pkgs,
  ...
}:
let
  url = "panel.tekitup.net";
  # What nginx adds for the panel, for the students and for the admins alike.
  site = port: {
    enableACME = true;
    forceSSL = true;
    # A browser that came once never tries plain HTTP again.
    extraConfig = ''
      add_header Strict-Transport-Security "max-age=31536000" always;
    '';
    locations."/" = {
      proxyPass = "http://127.0.0.1:${toString port}";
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
in
{
  # The README of tekitup-net/provision uses it to find whose an address was, for an abuse report.
  environment.systemPackages = [ pkgs.sqlite ];

  # What the members use instead of Proxmox, our own panel: https://github.com/tekitup-net/pve-panel
  # The admin pages are at https://admin.panel.tekitup.net, behind nginx like the pages of the students:
  # an admin needs no SSH account on this machine. Every admin signs in with a second factor.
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
      BRANDING_DIR = pkgs.linkFarm "panel-branding" {
        "logo.png" = "${pkgs.callPackage ../web-fr-mlh1/source.nix { }}/site/assets/favicon.png";
      };
      PANEL_PUBLIC_URL = "https://${url}";
      ADMIN_PUBLIC_URL = "https://admin.${url}"; # passkeys are tied to this name
      ADMIN_REQUIRE_2FA = "true"; # whoever made the account of the admin
      # Websites: a name under this domain for a server. gateway-fr-mlh1 follows the names, and only it reads their list.
      SITES_DOMAIN = "app.tekitup.fr"; # not tekitup.fr itself: its direct names stay ours
      SITES_GATEWAY = "2a0c:b641:891:205::2";
      PORTS_HOST = "191.96.88.70"; # Ports: a port of this address of the gateway for a port of a server
      SUPPORT_EMAIL = "support@tekitup.net"; # Support requests: who gets an email when a person writes one
      # The rights of this token are the real limit of what the panel can do: see, start,
      # stop, console and snapshots, on the pool "customers". provision-fr-mlh1 creates and deletes the VMs.
      PVE_URL = "https://10.30.10.212:8006"; # HV-MUL-TIU-ISLAND, it answers for the whole cluster
      PVE_CA_FILE = "${../provision-fr-mlh1/pve-ca.pem}";
      PVE_TOKEN_ID = "panel@pve!panel";
      INITIAL_ADMIN_EMAIL = "noc@tekitup.net";
      INITIAL_ADMIN_REQUIRE_2FA = "true";
      # The students sign in with the Microsoft application that Proxmox uses, from the
      # directory of Epitech only. Microsoft does not say that an address is verified: the
      # directory and the domain below are what makes it safe.
      OIDC_ENABLED = "true";
      # An admin signs in with Microsoft too, if an admin gave these rights to the account of that person:
      # nobody gets an account on the admin pages by signing in. The code of the panel is asked after Microsoft.
      OIDC_PORTALS = "customer,admin";
      OIDC_ISSUER = "https://login.microsoftonline.com/901cb4ca-b862-4029-9306-e5cd0f6d9f86/v2.0";
      OIDC_CLIENT_ID = "8bcc9da8-98cb-4c63-82f7-d60f5f496831";
      OIDC_BUTTON_LABEL = "Sign in with Microsoft";
      OIDC_ALLOWED_DOMAINS = "epitech.eu";
      OIDC_REQUIRE_VERIFIED_EMAIL = "false";
      # Anyone at Epitech gets an empty account. provision-fr-mlh1 only gives a VM to the list of members, tab Members of the admin pages.
      OIDC_AUTO_CREATE = "true";
      # For the people outside Epitech: an admin makes their account in the admin pages, with
      # two-factor authentication required, and adds their address to the list of members.
      PASSWORD_LOGIN_CUSTOMER = "true";
    };
    serviceConfig = {
      ExecStart = "${pkgs.callPackage ./package.nix { }}/bin/pve-panel";
      # JWT_SECRET, PVE_TOKEN_SECRET, INITIAL_ADMIN_PASSWORD and OIDC_CLIENT_SECRET.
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
    shell = pkgs.bash; # sshd needs one to run the command below
    openssh.authorizedKeys.keys = [
      "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIA0x2Z9frb4Y/tpj75+4G7/iiuzSskolZbyQ0TxJI/YC provision@provision-fr-mlh1"
    ];
  };
  users.groups.pve-panel = { };

  # provision-fr-mlh1 asks who has no VM and gives them one. Its key can do nothing else than the orders of this script,
  # which is in the repository of the panel, next to the tables it reads.
  services.openssh.extraConfig = lib.mkAfter ''
    Match User pve-panel
      ForceCommand ${pkgs.python3}/bin/python3 -I ${(pkgs.callPackage ./package.nix { }).src}/machines/provisioning.py
      DisableForwarding yes
      PermitTTY no
      PermitUserRC no
  '';

  sops.secrets."panel.env" = {
    sopsFile = ../../secrets/panel-fr-mlh1/panel.env;
    format = "dotenv";
    restartUnits = [ "pve-panel.service" ];
  };

  services.nginx = {
    enable = true;
    recommendedTlsSettings = true;
    virtualHosts.${url} = site 3000;
    virtualHosts."admin.${url}" = site 3001;
    # A name that is none of ours gets no answer. Without this, nginx gives it its first site in the alphabet: the
    # administration.
    virtualHosts."_" = {
      default = true;
      rejectSSL = true;
      locations."/".return = "444";
    };
    # The students used Proxmox itself before, at this address.
    virtualHosts."pve.tekitup.net" = {
      enableACME = true;
      forceSSL = true;
      globalRedirect = url;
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
