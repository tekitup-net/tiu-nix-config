# The gateway of the students, for visitors with IPv4 or IPv6, to the IPv6 address of a server:
# - websites: NAME.app.tekitup.fr leads here, and ports 80 and 443 go on to the server that has the name in the
#   panel ("Websites"). HTTPS is not opened: the certificate is on the server of the student, who asks Let's
#   Encrypt for it through here like anywhere;
# - ports: a port from 20000 to 20999 goes on, as it is, to the port of the server that has it in the panel ("Ports").
{ pkgs, ... }:
let
  first = 20000;
  last = 20999;
  update = pkgs.writeShellApplication {
    name = "gateway-lists";
    runtimeInputs = [
      pkgs.curl
      pkgs.python3Minimal
      pkgs.systemd
    ];
    # The panel only answers our IPv6 address. When it does not answer, everything stays as it is.
    text = ''
      sites=$(curl -fsS6 --max-time 20 "$PANEL/sites" | python3 -I ${./lists.py} sites "$DOMAIN" "$PREFIX")
      ports=$(curl -fsS6 --max-time 20 "$PANEL/ports" | python3 -I ${./lists.py} ports ${toString first} ${toString last} "$PREFIX")
      new=$(printf '%s\n#\n%s' "$sites" "$ports")
      [ "$new" != "$(cat /run/gateway/loaded 2>/dev/null)" ] || exit 0
      printf '%s\n' "$sites" > /run/gateway/sites.map.new
      printf '%s\n' "$ports" > /run/gateway/ports.conf.new
      mv /run/gateway/sites.map.new /run/gateway/sites.map
      mv /run/gateway/ports.conf.new /run/gateway/ports.conf
      systemctl reload nginx
      printf '%s\n' "$new" > /run/gateway/loaded # after nginx took it: a reload that fails is tried again
    '';
  };
in
{
  services.nginx = {
    enable = true;
    recommendedProxySettings = true; # the server of the student gets the name asked, and the address of the visitor
    eventsConfig = "worker_connections 8192;"; # each port is two sockets
    commonHttpConfig = ''
      map $host $site {
        hostnames;
        include /run/gateway/sites.map;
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
    # What noc-fr-mlh1 asks, by our address: no student can have this name.
    virtualHosts."191.96.88.70".locations."= /healthz".return = "200 ok";
    streamConfig = ''
      proxy_connect_timeout 5s;
      error_log stderr crit; # not one line for each scan of the Internet, nor for each server that is off

      # Port 443: the name is read in the first packet of TLS, and the connection goes on as it is.
      map $ssl_preread_server_name $site {
        hostnames;
        include /run/gateway/sites.map;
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
      }
      # A name that nobody has: closed at once.
      server {
        listen 127.0.0.1:8443;
        return "";
      }

      include /run/gateway/ports.conf;
    '';
  };
  systemd.services.nginx.serviceConfig.LimitNOFILE = 16384;

  systemd.tmpfiles.rules = [
    "d /run/gateway 0755 root root -"
    # nginx starts without the names and the ports, they come a few seconds later
    "f /run/gateway/sites.map 0644 root root -"
    "f /run/gateway/ports.conf 0644 root root -"
  ];

  systemd.services.gateway-lists = {
    description = "Ask the panel which name and which port go to which server";
    after = [ "network-online.target" ];
    wants = [ "network-online.target" ];
    environment = {
      PANEL = "https://panel.tekitup.net/api/gateway";
      DOMAIN = "app.tekitup.fr";
      PREFIX = "2a0c:b641:891:1::/64"; # the servers of the students
    };
    serviceConfig = {
      Type = "oneshot";
      ExecStart = "${update}/bin/gateway-lists";
    };
  };
  systemd.timers.gateway-lists = {
    wantedBy = [ "timers.target" ];
    timerConfig = {
      OnBootSec = "20s";
      OnUnitActiveSec = "15s"; # a new name works almost at once for the person who just made it
    };
  };

  networking.firewall = {
    allowedTCPPorts = [
      80
      443
    ];
    allowedTCPPortRanges = [
      {
        from = first;
        to = last;
      }
    ];
  };
}
