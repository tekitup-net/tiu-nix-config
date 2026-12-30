{
  config,
  lib,
  pkgs,
  ...
}:
let
  secrets = [
    "pve_token"
    "ssh_key"
  ];
in
{
  # The README of the service uses it to find whose an address was, for an abuse report.
  environment.systemPackages = [ pkgs.sqlite ];

  # Creates and reinstalls the VMs of the students, see https://github.com/tekitup-net/provision.
  systemd.services.provision = {
    description = "VMs of the TekitUp students";
    wantedBy = [ "multi-user.target" ];
    wants = [ "network-online.target" ];
    after = [ "network-online.target" ];
    path = [ pkgs.openssh ];
    # Who has which VM and addresses. Without it, the service must not even start.
    unitConfig.ConditionPathExists = "/var/lib/provision/infra.db";
    environment.PVE_CA = "${./pve-ca.pem}";
    serviceConfig = {
      # Python runs the __main__.py of this folder, and finds the other files next to it.
      ExecStart = "${pkgs.python3}/bin/python3 -I -u ${pkgs.callPackage ./source.nix { }}/provision";
      LoadCredential = map (name: "${name}:${config.sops.secrets.${name}.path}") secrets;
      User = "provision";
      StateDirectory = "provision";
      StateDirectoryMode = "0700";
      UMask = "0077";
      Restart = "always";
      RestartSec = 30;
      CapabilityBoundingSet = "";
      NoNewPrivileges = true;
      LockPersonality = true;
      MemoryDenyWriteExecute = true;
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

  users.users.provision = {
    isSystemUser = true;
    group = "provision";
  };
  users.groups.provision = { };

  # pve_token: "provision@pve!provision=...".
  sops.secrets = lib.genAttrs secrets (_: {
    sopsFile = ../../secrets/provision-fr-mlh1/provision.yaml;
    restartUnits = [ "provision.service" ];
  });

  programs.ssh.knownHosts.panel-fr-mlh1 = {
    hostNames = [ "191.96.88.69" ];
    publicKey = "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIIVFMk7GI/ix+xdYl1D2rGfE8By00MdZrN5BeRcCSEt9";
  };

  environment.persistence."/persist".directories = [
    {
      directory = "/var/lib/provision";
      user = "provision";
      group = "provision";
      mode = "0700";
    }
  ];
}
