# The gateway of the student websites: NAME.app.tekitup.fr leads here, over IPv4 and IPv6, and ports 80 and 443 go on
# to the IPv6 address of the server that has the name in the panel ("Websites"). HTTPS is not opened: the
# certificate is on the server of the student, and a certificate of Let's Encrypt is asked through here like anywhere.
{ pkgs, ... }:
let
  map = "/run/gateway/sites.map"; # "name address;" lines
  update = pkgs.writeShellApplication {
    name = "gateway-sites";
    runtimeInputs = [
      pkgs.curl
      pkgs.python3Minimal
      pkgs.systemd
    ];
    # The panel only answers our IPv6 address. When it does not answer, the names stay as they are.
    text = ''
      new=$(curl -fsS6 --max-time 20 "$LIST" | python3 -I ${./sites.py} "$DOMAIN" "$PREFIX")
      [ "$new" != "$(cat /run/gateway/loaded 2>/dev/null)" ] || exit 0
      printf '%s\n' "$new" > ${map}.new
      mv ${map}.new ${map}
      systemctl reload nginx
      printf '%s\n' "$new" > /run/gateway/loaded # after nginx took it: a reload that fails is tried again
    '';
  };
in
{
  services.nginx = {
    enable = true;
    recommendedProxySettings = true; # the server of the student gets the name asked, and the address of the visitor
    commonHttpConfig = ''
      map $host $site {
        hostnames;
        include ${map};
      }
    '';
    virtualHosts.sites = {
      default = true;
      extraConfig = ''
        if ($site = "") {
          return 404;
        }
      '';
      locations."/" = {
        proxyPass = "http://[$site]:80";
        proxyWebsockets = true;
      };
    };
    # Port 443: the name is read in the first packet of TLS, and the connection goes on as it is.
    streamConfig = ''
      map $ssl_preread_server_name $site {
        hostnames;
        include ${map};
      }
      map $site $server {
        "" 127.0.0.1:8443;
        default [$site]:443;
      }
      server {
        listen 443;
        listen [::]:443;
        ssl_preread on;
        proxy_pass $server;
        proxy_connect_timeout 5s;
        error_log stderr crit; # not one line for each scan of the Internet, nor for each server that is off
      }
      # A name that nobody has: closed at once.
      server {
        listen 127.0.0.1:8443;
        return "";
      }
    '';
  };

  systemd.tmpfiles.rules = [
    "d /run/gateway 0755 root root -"
    "f ${map} 0644 root root -" # nginx starts without the names, they come a few seconds later
  ];

  systemd.services.gateway-sites = {
    description = "Ask the panel which name goes to which server";
    after = [ "network-online.target" ];
    wants = [ "network-online.target" ];
    environment = {
      LIST = "https://panel.tekitup.net/api/gateway/sites";
      DOMAIN = "app.tekitup.fr";
      PREFIX = "2a0c:b641:891:1::/64"; # the servers of the students
    };
    serviceConfig = {
      Type = "oneshot";
      ExecStart = "${update}/bin/gateway-sites";
    };
  };
  systemd.timers.gateway-sites = {
    wantedBy = [ "timers.target" ];
    timerConfig = {
      OnBootSec = "20s";
      OnUnitActiveSec = "1min";
    };
  };

  networking.firewall.allowedTCPPorts = [
    80
    443
  ];
}
