# The NixOS of your TekitUp server. Change it, then: sudo nixos-rebuild switch
# The first lines are what the server needs to start and to be reached. Yours go at the end.
{ modulesPath, ... }:
{
  imports = [ (modulesPath + "/profiles/qemu-guest.nix") ];

  boot.loader.grub.device = "/dev/vda";
  # The console of the panel is a serial port: the choice of an older system at start is shown there.
  boot.kernelParams = [ "console=ttyS0,115200" ];
  boot.loader.grub.extraConfig = ''
    serial --unit=0 --speed=115200
    terminal_input serial console
    terminal_output serial console
  '';
  boot.growPartition = true;
  fileSystems."/" = {
    device = "/dev/disk/by-label/nixos";
    fsType = "ext4";
    autoResize = true;
  };

  # The panel gives the name, the addresses and your SSH keys at the first start, through cloud-init.
  services.cloud-init = {
    enable = true;
    network.enable = true;
    settings = {
      disable_root = true;
      # NixOS makes the keys of the SSH server itself.
      ssh_deletekeys = false;
      ssh_genkeytypes = [ ];
      cloud_init_modules = [ "update_hostname" "users-groups" ];
      cloud_config_modules = [ "ssh" ];
      cloud_final_modules = [ ];
    };
  };
  networking.hostName = "";
  networking.useDHCP = false;
  services.resolved.enable = true;
  # The panel reads the addresses through this, and shows the server as ready when it answers: after cloud-init.
  services.qemuGuest.enable = true;
  systemd.services.qemu-guest-agent.after = [ "cloud-final.service" ];

  users.users.student = {
    isNormalUser = true;
    extraGroups = [ "wheel" ];
  };
  security.sudo.wheelNeedsPassword = false;
  # The console of the panel opens a session without a password. SSH only accepts keys.
  services.getty.autologinUser = "student";
  services.openssh = {
    enable = true;
    settings.PasswordAuthentication = false;
  };
  users.motd = ''

    TekitUp - your educational sandbox

    To connect with SSH, give your key in the panel when you choose the system,
    or add it here. If it is on GitHub (change NAME):
      install -d -m 700 ~/.ssh
      curl -fsS https://github.com/NAME.keys >> ~/.ssh/authorized_keys
      chmod 600 ~/.ssh/authorized_keys
    Then, from your computer: ssh student@ADDRESS (its IPv6: ip -6 a).

    This is NixOS: change /etc/nixos/configuration.nix, then sudo nixos-rebuild switch.
    Its firewall only lets SSH in: open your ports with networking.firewall.allowedTCPPorts.
    No production, no sensitive data. Network traffic is filtered and analyzed.
    Abuse suspends the account.
  '';

  system.stateVersion = "26.11";

  # Yours: for example environment.systemPackages = [ pkgs.git ]; with pkgs next to modulesPath at the top.
}
