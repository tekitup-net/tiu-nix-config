{ inputs, ... }:
{
  imports = [
    inputs.self.diskoConfigurations.gateway-fr-mlh1
    inputs.self.nixosModules."common-host"
    inputs.self.nixosModules."local-resolver"
    ./gateway.nix
  ];

  tiu.commonHost = {
    hostName = "gateway-fr-mlh1";
    facterReportPath = ./facter.json;
    secretFile = ../../secrets/gateway-fr-mlh1/secrets.yaml;
  };

  # Proxmox: 2 cores, 2 GB of memory (comin needs 1.2 GB to deploy), 20 GB disk on
  # VirtIO SCSI, network card with the MAC address below and VLAN tag 205.
  systemd.network.networks."30-uplink" = {
    matchConfig.PermanentMACAddress = "bc:24:11:5e:02:05";
    networkConfig = {
      IPv6AcceptRA = false;
      LLDP = true;
      EmitLLDP = true;
    };
    addresses = [
      { Address = "191.96.88.70/32"; }
      { Address = "2a0c:b641:891:205::2/64"; }
      { Address = "fe80::205:2/64"; }
    ];
    routes = [
      {
        Gateway = "169.254.1.25";
        GatewayOnLink = true;
        PreferredSource = "191.96.88.70";
      }
      { Gateway = "fe80::205:1"; }
    ];
  };
}
