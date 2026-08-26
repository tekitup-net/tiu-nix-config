{ ... }:
{
  services = {
    bind = {
      enable = true;
      # networking.nameservers points back at this daemon. Do not inherit it as
      # an upstream forwarder or BIND recursively forwards every cache miss to
      # itself until it times out.
      forwarders = [ ];
      listenOn = [
        "127.0.0.1"
      ];
      listenOnIpv6 = [ "::1" ];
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
      # extraConfig = ''
      #   MulticastDNS=off
      # '';
    };
  };
  networking.nameservers = [ "127.0.0.1" ];

  systemd.services.systemd-resolved = {
    after = [ "bind.service" ];
    wants = [ "bind.service" ];
  };
}
