{
  inputs,
  pkgs,
  config,
  lib,
  ...
}:
{
  imports = [
    inputs.sops-nix.nixosModules.sops
    inputs.disko.nixosModules.disko
    inputs.self.diskoConfigurations.router-fr-mlh1
    inputs.srvos.nixosModules.server
    inputs.srvos.nixosModules.mixins-terminfo
    inputs.srvos.nixosModules.mixins-nix-experimental
    inputs.srvos.nixosModules.mixins-trusted-nix-caches
    inputs.self.nixosModules.impermanence
    inputs.self.nixosModules.shell
    inputs.comin.nixosModules.comin
  ];
  hardware.facter.reportPath = ./facter.json;
  sops = {
    age.keyFile = "/nix/persist/sops-nix-key.txt";
    defaultSopsFile = ../../secrets/common.yaml;
    secrets = {
      ssh_host_key = {
        sopsFile = ../../secrets/router-fr-mlh1/secrets.yaml;
      };
      passwd_alarsan68 = {
        sopsFile = ../../secrets/router-fr-mlh1/secrets.yaml;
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

  environment.persistence."/persist" = {
    directories = [
      "/var/lib/comin"
    ];
  };

  boot.initrd.systemd.enable = true;
  boot.kernelPackages = pkgs.linuxPackages_latest;
  boot.kernel.sysctl = {
    "net.core.rmem_max" = 16777216;
    "net.core.rmem_default" = 16777216;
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
    hostName = "router-fr-mlh1";
    domain = "tekitup.fr";
    networkmanager.enable = false;
    enableIPv6 = true;
    nftables.enable = true;
    useDHCP = false;
    firewall = {
      rejectPackets = true;
      checkReversePath = "loose";
      allowedTCPPorts = [
        179 # BGP
      ];
    };
    interfaces = lib.mkForce { };
  };

  systemd.network = {
    networks = {
      "30-dummy" = {
        matchConfig = {
          Name = "dummy0";
        };
        addresses = [
          {
            Address = "191.96.88.64/32";
          }
          {
            Address = "2a0c:b641:891:ffff::1/128";
          }
        ];
      };
      "30-management" = {
        matchConfig = {
          PermanentMACAddress = "bc:24:11:79:d9:c1";
        };
        addresses = [
          {
            Address = "10.30.10.218/24";
          }
        ];
      };
      "30-trunk" = {
        matchConfig = {
          PermanentMACAddress = "bc:24:11:77:66:07";
          Kind = "!vlan";
        };
        networkConfig = {
          VLAN = [
            "peer_fr_mlh1"
            "opnsense_wan"
            "vm_191_126"
          ];
        };
      };
      "30-peer-fr-mlh1" = {
        matchConfig = {
          Name = "peer_fr_mlh1";
        };
        addresses = [
          {
            Address = "fe80::110:2/64";
          }
        ];
      };
      "30-vm-191-126" = {
        matchConfig = {
          Name = "vm_191_126";
        };
        addresses = [
          {
            Address = "169.254.1.9/32";
          }
        ];
        routes = [
          {
            Destination = "191.96.88.126/32";
            Gateway = "191.96.88.126";
            GatewayOnLink = true;
          }
        ];
      };
      "30-opnsense-wan" = {
        matchConfig = {
          Name = "opnsense_wan";
        };
        addresses = [
          {
            Address = "169.254.1.1/30";
          }
          {
            Address = "fe80::200:1/64";
          }
        ];
        routes = [
          {
            Gateway = "169.254.1.2";
            Destination = "191.96.88.64/26";
          }
          {
            Gateway = "fe80::200:2";
            Destination = "2a0c:b641:891::/48";
          }
        ];
      };
    };
    netdevs = {
      "30-dummy" = {
        netdevConfig = {
          Kind = "dummy";
          Name = "dummy0";
        };
      };
      "30-peer-fr-mlh1" = {
        netdevConfig = {
          Kind = "vlan";
          Name = "peer_fr_mlh1";
        };
        vlanConfig = {
          Id = 110;
        };
      };
      "30-opnsense-wan" = {
        netdevConfig = {
          Kind = "vlan";
          Name = "opnsense_wan";
        };
        vlanConfig = {
          Id = 200;
        };
      };
      "30-vm-191-126" = {
        netdevConfig = {
          Kind = "vlan";
          Name = "vm_191_126";
        };
        vlanConfig = {
          Id = 201;
        };
      };
    };

    config = {
      networkConfig = {
        IPv6Forwarding = true;
        IPv4Forwarding = true;
        ManageForeignRoutes = false;
        ManageForeignRoutingPolicyRules = false;
        ManageForeignNextHops = false;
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
    };
  };

  system.stateVersion = "25.11"; # Did you read the comment?
}
