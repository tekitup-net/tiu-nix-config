{
  inputs,
  pkgs,
  config,
  lib,
  ...
}:
let
  cfg = config.tiu.commonHost;
in
{
  imports = [
    inputs.sops-nix.nixosModules.sops
    inputs.disko.nixosModules.disko
    inputs.srvos.nixosModules.server
    inputs.srvos.nixosModules.mixins-terminfo
    inputs.srvos.nixosModules.mixins-nix-experimental
    inputs.srvos.nixosModules.mixins-trusted-nix-caches
    inputs.self.nixosModules.impermanence
    inputs.self.nixosModules."periodic-curl"
    inputs.self.nixosModules.shell
    inputs.comin.nixosModules.comin
  ];

  options.tiu.commonHost = {
    hostName = lib.mkOption {
      type = lib.types.str;
      description = "Host name for this NixOS system.";
    };

    domain = lib.mkOption {
      type = lib.types.str;
      default = "tekitup.fr";
      description = "Shared DNS domain.";
    };

    facterReportPath = lib.mkOption {
      type = lib.types.path;
      description = "Path to the host facter report.";
    };

    secretFile = lib.mkOption {
      type = lib.types.path;
      description = "Host-specific SOPS secret file.";
    };

    authorizedKeys = lib.mkOption {
      type = lib.types.listOf lib.types.str;
      default = [
        "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIKoBEnt0UE86CL8VMzXukzpAgG4Qk0Sx9DBOv4BnVIIy alarsan68"
        "sk-ssh-ed25519@openssh.com AAAAGnNrLXNzaC1lZDI1NTE5QG9wZW5zc2guY29tAAAAIMnUlaku3VnrDbhErcWNdc5HlAKeW4MD1xGwNqv1gAy8AAAABHNzaDo= Yubikey 5CN Cles"
        "ssh-rsa AAAAB3NzaC1yc2EAAAADAQABAAACAQDF5Ti/vojxgZD0a50a7rsfEHvEBKfmuOltQbUisr0QN966RKJK422b8robGUzG/FJIi7oJVYkqN82xHOeez967d2MIrDRCRhk32n5Tc4HLkZYsD8zskY1Sg0ivyumuDprDccFI10JVNq2nDQInKRE95/Gdp+D35ndScQH62hQyHSrBB9Exgq/OUZx0gvb/olnzmmonPVQz/6JoMoQ+DuHkhlVY5e8bruQqsSfABpLyc1uOciEACBuvVjO+PtOgVyCGYOqN9lKnOKcfWCm96/rtobg9bKCK7oVgfju02cXfabxuiomoYr8wsjuSIAgbAm7Wu2JiFmFwL3z23C5AbKu/bZwPnvjxW/KahHs06vpbxqS20bLN9ROqt9vgY7sg3apBguAja03koYCEVWmOaB3vd5dU+mSjqjJlAlSBQLdWtFNOR12Pg0PjFQJqo4LnC2fxrhFvzVFuerHWSVGlU/MwI7cC1VkvfOFnEHnUlLMAzL9z90p8xfYJvPpQjCbALc85o0TaM/qm/n7ffp6sB9/MK8slszIasQVAst4mJjL6lKPDuN37fzi2YFzRbTor2ptxJbo+MhmfM0RETRb3AuI17tqjFn8/4j2+AaxD1lyG5j8vUnCtd0ZKuk907F19fLmKF7DQOGUIrtp47jEN0/zYLCQQeqQ6vEg+xVJQwjQc/Q== cardno:23_839_811"
      ];
      description = "SSH authorized keys for the primary user.";
    };
  };

  config = {
    hardware.facter.reportPath = cfg.facterReportPath;

    sops = {
      age.keyFile = "/nix/persist/sops-nix-key.txt";
      defaultSopsFile = ../../secrets/common.yaml;
      secrets = {
        ssh_host_key.sopsFile = cfg.secretFile;
        passwd_alarsan68 = {
          sopsFile = cfg.secretFile;
          neededForUsers = true;
        };
      };
    };

    services.comin = {
      enable = true;
      remotes = [
        {
          name = "origin";
          url = "https://git.sr.ht/~albertlarsan68/tiu-nix-config";
        }
      ];
    };

    environment.systemPackages = [
      pkgs.mtr
      pkgs.tcpdump
      pkgs.traceroute
      pkgs.whois
    ];

    environment.persistence."/persist".directories = [
      "/var/lib/comin"
    ];

    boot = {
      initrd.systemd.enable = true;
      kernelPackages = pkgs.linuxPackages_latest;
      kernel.sysctl = {
        "net.core.rmem_max" = 67108864;
        "net.core.rmem_default" = 67108864;
        "net.ipv4.conf.default.rp_filter" = 0;
      };
      kernelParams = [
        "zswap.enabled=1"
        "zswap.zpool=zsmalloc"
        "zswap.compressor=zstd"
      ];
    };

    fileSystems."/persist".neededForBoot = true;
    fileSystems."/var/log".neededForBoot = true;

    system.nixos-init.enable = true;
    services.userborn.enable = true;
    system.etc.overlay.enable = true;

    nix.settings.auto-optimise-store = true;
    nix.daemonCPUSchedPolicy = "batch";
    services.qemuGuest.enable = true;
    srvos.boot.consoles = [ "tty0" ];

    users.mutableUsers = false;
    users.users.alarsan68 = {
      openssh.authorizedKeys.keys = cfg.authorizedKeys;
      linger = true;
      isNormalUser = true;
      extraGroups = [
        "wheel"
        "bird"
      ];
      description = "Albert Larsan";
      hashedPasswordFile = config.sops.secrets.passwd_alarsan68.path;
    };

    networking = {
      useNetworkd = true;
      inherit (cfg) hostName domain;
      networkmanager.enable = false;
      enableIPv6 = true;
      nftables.enable = true;
      useDHCP = false;
      firewall = {
        rejectPackets = true;
        # checkReversePath = "loose";
        checkReversePath = false;
        allowedTCPPorts = [
          179
        ];
      };
    };

    services.openssh = {
      startWhenNeeded = true;
      hostKeys = [
        {
          inherit (config.sops.secrets.ssh_host_key) path;
          type = "ed25519";
        }
      ];
    };

    system.stateVersion = "25.11";
  };
}
