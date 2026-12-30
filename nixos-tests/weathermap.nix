{ pkgs, linkCountersModule }:
# The weathermap end to end: one node holds the addresses of the 5 routers, with an
# "ens18" that carries a known traffic. Only the NOC VM may read the counters.
let
  node = addresses: {
    virtualisation.vlans = [ 1 ];
    networking.useNetworkd = true;
    networking.useDHCP = false;
    networking.nftables.enable = true;
    systemd.network.networks."10-eth1" = {
      matchConfig.Name = "eth1";
      addresses = map (address: { Address = "${address}/24"; }) addresses;
    };
  };
in
pkgs.testers.runNixOSTest {
  name = "weathermap";

  nodes = {
    router = {
      imports = [
        linkCountersModule
        (node [
          "191.96.88.1"
          "191.96.88.2"
          "191.96.88.3"
          "191.96.88.4"
          "191.96.88.64"
        ])
      ];
    };
    noc = {
      imports = [
        ../nixos-configurations/noc-fr-mlh1/weathermap.nix
        (node [ "191.96.88.67" ])
      ];
      services.nginx.enable = true;
      security.acme = {
        acceptTerms = true;
        defaults.email = "noc@example.com";
      };
      networking.hosts."127.0.0.1" = [ "weathermap.tekitup.net" ];
    };
    outsider = node [ "191.96.88.99" ];
  };

  testScript = ''
    import re

    start_all()
    noc.succeed("${pkgs.python3Minimal}/bin/python3 ${pkgs.callPackage ../nixos-configurations/noc-fr-mlh1/source.nix { }}/weathermap.py --self-test")
    router.wait_for_unit("prometheus-node-exporter.service")

    # About 1.16 Mbit/s each way: 100 pings of 1442 bytes per second.
    router.succeed(
        "ip netns add peer",
        "ip link add ens18 type veth peer name far netns peer",
        "ip addr add 10.0.0.1/24 dev ens18 && ip link set ens18 up",
        "ip -n peer addr add 10.0.0.2/24 dev far && ip -n peer link set far up",
        "systemd-run --unit=load ping -q -s 1400 -i 0.01 10.0.0.2",
    )

    counters = noc.wait_until_succeeds("curl -sf -m 5 http://191.96.88.3:9100/metrics", timeout=60)
    assert 'node_network_receive_bytes_total{device="ens18"}' in counters, counters
    other = [l for l in counters.splitlines() if not re.match(r"#|node_network_|node_scrape_|node_exporter_build_info", l)]
    assert not other, other
    outsider.wait_until_succeeds("ping -c1 191.96.88.3", timeout=60)
    outsider.fail("curl -sf -m 5 http://191.96.88.3:9100/metrics")

    # nginx serves the page; the certificate is self-signed here.
    noc.wait_for_unit("nginx.service")
    noc.succeed("systemctl restart weathermap")
    page = "curl -skf https://weathermap.tekitup.net/"

    def shown(title):
        return noc.succeed(page).split(f"<title>{title}: ")[1].split("<")[0]

    noc.wait_until_succeeds(page, timeout=60)
    for title in ("fr-par1 to Webconex", "Webconex to fr-par1"):
        mbits = re.match(r"([0-9.]+)Mbit/s, 0.1% of 1Gbit/s", shown(title))
        assert mbits and 1.0 < float(mbits.group(1)) < 1.3, shown(title)
    # These interfaces do not exist here.
    assert shown("fr-par1 to de-dus1") == "down", shown("fr-par1 to de-dus1")

    # A silent link, then routers that do not answer.
    router.succeed("systemctl stop load; ip link set ens18 down")
    noc.wait_until_succeeds(f"{page} | grep -q '<title>Webconex to fr-par1: down<'", timeout=150)
    router.succeed("systemctl stop prometheus-node-exporter")
    noc.wait_until_succeeds(f"{page} | grep -q '<title>Webconex to fr-par1: n/a<'", timeout=90)
    noc.succeed("systemctl is-active weathermap")
  '';
}
