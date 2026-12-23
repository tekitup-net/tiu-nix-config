# The router's end of the public looking glass: BIRD lookups and traceroutes, for the
# NOC VM only. The NOC VM decides which BIRD queries are allowed (looking-glass.nix).
{ config, pkgs, ... }:
let
  inherit (config.tiu.bird.backbone) myIPv4 myIPv6;
  noc = "191.96.88.67";

  # The target comes from the Internet: a public address and nothing else, neither a
  # flag nor an address of the management or customer networks.
  publicTraceroute = pkgs.writeShellScript "public-traceroute" ''
    target=''${!#}
    octet='(0|[1-9][0-9]{0,2})'
    if [ $# -ne 4 ]; then
      target=
    elif [[ $target =~ ^$octet\.$octet\.$octet\.$octet$ ]]; then
      source=${myIPv4}
      case $target in
        0.* | 10.* | 127.* | 169.254.* | 192.168.* | 172.1[6-9].* | 172.2[0-9].* | 172.3[01].* | \
        100.6[4-9].* | 100.[7-9][0-9].* | 100.1[01][0-9].* | 100.12[0-7].* | \
        22[4-9].* | 2[3-9][0-9].*) target= ;;
      esac
    elif [[ $target =~ ^[23][0-9A-Fa-f]{3}:[0-9A-Fa-f:]*$ ]]; then
      source=${myIPv6}
    else
      target=
    fi
    if [ -z "$target" ]; then
      echo "Enter a public IPv4 or IPv6 address."
      exit 1
    fi
    exec ${pkgs.traceroute}/bin/traceroute -i vrf-inet -s "$source" "$@"
  '';
in
{
  services.bird-lg.proxy = {
    enable = true;
    listenAddresses = "0.0.0.0:8000";
    allowedIPs = [ noc ];
    traceroute = {
      binary = "${publicTraceroute}";
      # The script above expects these three and the target.
      flags = [
        "-q1"
        "-N16"
        "-w1"
      ];
    };
    extraArgs = [ "--traceroute-max-concurrent 4" ];
  };
  systemd.services.bird-lg-proxy.serviceConfig.MemoryMax = "100M";

  networking.firewall.extraInputRules = "ip saddr ${noc} tcp dport 8000 accept";
}
