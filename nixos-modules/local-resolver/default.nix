{ ... }:
{
  services = {
    bind = {
      enable = true;
      listenOn = [ "127.0.0.1" ];
      listenOnIpv6 = [ "none" ];
      cacheNetworks = [ "127.0.0.1/32" ];
      extraOptions = ''
        recursion yes;
        allow-query { cachenetworks; };
        allow-recursion { cachenetworks; };
      '';
    };

    resolved = {
      enable = true;
      domains = [ "~." ];
      fallbackDns = [ ];
      extraConfig = ''
        DNS=127.0.0.1
      '';
    };
  };

  systemd.services.systemd-resolved = {
    after = [ "bind.service" ];
    wants = [ "bind.service" ];
  };
}
