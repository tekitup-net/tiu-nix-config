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

  # Second network card, VLAN tag 3100: only the way to the Proxmox servers (.212 to .214).
  # OPNsense is at the other end and only lets port 8006 through.
  systemd.network.networks."30-proxmox" = {
    matchConfig.PermanentMACAddress = "bc:24:11:5e:31:00";
    networkConfig.IPv6AcceptRA = false;
    networkConfig.LinkLocalAddressing = false;
    addresses = [ { Address = "10.30.100.2/30"; } ];
    routes = [
      {
        Destination = "10.30.10.212/30";
        Gateway = "10.30.100.1";
      }
    ];
  };
  # HV-MUL-TIU-MOUNTAIN. Only this server has a certificate for the name.
  networking.hosts."10.30.10.213" = [ "pve.tekitup.net" ];
}
