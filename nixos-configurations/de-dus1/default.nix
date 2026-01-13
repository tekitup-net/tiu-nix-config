{
  inputs,
  pkgs,
  config,
  ...
}:
{
  imports = [
    inputs.sops-nix.nixosModules.sops
    inputs.disko.nixosModules.disko
    inputs.self.diskoConfigurations.de-dus1
    inputs.srvos.nixosModules.server
    inputs.srvos.nixosModules.mixins-terminfo
    inputs.srvos.nixosModules.mixins-nix-experimental
    inputs.srvos.nixosModules.mixins-trusted-nix-caches
    inputs.self.nixosModules.impermanence
    inputs.comin.nixosModules.comin
  ];
  hardware.facter.reportPath = ./facter.json;
  sops = {
    age.keyFile = "/nix/persist/sops-nix-key.txt";
    defaultSopsFile = ../../secrets/common.yaml;
    secrets = {
      ssh_host_key = {
        sopsFile = ../../secrets/de-dus1/secrets.yaml;
      };
      wg_key = {
        sopsFile = ../../secrets/de-dus1/secrets.yaml;
      };
      passwd_alarsan68 = {
        sopsFile = ../../secrets/de-dus1/secrets.yaml;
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

  environment.persistence."/persist" = {
    directories = [
      "/var/lib/comin"
    ];
  };

  boot.initrd.systemd.enable = true;
  boot.kernelPackages = pkgs.linuxPackages_latest;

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
    openssh.authorizedKeys.keys = [
      "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIKoBEnt0UE86CL8VMzXukzpAgG4Qk0Sx9DBOv4BnVIIy alarsan68"
      "sk-ssh-ed25519@openssh.com AAAAGnNrLXNzaC1lZDI1NTE5QG9wZW5zc2guY29tAAAAIMnUlaku3VnrDbhErcWNdc5HlAKeW4MD1xGwNqv1gAy8AAAABHNzaDo= Yubikey 5CN Cles"
      "ssh-rsa AAAAB3NzaC1yc2EAAAADAQABAAACAQDF5Ti/vojxgZD0a50a7rsfEHvEBKfmuOltQbUisr0QN966RKJK422b8robGUzG/FJIi7oJVYkqN82xHOeez967d2MIrDRCRhk32n5Tc4HLkZYsD8zskY1Sg0ivyumuDprDccFI10JVNq2nDQInKRE95/Gdp+D35ndScQH62hQyHSrBB9Exgq/OUZx0gvb/olnzmmonPVQz/6JoMoQ+DuHkhlVY5e8bruQqsSfABpLyc1uOciEACBuvVjO+PtOgVyCGYOqN9lKnOKcfWCm96/rtobg9bKCK7oVgfju02cXfabxuiomoYr8wsjuSIAgbAm7Wu2JiFmFwL3z23C5AbKu/bZwPnvjxW/KahHs06vpbxqS20bLN9ROqt9vgY7sg3apBguAja03koYCEVWmOaB3vd5dU+mSjqjJlAlSBQLdWtFNOR12Pg0PjFQJqo4LnC2fxrhFvzVFuerHWSVGlU/MwI7cC1VkvfOFnEHnUlLMAzL9z90p8xfYJvPpQjCbALc85o0TaM/qm/n7ffp6sB9/MK8slszIasQVAst4mJjL6lKPDuN37fzi2YFzRbTor2ptxJbo+MhmfM0RETRb3AuI17tqjFn8/4j2+AaxD1lyG5j8vUnCtd0ZKuk907F19fLmKF7DQOGUIrtp47jEN0/zYLCQQeqQ6vEg+xVJQwjQc/Q== cardno:23_839_811"
    ];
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
    hostName = "de-dus1";
    domain = "al68infra.fr";
    networkmanager.enable = false;
    enableIPv6 = true;
    nftables.enable = true;
    useDHCP = false;
    firewall = {
      checkReversePath = "loose";
      allowedUDPPorts = [
        30000
        30001
        30002
      ];
      allowedTCPPorts = [
        179
      ];
    };
    interfaces = {
      "lo" = {
        useDHCP = false;
        ipv6 = {
          addresses = [
            {
              address = "2a0c:b641:890:ffff::1";
              prefixLength = 128;
            }
          ];
        };
      };
      "ens18" = {
        useDHCP = false;
        ipv6 = {
          addresses = [
            {
              address = "2a0c:b640:10::2:49";
              prefixLength = 112;
            }
          ];
        };
      };
      "ens19" = {
        useDHCP = false;
        ipv6 = {
          addresses = [
            {
              address = "2a0c:b641:870::31";
              prefixLength = 112;
            }
          ];
        };
      };
      "ens20" = {
        useDHCP = false;
        ipv4 = {
          addresses = [
            {
              address = "185.1.155.74";
              prefixLength = 24;
            }
          ];
        };
        ipv6 = {
          addresses = [
            {
              address = "2a0c:b641:701::a5:20:8674:1";
              prefixLength = 64;
            }
          ];
        };
      };
    };
    wireguard = {
      enable = true;
      interfaces = {
        "wg0" = {
          allowedIPsAsRoutes = true;
          dynamicEndpointRefreshSeconds = 3600;
          listenPort = 30000;
          ips = [
            "192.168.127.2/30"
          ];
          peers = [
            {
              allowedIPs = [
                "0.0.0.0/0"
              ];
              name = "balsa-relic.al68infra.fr";
              endpoint = "[2001:861:4f44:cde0::10]:30000";
              persistentKeepalive = 25;
              publicKey = "QYzkatBqLZXTG2mr0SGY8p5xoEgJS5THLPcbtfv000A=";
            }
          ];
          privateKeyFile = config.sops.secrets.wg_key.path;
        };
        "wg1" = {
          allowedIPsAsRoutes = true;
          dynamicEndpointRefreshSeconds = 3600;
          listenPort = 30001;
          ips = [
            "fe80::1234:5678/64"
          ];
          peers = [
            {
              allowedIPs = [
                "2a0c:b641:891::/48"
                "2a0c:b641:890:eeee::1/128"
              ];
              name = "FW-MUL-TIU-OPNSENSE";
              # endpoint = "[2001:861:4f44:cde0::10]:30001";
              persistentKeepalive = 25;
              publicKey = "vEY6DnZ9mMjzbxDgWTnsUmeN15kEyUQiuMvpzafB7iw=";
            }
          ];
          privateKeyFile = config.sops.secrets.wg_key.path;
        };
        "wg2" = {
          allowedIPsAsRoutes = true;
          dynamicEndpointRefreshSeconds = 3600;
          listenPort = 30002;
          ips = [
            "fe80::1234:5678/64"
          ];
          peers = [
            {
              allowedIPs = [
                "2a0c:b641:892::/48"
                "2a0c:b641:890:eeee::2/128"
              ];
              name = "pfsense-vmbr0";
              # endpoint = "[2001:861:4f44:cde0::10]:30001";
              persistentKeepalive = 25;
              publicKey = "K60Jlq8NaPMt/letJn50ZS2p0mNXJYLXPwuF8yxc4mY=";
            }
          ];
          privateKeyFile = config.sops.secrets.wg_key.path;
        };
      };
    };

  };

  services = {
    openssh.startWhenNeeded = true;
    openssh.hostKeys = [
      {
        inherit (config.sops.secrets.ssh_host_key) path;
        type = "ed25519";
      }
    ];

    bird = {
      enable = true;
      autoReload = true;
      checkConfig = true;
      config = builtins.readFile ./bird.conf;
      # package = pkgs.bird2;
    };
  };

  systemd.network.config = {
    networkConfig = {
      IPv6Forwarding = true;
      IPv4Forwarding = true;
      ManageForeignRoutes = false;
      ManageForeignRoutingPolicyRules = false;
    };
  };

  system.stateVersion = "25.11"; # Did you read the comment?
}
