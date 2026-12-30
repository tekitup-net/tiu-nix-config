# The gateway of the students, for visitors with IPv4 or IPv6, to the IPv6 address of a server:
# - websites: NAME.app.tekitup.fr leads here, and ports 80 and 443 go on to the server that has the name in the
#   panel ("Websites"). HTTPS is not opened: the certificate is on the server of the student, who asks Let's
#   Encrypt for it through here like anywhere;
# - ports: a port from 20000 to 20999 goes on, as it is, to the port of the server that has it in the panel ("Ports"),
#   over TCP by nginx, over UDP by one socat for each port.
{ pkgs, ... }:
let
  first = 20000;
  last = 20999;
  # How to read what the panel answers is in the repository of the panel, with the code that answers.
  lists = "${(pkgs.callPackage ../panel-fr-mlh1/package.nix { }).src}/machines/gateway-lists.py";
  update = pkgs.writeShellApplication {
    name = "gateway-lists";
    runtimeInputs = [
      pkgs.curl
      pkgs.python3Minimal
      pkgs.systemd
    ];
    # The panel only answers our IPv6 address. When it does not answer, everything stays as it is.
    text = ''
      sites=$(curl -fsS6 --max-time 20 "$PANEL/sites" | python3 -I ${lists} sites "$DOMAIN" "$PREFIX")
      answer=$(curl -fsS6 --max-time 20 "$PANEL/ports")
      ports=$(python3 -I ${lists} ports ${toString first} ${toString last} "$PREFIX" <<< "$answer")
      # The lines left out are already in the journal, from the line above.
      udp=$(python3 -I ${lists} udp ${toString first} ${toString last} "$PREFIX" <<< "$answer" 2> /dev/null)
      new=$(printf '%s\n#\n%s\n#\n%s' "$sites" "$ports" "$udp")
      [ "$new" != "$(cat /run/gateway/loaded 2>/dev/null)" ] || exit 0
      # UDP is not for nginx: each reload would cut every conversation in course, so that a new website of one
      # person would throw the players out of the game server of another. One process for each port instead,
      # started, changed and stopped alone.
      while read -r port address target; do
        [ -n "$port" ] || continue
        want=$(printf 'ADDRESS=%s\nTARGET=%s' "$address" "$target")
        [ "$want" != "$(cat "/run/gateway/udp/$port" 2>/dev/null)" ] || continue
        printf '%s\n' "$want" > "/run/gateway/udp/$port"
        systemctl restart "gateway-udp@$port"
      done <<< "$udp"
      for file in /run/gateway/udp/*; do
        [ -e "$file" ] || continue
        port=$(basename "$file")
        grep -q "^$port " <<< "$udp" || {
          systemctl stop "gateway-udp@$port"
          rm -f "$file"
        }
      done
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
    "d /run/gateway/udp 0755 root root -" # one file for each UDP port: where it leads
    # nginx starts without the names and the ports, they come a few seconds later
    "f /run/gateway/sites.map 0644 root root -"
    "f /run/gateway/ports.conf 0644 root root -"
  ];

  # One UDP port, %i. Each visitor has their own conversation with the server, which sees our address.
  systemd.services."gateway-udp@" = {
    description = "UDP port %i of the gateway, to the server that has it in the panel";
    serviceConfig = {
      EnvironmentFile = "/run/gateway/udp/%i";
      # -T: a visitor silent for two minutes is forgotten. ipv6only=0: visitors with IPv4 too.
      # max-children: senders with made-up addresses fill this port only, not the machine.
      ExecStart = "${pkgs.socat}/bin/socat -T 120 UDP6-LISTEN:%i,fork,reuseaddr,ipv6only=0,max-children=128 UDP6:[\${ADDRESS}]:\${TARGET}";
      DynamicUser = true;
      TasksMax = 160;
      Restart = "always";
      RestartSec = 2;
    };
  };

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
    allowedUDPPortRanges = [
      {
        from = first;
        to = last;
      }
    ];
  };

  # One visitor has so many conversations at once, a /64 of IPv6 being one visitor. Without this, one address
  # fills the 128 conversations of a UDP port, or every connection of nginx, and nobody else gets in. Looked
  # at before the firewall. A school behind one address shares these numbers: they are wide on purpose.
  networking.nftables.tables.gateway-visitors = {
    family = "inet";
    content =
      let
        ports = "${toString first}-${toString last}";
      in
      ''
        set udp4 { type ipv4_addr; flags dynamic; size 65535; }
        set udp6 { type ipv6_addr; flags dynamic; size 65535; }
        set tcp4 { type ipv4_addr; flags dynamic; size 65535; }
        set tcp6 { type ipv6_addr; flags dynamic; size 65535; }
        chain input {
          type filter hook input priority -10;
          udp dport ${ports} ct state new add @udp4 { ip saddr ct count over 32 } drop
          udp dport ${ports} ct state new add @udp6 { ip6 saddr and ffff:ffff:ffff:ffff:: ct count over 32 } drop
          tcp dport { 80, 443, ${ports} } ct state new add @tcp4 { ip saddr ct count over 256 } drop
          tcp dport { 80, 443, ${ports} } ct state new add @tcp6 { ip6 saddr and ffff:ffff:ffff:ffff:: ct count over 256 } drop
        }
      '';
  };
}
