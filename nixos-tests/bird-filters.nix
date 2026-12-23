{ pkgs, birdModule }:
# What the backbone profile announces to transit, and what it accepts from it.
# One neighbour runs these roles on separate addresses: transit A (AS1000),
# transit B (AS1001) carrying a "full table" route, and a private-AS customer.
# It is also an iBGP peer; transit B is localOnly in IPv6, so iBGP must not see it.
let
  lan = {
    router4 = "10.9.0.1";
    router6 = "fd09::1";
    transitA4 = "10.9.0.2";
    transitA6 = "fd09::2";
    transitB4 = "10.9.0.3";
    transitB6 = "fd09::3";
    ibgp6 = "fd09::5";
    # Its own link, as in production: on the transit link the router would pass
    # the customer's address on as a third-party next hop.
    routerCustomer4 = "10.9.1.1";
    routerCustomer6 = "fd09:1::1";
    customer4 = "10.9.1.4";
    customer6 = "fd09:1::4";
  };
  transit = name: local: neighbor: remoteAs: family: {
    protocolName = name;
    inherit
      local
      neighbor
      remoteAs
      family
      ;
    external = true;
  };
in
pkgs.testers.runNixOSTest {
  name = "bird-filters";

  nodes = {
    router =
      { ... }:
      {
        imports = [ birdModule ];
        virtualisation.vlans = [
          1
          2
        ];
        networking.useNetworkd = true;
        networking.firewall.enable = false;
        networking.interfaces.eth2 = {
          ipv4.addresses = [
            {
              address = lan.routerCustomer4;
              prefixLength = 24;
            }
          ];
          ipv6.addresses = [
            {
              address = lan.routerCustomer6;
              prefixLength = 64;
            }
          ];
        };
        networking.interfaces.eth1 = {
          ipv4.addresses = [
            {
              address = lan.router4;
              prefixLength = 24;
            }
            {
              address = "191.96.88.1";
              prefixLength = 32;
            }
          ];
          ipv6.addresses = [
            {
              address = lan.router6;
              prefixLength = 64;
            }
            {
              address = "2a0c:b641:890:ffff::1";
              prefixLength = 128;
            }
          ];
        };

        tiu.bird = {
          enable = true;
          profile = "backbone";
          backbone = {
            routerId = "191.96.88.1";
            myAs = 208674;
            myIPv4 = "191.96.88.1";
            myIPv6 = "2a0c:b641:890:ffff::1";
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
                neighbor = lan.ibgp6;
                bfd = false;
              }
            ];
            externalPeers = [
              (transit "TRANSIT_A_V4" lan.router4 lan.transitA4 1000 "ipv4")
              (transit "TRANSIT_A_V6" lan.router6 lan.transitA6 1000 "ipv6")
              (transit "TRANSIT_B_V4" lan.router4 lan.transitB4 1001 "ipv4")
              (transit "TRANSIT_B_V6" lan.router6 lan.transitB6 1001 "ipv6" // { localOnly = true; })
            ];
            routeCollectors = [ ];
            locix = {
              ipv4Peers = [ ];
              ipv6Peers = [ ];
            };
            clients = [
              {
                asName = "TEST_AS";
                asNumber = 4200000001;
                netsV4 = {
                  name = "TEST_NETS_V4";
                  prefixes = [ "191.96.88.128/25+" ];
                };
                netsV6 = {
                  name = "TEST_NETS_V6";
                  prefixes = [ "2a0c:b641:891::/48+" ];
                };
                sessions = [
                  {
                    protocolName = "CLIENT_TEST_V4";
                    local = lan.routerCustomer4;
                    neighbor = lan.customer4;
                    families = [
                      {
                        family = "ipv4";
                        netset = "TEST_NETS_V4";
                        importLimit = 10;
                        maxPrefixLength = 26;
                      }
                    ];
                  }
                  {
                    protocolName = "CLIENT_TEST_V6";
                    local = lan.routerCustomer6;
                    neighbor = lan.customer6;
                    families = [
                      {
                        family = "ipv6";
                        netset = "TEST_NETS_V6";
                        importLimit = 10;
                        maxPrefixLength = 64;
                      }
                    ];
                  }
                ];
              }
            ];
          };
        };
      };

    neighbour =
      { ... }:
      {
        virtualisation.vlans = [
          1
          2
        ];
        networking.useNetworkd = true;
        networking.firewall.enable = false;
        networking.interfaces.eth1 = {
          ipv4.addresses = map (address: {
            inherit address;
            prefixLength = 24;
          }) [ lan.transitA4 lan.transitB4 ];
          ipv6.addresses = map (address: {
            inherit address;
            prefixLength = 64;
          }) [ lan.transitA6 lan.transitB6 lan.ibgp6 ];
          ipv6.routes = [
            {
              address = "2a0c:b641:890:ffff::1";
              prefixLength = 128;
              via = lan.router6;
            }
          ];
        };
        networking.interfaces.eth2 = {
          ipv4.addresses = [
            {
              address = lan.customer4;
              prefixLength = 24;
            }
          ];
          ipv6.addresses = [
            {
              address = lan.customer6;
              prefixLength = 64;
            }
          ];
        };
        services.bird = {
          enable = true;
          package = pkgs.bird2;
          config = ''
            router id ${lan.transitA4};
            protocol device { }

            # One table per role, so a prefix announced by two roles is not
            # reduced to a single best route before export.
            ipv4 table ta4; ipv6 table ta6;
            ipv4 table tb4; ipv6 table tb6;
            ipv4 table tc4; ipv6 table tc6;
            ipv4 table ti4; ipv6 table ti6;

            # Transit A tries to hijack a customer /48 and our aggregate.
            protocol static hijack4 { ipv4 { table ta4; }; route 191.96.88.0/24 unreachable; }
            protocol static hijack6 { ipv6 { table ta6; }; route 2a0c:b641:891::/48 unreachable; }
            # Transit B carries the rest of the Internet.
            protocol static world4 {
                ipv4 { table tb4; };
                route 8.8.8.0/24 unreachable;
                route 9.9.9.0/24 unreachable;
            }
            protocol static world6 { ipv6 { table tb6; }; route 2001:4860::/32 unreachable; }
            # The customer: one prefix inside its netset, one outside.
            protocol static cust4 { ipv4 { table tc4; }; route 191.96.88.128/26 unreachable; route 191.96.88.0/26 unreachable; }
            protocol static cust6 { ipv6 { table tc6; }; route 2a0c:b641:891::/48 unreachable; route 2a0c:b641:89f::/48 unreachable; }

            template bgp to_router { passive off; }
            protocol bgp transit_a_v4 from to_router {
                local ${lan.transitA4} as 1000; neighbor ${lan.router4} as 208674;
                ipv4 { table ta4; import all; export where source = RTS_STATIC; };
            }
            protocol bgp transit_a_v6 from to_router {
                local ${lan.transitA6} as 1000; neighbor ${lan.router6} as 208674;
                ipv6 { table ta6; import all; export where source = RTS_STATIC; };
            }
            protocol bgp transit_b_v4 from to_router {
                local ${lan.transitB4} as 1001; neighbor ${lan.router4} as 208674;
                # 9.9.9.0/24 comes with a private AS in its path.
                ipv4 { table tb4; import all; export filter {
                    if net = 9.9.9.0/24 then bgp_path.prepend(64512);
                    if source = RTS_STATIC then accept; reject;
                }; };
            }
            protocol bgp transit_b_v6 from to_router {
                local ${lan.transitB6} as 1001; neighbor ${lan.router6} as 208674;
                ipv6 { table tb6; import all; export where source = RTS_STATIC; };
            }
            protocol bgp ibgp from to_router {
                local ${lan.ibgp6} as 208674; neighbor 2a0c:b641:890:ffff::1 as 208674;
                multihop;
                ipv4 { table ti4; import all; export none; extended next hop on; };
                ipv6 { table ti6; import all; export none; };
            }
            protocol bgp customer_v4 from to_router {
                local ${lan.customer4} as 4200000001; neighbor ${lan.routerCustomer4} as 208674;
                ipv4 { table tc4; import all; export where source = RTS_STATIC; };
            }
            protocol bgp customer_v6 from to_router {
                local ${lan.customer6} as 4200000001; neighbor ${lan.routerCustomer6} as 208674;
                ipv6 { table tc6; import all; export where source = RTS_STATIC; };
            }
          '';
        };
      };
  };

  testScript = ''
    start_all()
    for proto in ("transit_a_v4", "transit_a_v6", "transit_b_v4", "transit_b_v6",
                  "customer_v4", "customer_v6", "ibgp"):
        neighbour.wait_until_succeeds(
            f"birdc show protocols {proto} | grep -q Established", timeout=120)

    def received(proto, table):
        return neighbour.succeed(f"birdc show route table {table} protocol {proto} all")

    # Transit A gets our aggregates and the customer /48, nothing else.
    neighbour.wait_until_succeeds(
        "birdc show route table ta6 protocol transit_a_v6 | grep -q 2a0c:b641:891::/48")
    a4, a6 = received("transit_a_v4", "ta4"), received("transit_a_v6", "ta6")
    print(a4, a6)
    assert "191.96.88.0/24" in a4, a4
    assert "2a0c:b641:890::/44" in a6 and "2a0c:b641:890::/48" in a6, a6
    assert "2a0c:b641:891::/48" in a6, a6
    # No route leak: transit B's routes never reach transit A.
    assert "8.8.8.0/24" not in a4, a4
    assert "2001:4860::/32" not in a6, a6
    # IPv4 customer more-specifics stay inside the /24.
    assert "191.96.88.128/26" not in a4, a4
    # Outside the customer's netset: refused on import, so never re-announced.
    assert "2a0c:b641:89f::/48" not in a6, a6
    # The customer's private AS is scrubbed: the path is ours alone.
    assert "BGP.as_path: 208674\n" in a6, a6
    assert "4200000001" not in a6, a6

    # The hijack from transit A is filtered on the router; the customer path wins.
    filtered = router.succeed("birdc show route filtered protocol TRANSIT_A_V6")
    assert "2a0c:b641:891::/48" in filtered, filtered
    best = router.succeed("birdc show route for 2a0c:b641:891::/48 primary")
    assert "CLIENT_TEST_V6" in best, best
    assert "191.96.88.0/24" in router.succeed("birdc show route filtered protocol TRANSIT_A_V4")

    # A private AS in the path is refused; an ordinary route is not.
    router.wait_until_succeeds(
        "birdc show route protocol TRANSIT_B_V4 | grep -q 8.8.8.0/24", timeout=60)
    filtered = router.succeed("birdc show route filtered protocol TRANSIT_B_V4")
    assert "9.9.9.0/24" in filtered, filtered

    # localOnly: the router uses the route itself, but iBGP peers never get it.
    router.wait_until_succeeds(
        "birdc show route primary protocol TRANSIT_B_V6 | grep -q 2001:4860::/32", timeout=60)
    neighbour.wait_until_succeeds("birdc show route table ti4 | grep -q 8.8.8.0/24", timeout=60)
    neighbour.wait_until_succeeds("birdc show route table ti6 | grep -q 2a0c:b641:891::/48", timeout=60)
    neighbour.fail("birdc show route table ti6 | grep 2001:4860::/32")
  '';
}
