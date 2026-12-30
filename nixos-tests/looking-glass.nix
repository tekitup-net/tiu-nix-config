{
  pkgs,
  birdModule,
  lookingGlassModule,
}:
# The public looking glass end to end, and above all what it must refuse: BIRD queries
# that walk the full tables, traceroute flags, private targets, other clients.
let
  node = address: {
    virtualisation.vlans = [ 1 ];
    networking.useNetworkd = true;
    networking.useDHCP = false;
    networking.nftables.enable = true;
    networking.firewall.rejectPackets = true; # as on the real machines: traceroute needs it
    systemd.network.networks."10-eth1" = {
      matchConfig.Name = "eth1";
      addresses = [ { Address = "${address}/24"; } ];
    };
  };
in
pkgs.testers.runNixOSTest {
  name = "looking-glass";

  nodes = {
    router = {
      imports = [
        birdModule
        lookingGlassModule
        (node "191.96.88.3")
      ];
      boot.kernel.sysctl."net.ipv4.tcp_l3mdev_accept" = 1;
      systemd.network = {
        netdevs."10-vrf" = {
          netdevConfig = {
            Kind = "vrf";
            Name = "vrf-inet";
          };
          vrfConfig.Table = 100;
        };
        networks."10-vrf".matchConfig.Name = "vrf-inet";
        networks."10-eth1".networkConfig.VRF = "vrf-inet";
      };
      tiu.bird = {
        enable = true;
        profile = "backbone";
        backbone = {
          routerId = "191.96.88.3";
          myAs = 208674;
          myIPv4 = "191.96.88.3";
          myIPv6 = "2a0c:b641:890:ffff::3";
          vrf = "vrf-inet";
          includeLocixFilters = false;
          kernelScanTime = 10;
          staticRouteAction = "unreachable";
          defaultBlackholeRoutes = false;
          bfd.enable = false;
          directInterface = "eth1";
          babelInterfaces = [ ];
          iBgpPeers = [
            {
              protocolName = "iBGP_TEST";
              neighbor = "2a0c:b641:890:ffff::1";
              bfd = false;
            }
          ];
          externalPeers = [ ];
          routeCollectors = [ ];
          locix = {
            ipv4Peers = [ ];
            ipv6Peers = [ ];
          };
          clients = [ ];
        };
      };
    };
    noc = {
      imports = [
        ../nixos-configurations/noc-fr-mlh1/looking-glass.nix
        (node "191.96.88.67")
      ];
      services.nginx.enable = true;
      security.acme = {
        acceptTerms = true;
        defaults.email = "noc@example.com";
      };
      networking.hosts."127.0.0.1" = [ "lg.tekitup.net" ];
    };
    outsider = node "191.96.88.99";
  };

  testScript = ''
    import re

    start_all()
    router.wait_for_unit("bird.service")
    router.wait_for_unit("bird-lg-proxy.service")
    noc.wait_for_unit("bird-lg-frontend.service")
    noc.wait_for_unit("nginx.service")

    def get(path):
        noc.sleep(2)  # the limit is one request every 2 seconds
        # The page turns addresses into links: drop the tags around them.
        return re.sub("</?a[^>]*>", "", noc.succeed(f"curl -sk --path-as-is -m 45 -w '\nHTTP %{{http_code}}' 'https://lg.tekitup.net{path}'"))

    noc.wait_until_succeeds("curl -sf 'http://fr-par1:8000/bird?q=show+protocols' | grep -q iBGP_TEST", timeout=60)
    page = get("/summary/fr-par1")
    assert "iBGP_TEST" in page and "device1" not in page, page
    assert '<option hidden disabled value="generic"' in page and '<option value="traceroute"' in page, page
    page = get("/route/fr-par1/191.96.88.200")
    assert "191.96.88.0/24" in page and "HTTP 200" in page, page
    page = get("/route_all/fr-par1/2a0c:b641:890::/44")
    assert "2a0c:b641:890::/44" in page and "HTTP 200" in page, page
    page = get("/detail/fr-par1/iBGP_TEST")
    assert "Neighbor AS" in page, page
    page = get("/traceroute/fr-par1/191.96.88.67")
    assert "ms" in page and "Error" not in page, page
    assert "HTTP 302" in get("/")
    assert "HTTP 200" in get("/static/sortTable.js")

    for path in (
        "/generic/fr-par1/route",
        "/route_generic/fr-par1/all",
        "/route_where/fr-par1/0.0.0.0/0+",
        "/route_from_protocol/fr-par1/iBGP_TEST",
        "/route/fr-par1/1.1.1.1%20all",
        "/route/fr-par1/1.1.1.1%0a",
        "/route/fr-par1/1.1.1.1/../../../generic/fr-par1/route",
        "/route/191.96.88.99/1.1.1.1",
        "/detail/fr-par1/CLIENT_TEST",
        "/traceroute/fr-par1/-h",
        "/api/",
        "/telegram/",
        "/whois/x",
        "/whois/-B%20somebody",
    ):
        page = get(path)
        assert "HTTP 403" in page, f"{path}: {page}"

    # The router checks the traceroute target itself.
    for target in ("10.30.10.1", "012.30.10.1", "10.1", "172.20.0.1", "100.100.0.1", "::ffff:10.0.0.1",
                   "fe80::1", "fd00::1", "-V", "-m1 191.96.88.67", "191.96.88.67 9000"):
        answer = noc.succeed(f"curl -sG --data-urlencode 'q={target}' http://fr-par1:8000/traceroute")
        assert "Enter a public" in answer, f"{target}: {answer}"
    # BIRD is read-only, and only for the NOC VM.
    assert "Forbidden" in noc.succeed("curl -s 'http://fr-par1:8000/bird?q=configure'")
    outsider.wait_until_succeeds("ping -c1 191.96.88.3", timeout=60)
    outsider.fail("curl -sf -m 5 'http://191.96.88.3:8000/bird?q=show+protocols'")

    codes = noc.succeed("for i in $(seq 25); do curl -sk -o /dev/null -w '%{http_code} ' https://lg.tekitup.net/whois/AS208674; done")
    assert "429" in codes, codes
  '';
}
