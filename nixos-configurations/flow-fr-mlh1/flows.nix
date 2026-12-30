{ pkgs, ... }:
let
  # nfdump opens the files: only root and the service can.
  flows = pkgs.writeShellApplication {
    name = "flows";
    runtimeInputs = [ pkgs.nfdump ];
    runtimeEnv.PYTHONTZPATH = "${pkgs.tzdata}/share/zoneinfo";
    text = ''exec ${pkgs.python3}/bin/python3 ${pkgs.callPackage ../noc-fr-mlh1/source.nix { }}/flows.py "$@"'';
  };
  hardening = {
    User = "flows";
    UMask = "0077";
    StateDirectory = "flows"; # also gives it to this user: at the installation, it belongs to root
    StateDirectoryMode = "0700";
    CapabilityBoundingSet = "";
    LockPersonality = true;
    MemoryDenyWriteExecute = true;
    NoNewPrivileges = true;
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
      "AF_UNIX"
    ];
    RestrictNamespaces = true;
    RestrictSUIDSGID = true;
    SystemCallArchitectures = "native";
  };
in
{
  # Keeps the NetFlow of OPNsense, to find the VM behind an abuse report: `flows --help`.
  systemd.services.flows = {
    description = "Connections of the student VMs, from OPNsense";
    wantedBy = [ "multi-user.target" ];
    environment.TZ = "UTC"; # the names of the files
    serviceConfig = hardening // {
      ExecStart = "${pkgs.nfdump}/bin/nfcapd -w /var/lib/flows -p 2055 -t 300 -z=bz2";
      Restart = "always";
      RestartSec = 5;
    };
  };

  # One year: what French law asks for the address and the port of a connection (article L. 34-1, II bis, 3° of the
  # "code des postes et des communications électroniques"). The oldest go first when the disk (50 GB) fills up:
  # bz2 makes a day 2.5 times smaller than lz4, about 55 MB at the end of 2026.
  systemd.services.flows-expire = {
    description = "Delete the connections older than one year";
    startAt = "hourly";
    environment.TZ = "UTC";
    serviceConfig = hardening // {
      Type = "oneshot";
      ExecStart = "${pkgs.nfdump}/bin/nfexpire -e /var/lib/flows -t 365d -s 40g";
    };
  };

  # Only OPNsense sends here.
  networking.firewall.extraInputRules = "ip saddr 10.30.70.254 udp dport 2055 accept";

  environment.systemPackages = [ flows ];

  users.users.flows = {
    isSystemUser = true;
    group = "flows";
  };
  users.groups.flows = { };

  environment.persistence."/persist".directories = [
    {
      directory = "/var/lib/flows";
      user = "flows";
      group = "flows";
      mode = "0700";
    }
  ];
}
