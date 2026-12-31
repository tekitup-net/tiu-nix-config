{
  description = "Configs";

  inputs = {
    nixpkgs.url = "github:NixOS/nixpkgs/nixos-26.05";
    flake-parts = {
      url = "github:hercules-ci/flake-parts";
      inputs.nixpkgs-lib.follows = "nixpkgs";
    };
    ez-configs = {
      url = "github:ehllie/ez-configs";
      inputs.nixpkgs.follows = "nixpkgs";
      inputs.flake-parts.follows = "flake-parts";
    };
    sops-nix = {
      url = "github:Mic92/sops-nix";
      inputs.nixpkgs.follows = "nixpkgs";
    };
    disko = {
      url = "github:nix-community/disko";
      inputs.nixpkgs.follows = "nixpkgs";
    };
    srvos = {
      url = "github:nix-community/srvos";
      inputs.nixpkgs.follows = "nixpkgs";
    };
    comin = {
      url = "github:nlewo/comin";
      inputs.nixpkgs.follows = "nixpkgs";
    };
    impermanence = {
      url = "github:nix-community/impermanence";
      inputs.nixpkgs.follows = "nixpkgs";
    };
  };

  outputs =
    inputs@{
      flake-parts,
      nixpkgs,
      self,
      ...
    }:
    flake-parts.lib.mkFlake { inherit inputs; } {
      imports = [
        inputs.ez-configs.flakeModule
        inputs.disko.flakeModules.default
      ];
      systems = [
        "x86_64-linux"
        "aarch64-linux"
        "aarch64-darwin"
        "x86_64-darwin"
      ];
      ezConfigs = {
        root = ./.;
        globalArgs = { inherit inputs; };
      };
      perSystem =
        {
          config,
          self',
          inputs',
          pkgs,
          system,
          ...
        }:
        {
          checks = nixpkgs.lib.optionalAttrs (pkgs.stdenv.hostPlatform.isLinux) {
            network-fabric-vrf = import ./nixos-tests/network-fabric-vrf.nix {
              inherit pkgs;
              networkFabricModule = self.nixosModules."network-fabric";
              birdModule = self.nixosModules.bird;
            };
            backbone-dual-tunnel = import ./nixos-tests/backbone-dual-tunnel.nix {
              inherit pkgs;
              networkFabricModule = self.nixosModules."network-fabric";
              birdModule = self.nixosModules.bird;
            };
            networkd-restart = import ./nixos-tests/networkd-restart.nix {
              inherit pkgs;
              networkFabricModule = self.nixosModules."network-fabric";
            };
            bird-filters = import ./nixos-tests/bird-filters.nix {
              inherit pkgs;
              birdModule = self.nixosModules.bird;
            };
            alerts = import ./nixos-tests/alerts.nix { inherit pkgs; };
            looking-glass = import ./nixos-tests/looking-glass.nix {
              inherit pkgs;
              birdModule = self.nixosModules.bird;
              lookingGlassModule = self.nixosModules."looking-glass";
            };
            provision = import ./nixos-tests/provision.nix { inherit pkgs; };
            flows = import ./nixos-tests/flows.nix { inherit pkgs; };
            gateway = import ./nixos-tests/gateway.nix { inherit pkgs; };
            ssh-limits = import ./nixos-tests/ssh-limits.nix { inherit pkgs; };
            periodic-curl = import ./nixos-tests/periodic-curl.nix { inherit pkgs; };
            web = import ./nixos-tests/web.nix { inherit pkgs self; };
            weathermap = import ./nixos-tests/weathermap.nix {
              inherit pkgs;
              linkCountersModule = self.nixosModules."link-counters";
            };
          };
        };
      flake = {
        diskoConfigurations = {
          de-dus1 = import ./disko-configurations/de-dus1.nix { };
          fr-mlh1 = import ./disko-configurations/fr-mlh1.nix { };
          fr-mrs1 = import ./disko-configurations/fr-mrs1.nix { };
          fr-par1 = import ./disko-configurations/fr-par1.nix { };
          router-fr-mlh1 = import ./disko-configurations/router-fr-mlh1.nix { };
          noc-fr-mlh1 = import ./disko-configurations/router-fr-mlh1.nix { };
          web-fr-mlh1 = import ./disko-configurations/router-fr-mlh1.nix { };
          panel-fr-mlh1 = import ./disko-configurations/router-fr-mlh1.nix { };
          provision-fr-mlh1 = import ./disko-configurations/router-fr-mlh1.nix { };
          flow-fr-mlh1 = import ./disko-configurations/router-fr-mlh1.nix { };
          gateway-fr-mlh1 = import ./disko-configurations/router-fr-mlh1.nix { };
        };
      };
    };
}
