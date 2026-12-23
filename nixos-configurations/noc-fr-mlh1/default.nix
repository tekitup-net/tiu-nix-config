{ inputs, lib, ... }:
{
  imports = [
    inputs.self.diskoConfigurations.noc-fr-mlh1
    inputs.self.nixosModules."common-host"
    inputs.self.nixosModules."local-resolver"
    ./alerts.nix
    ./looking-glass.nix
    ./smokeping.nix
    ./weathermap.nix
  ];

  tiu.commonHost = {
    hostName = "noc-fr-mlh1";
    facterReportPath = ./facter.json;
    secretFile = ../../secrets/noc-fr-mlh1/secrets.yaml;
  };

  sops.secrets = lib.genAttrs [ "discord_webhook" "bark_keys" ] (_: {
    sopsFile = ../../secrets/noc-fr-mlh1/alerts.yaml;
    restartUnits = [ "alerts.service" ];
  });

  # Straight behind router-fr-mlh1, not behind OPNsense: its latency would show
  # up in every measurement.
  systemd.network.networks."30-uplink" = {
    matchConfig.PermanentMACAddress = "bc:24:11:5e:02:02";
    networkConfig = {
      IPv6AcceptRA = false;
      LLDP = true;
      EmitLLDP = true;
    };
    addresses = [
      { Address = "191.96.88.67/32"; }
      { Address = "2a0c:b641:891:202::2/64"; }
      { Address = "fe80::202:2/64"; }
    ];
    routes = [
      {
        Gateway = "169.254.1.13";
        GatewayOnLink = true;
        PreferredSource = "191.96.88.67";
      }
      { Gateway = "fe80::202:1"; }
    ];
  };
}
