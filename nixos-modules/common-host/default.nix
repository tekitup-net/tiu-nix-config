{
  inputs,
  pkgs,
  config,
  lib,
  ...
}:
let
  cfg = config.tiu.commonHost;
  fail2banPrefix = pkgs.callPackage ./fail2ban-nftables-prefix.nix { };
  fail2banPrefixHelper = pkgs.runCommand "fail2ban-nft-prefix" { } ''
    mkdir -p $out/bin
    { echo '#!${pkgs.fail2ban}/bin/fail2ban-python'; cat ${fail2banPrefix}/nftables-prefix.py; echo; } > $out/bin/fail2ban-nft-prefix
    chmod +x $out/bin/fail2ban-nft-prefix
  '';
  fail2banWithPrefixAction = pkgs.symlinkJoin {
    name = "fail2ban-with-prefix-action";
    paths = [
      pkgs.fail2ban
      fail2banPrefixHelper
    ];
    postBuild = ''
      install -Dm0444 ${fail2banPrefix}/nftables-prefix.conf \
        "$out/etc/fail2ban/action.d/nftables-prefix.conf"
      rm "$out/etc/fail2ban/filter.d/sshd.conf"
      substitute ${pkgs.fail2ban}/etc/fail2ban/filter.d/sshd.conf \
        "$out/etc/fail2ban/filter.d/sshd.conf" \
        --replace-fail \
        "journalmatch = _SYSTEMD_UNIT=sshd.service + _COMM=sshd" \
        "journalmatch = _SYSTEMD_UNIT=sshd.service + _COMM=sshd + _COMM=sshd-session"
    '';
  };
in
{
  imports = [
    ./ssh-limits.nix
    inputs.sops-nix.nixosModules.sops
    inputs.disko.nixosModules.disko
    inputs.srvos.nixosModules.server
    inputs.srvos.nixosModules.mixins-terminfo
    inputs.srvos.nixosModules.mixins-nix-experimental
    inputs.srvos.nixosModules.mixins-trusted-nix-caches
    inputs.self.nixosModules.impermanence
    inputs.self.nixosModules."conntrack-watch"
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

    fail2banIgnoreIP = lib.mkOption {
      type = lib.types.listOf lib.types.str;
      default = [
        "82.65.138.197/32"
        "89.234.141.44/32"
        "176.136.54.137/32"
        "185.118.92.233/32"
        # Transit addresses selected by the default-table VRF leak routes. These
        # keep router-to-router management reachable even while BIRD is down.
        "10.66.86.17/32"
        "94.176.160.189/32"
        "194.28.99.203/32"
        "191.96.88.0/29"
        # fr-mrs1, as its hoster's NAT shows it.
        "163.5.10.44/32"
        "191.96.88.64/32"
        # 2a00:ab80:1001:100::/64 through 2a00:ab80:1001:10f::/64.
        "2a00:ab80:1001:100::/60"
        "2a00:5881:8100:100::2b/128"
        # 2a01:e0a:cae:d180::/64 through 2a01:e0a:cae:d187::/64.
        "2a01:e0a:cae:d180::/61"
        # 2001:861:4f44:cde0::/64 through 2001:861:4f44:cde3::/64.
        "2001:861:4f44:cde0::/62"
        "2001:861:4f46:24b0::17/128"
        "2a0c:b640:10::203/128"
        "2a0c:b641:14f:ffff:176:160:190:11/128"
        "2a0c:b641:890:ffff::/64"
        "2a0c:b641:891:ffff::1/128"
      ];
      description = "Trusted router addresses that Fail2ban must never ban.";
    };
  };

  config = {
    hardware.facter.reportPath = cfg.facterReportPath;

    tiu.conntrackWatch.enable = true;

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
          name = "github";
          url = "https://github.com/tekitup-net/tiu-nix-config.git";
        }
      ];
      # A commit is deployed only when one of us two signed it: without this, whoever can write to the repository
      # on GitHub is root on every machine. A commit made on the website of GitHub is not signed by us: refused too.
      # The key of vmbr0 ends on 10 October 2027: its new copy must be here before, in a commit signed in time.
      gpgPublicKeyPaths = [ "${./commit-signers/vmbr0.asc}" ];
      sshAllowedSignersPath = "${./commit-signers/allowed_signers}";
    };

    environment.systemPackages = [
      pkgs.mtr
      pkgs.tcpdump
      pkgs.traceroute
      pkgs.whois
    ];

    environment.persistence."/persist".directories = [
      "/var/lib/comin"
      "/var/lib/fail2ban"
    ];

    boot = {
      initrd.systemd.enable = true;
      kernelPackages = pkgs.linuxPackages_latest;
      kernel.sysctl = {
        "net.core.rmem_max" = 67108864;
        "net.core.rmem_default" = 67108864;
        "net.ipv4.conf.default.rp_filter" = 0;
        "net.ipv4.conf.all.rp_filter" = 0;
        "net.ipv4.conf.*.rp_filter" = 0;
        # Let unbound sockets (sshd, BIND) answer traffic arriving on a VRF slave.
        "net.ipv4.tcp_l3mdev_accept" = 1;
        "net.ipv4.udp_l3mdev_accept" = 1;
        "net.ipv4.raw_l3mdev_accept" = 1;
        # Floods and scans crossing the routers used to fill the default 65536-entry table
        # and drop every new flow, with established TCP entries lingering 5 days.
        "net.netfilter.nf_conntrack_max" = 524288;
        "net.netfilter.nf_conntrack_buckets" = 65536;
        "net.netfilter.nf_conntrack_tcp_timeout_established" = 3600;
        # A scan from four hosts held ~200k unanswered SYNs for the default 120 s
        # and pushed the table to 88% (2026-10-15 20:00-22:36 UTC). Nothing filters
        # or translates transit traffic, so an expired entry costs nothing.
        "net.netfilter.nf_conntrack_tcp_timeout_syn_sent" = 20;
        # The hosts share storage with nightly backups of other VMs; reading pages
        # back from swap on that saturated disk stalled mlh1 (2026-10-22/23).
        "vm.swappiness" = 10;
      };
      # systemd-sysctl only sees net.netfilter.* once nf_conntrack is loaded.
      kernelModules = [ "nf_conntrack" ];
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
        # BGP: only on the machines that speak it.
        allowedTCPPorts = lib.optional config.services.bird.enable 179;
      };
    };

    services = {
      fail2ban = {
        enable = true;
        package = fail2banWithPrefixAction;
        bantime = "1h";
        ignoreIP = cfg.fail2banIgnoreIP;
        maxretry = 5;
        bantime-increment = {
          enable = true;
          rndtime = "10m";
          maxtime = "7d";
        };
        jails.sshd.settings = {
          action = "nftables-prefix[port=22, threshold=256, max_exact=65536, max_prefix=4096, max_state=262144]";
          mode = "aggressive";
          findtime = "10m";
        };
      };

      openssh = {
        startWhenNeeded = true;
        hostKeys = [
          {
            inherit (config.sops.secrets.ssh_host_key) path;
            type = "ed25519";
          }
        ];
      };
    };

    system.stateVersion = "25.11";
  };
}
