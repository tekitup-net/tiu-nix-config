{ ... }:
{
  services = {
    bind = {
      enable = true;
      listenOn = [
        "127.0.0.1"
        "::1"
      ];
      listenOnIpv6 = [ "none" ];
      cacheNetworks = [
        "127.0.0.0/8"
        "::1/128"
      ];
      extraOptions = ''
        recursion yes;
        allow-query { cachenetworks; };
        allow-recursion { cachenetworks; };
      '';
    };

    resolved = {
      enable = false;
      extraConfig = ''
        MulticastDNS=off
      '';
    };
  };
  networking.nameservers = [ "127.0.0.1" ];

  systemd.services.systemd-resolved = {
    after = [ "bind.service" ];
    wants = [ "bind.service" ];
  };
}
