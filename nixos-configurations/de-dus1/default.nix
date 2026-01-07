{
  inputs,
  pkgs,
  self,
  ...
}:
{
  imports = [
    inputs.sops-nix.nixosModules.sops
    inputs.disko.nixosModules.disko
    self.diskoConfigurations.de-dus1
    inputs.srvos.nixosModules.server
    inputs.srvos.nixosModules.mixins-terminfo
    inputs.srvos.nixosModules.mixins-nix-experimental
    inputs.srvos.nixosModules.mixins-trusted-nix-caches
  ];
  hardware.facter.reportPath = ./facter.json;

  boot.initrd.systemd.enable = true;
  boot.kernelPackages = pkgs.linuxPackages_latest;

  fileSystems."/persist".neededForBoot = true;
  fileSystems."/var/log".neededForBoot = true;

  users.users.alarsan68 = {
    openssh.authorizedKeys.keys = [
      "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIKoBEnt0UE86CL8VMzXukzpAgG4Qk0Sx9DBOv4BnVIIy alarsan68"
      "sk-ssh-ed25519@openssh.com AAAAGnNrLXNzaC1lZDI1NTE5QG9wZW5zc2guY29tAAAAIMnUlaku3VnrDbhErcWNdc5HlAKeW4MD1xGwNqv1gAy8AAAABHNzaDo= Yubikey 5CN Cles"
    ];
    linger = true;
    isNormalUser = true;
    extraGroups = [
      "wheel"
      "libvirtd"
    ];
    description = "Albert Larsan";
    hashedPasswordFile = "/persist/passwords/alarsan68";
  };
  networking = {
    useNetworkd = true;
    networkmanager.enable = false;
    enableIPv6 = true;
    nftables.enable = true;
    useDHCP = false;
    interfaces = {
      "ens18" = {
        useDHCP = false;
        ipv6 = {
          addresses = [
            {
              address = "2a0c:b640:10::2:49";
              prefixLength = 112;
            }
          ];
          routes = [
            {
              address = "::";
              prefixLength = 0;
              via = "2a0c:b640:10::2:ffff";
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
          routes = [
            {
              address = "::";
              prefixLength = 0;
              via = "2a0c:b641:870::ffff";
            }
          ];
        };

      };
    };
    wireguard = {
      enable = true;
      interfaces = {
        # "wg0" = {
        #   allowedIPsAsRoutes = true;
        #   dynamicEndpointRefreshSeconds = 3600;
        #   listenPort = 51820;
        # };
      };
    };
  };

  system.stateVersion = "25.11"; # Did you read the comment?
}
