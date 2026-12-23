{ inputs, ... }:
{
  imports = [
    inputs.self.diskoConfigurations.panel-fr-mlh1
    inputs.self.nixosModules."common-host"
    inputs.self.nixosModules."local-resolver"
    ./panel.nix
  ];

  tiu.commonHost = {
    hostName = "panel-fr-mlh1";
    facterReportPath = ./facter.json;
    secretFile = ../../secrets/panel-fr-mlh1/secrets.yaml;
  };

  # Proxmox: 2 cores, 2 GB of memory (comin needs 1.2 GB to deploy), 20 GB disk on
  # VirtIO SCSI, network card with the MAC address below and VLAN tag 204.
  systemd.network.networks."30-uplink" = {
    matchConfig.PermanentMACAddress = "bc:24:11:5e:02:04";
    networkConfig = {
      IPv6AcceptRA = false;
      LLDP = true;
      EmitLLDP = true;
    };
    addresses = [
      { Address = "191.96.88.69/32"; }
      { Address = "2a0c:b641:891:204::2/64"; }
      { Address = "fe80::204:2/64"; }
    ];
    routes = [
      {
        Gateway = "169.254.1.21";
        GatewayOnLink = true;
        PreferredSource = "191.96.88.69";
      }
      { Gateway = "fe80::204:1"; }
    ];
  };
}
