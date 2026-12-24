{ pkgs, ... }:
let
  # nfdump opens the files: only root and the service can.
  flows = pkgs.writeShellApplication {
    name = "flows";
    runtimeInputs = [ pkgs.nfdump ];
    runtimeEnv.PYTHONTZPATH = "${pkgs.tzdata}/share/zoneinfo";
    text = ''exec ${pkgs.python3}/bin/python3 ${./flows.py} "$@"'';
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
  # Keeps the NetFlow of OPNsense, to find the VM behind an abuse report. See README.md.
  systemd.services.flows = {
    description = "Connections of the student VMs, from OPNsense";
    wantedBy = [ "multi-user.target" ];
    environment.TZ = "UTC"; # the names of the files
    serviceConfig = hardening // {
      ExecStart = "${pkgs.nfdump}/bin/nfcapd -w /var/lib/flows -p 2055 -t 300 -z=lz4";
      Restart = "always";
      RestartSec = 5;
    };
  };

  # Three months at most, and the oldest go first when the disk (50 GB) fills up.
  systemd.services.flows-expire = {
    description = "Delete the connections older than three months";
    startAt = "hourly";
    environment.TZ = "UTC";
    serviceConfig = hardening // {
      Type = "oneshot";
      ExecStart = "${pkgs.nfdump}/bin/nfexpire -e /var/lib/flows -t 90d -s 35g";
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
