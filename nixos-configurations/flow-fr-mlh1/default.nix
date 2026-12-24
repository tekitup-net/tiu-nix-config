{ inputs, ... }:
{
  imports = [
    inputs.self.diskoConfigurations.flow-fr-mlh1
    inputs.self.nixosModules."common-host"
    ./flows.nix
  ];

  tiu.commonHost = {
    hostName = "flow-fr-mlh1";
    facterReportPath = ./facter.json;
    secretFile = ../../secrets/flow-fr-mlh1/secrets.yaml;
  };

  # Proxmox: 2 cores, 2 GB of memory (comin needs 1.2 GB to deploy), 50 GB disk on
  # VirtIO SCSI, network card with the MAC address below and VLAN tag 3070 (Services).
  # Behind OPNsense, and nothing reaches it from the Internet: it knows what
  # the VMs of the students do.
  networking.nameservers = [ "10.30.70.254" ];
  systemd.network.networks."30-uplink" = {
    matchConfig.PermanentMACAddress = "bc:24:11:5e:30:71";
    networkConfig = {
      IPv6AcceptRA = false;
      LLDP = true;
      EmitLLDP = true;
    };
    addresses = [ { Address = "10.30.70.216/24"; } ];
    routes = [ { Gateway = "10.30.70.254"; } ];
  };
}
