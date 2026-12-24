{ inputs, ... }:
{
  imports = [
    inputs.self.diskoConfigurations.provision-fr-mlh1
    inputs.self.nixosModules."common-host"
    ./provision.nix
  ];

  tiu.commonHost = {
    hostName = "provision-fr-mlh1";
    facterReportPath = ./facter.json;
    secretFile = ../../secrets/provision-fr-mlh1/secrets.yaml;
  };

  # Proxmox: 2 cores, 2 GB of memory (comin needs 1.2 GB to deploy), 20 GB disk on
  # VirtIO SCSI, network card with the MAC address below and VLAN tag 3070 (Services).
  # Behind OPNsense, and nothing reaches it from the Internet: it holds the right to erase
  # the VMs of the students.
  networking.nameservers = [ "10.30.70.254" ];
  # HV-MUL-TIU-MOUNTAIN, without HAProxy. Only this server has a certificate for the name.
  networking.hosts."10.30.10.213" = [ "pve.tekitup.net" ];
  systemd.network.networks."30-uplink" = {
    matchConfig.PermanentMACAddress = "bc:24:11:5e:30:70";
    networkConfig = {
      IPv6AcceptRA = false;
      LLDP = true;
      EmitLLDP = true;
    };
    addresses = [ { Address = "10.30.70.215/24"; } ];
    routes = [ { Gateway = "10.30.70.254"; } ];
  };
}
