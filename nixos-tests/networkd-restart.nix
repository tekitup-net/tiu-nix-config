# A networkd restart (any deploy that changes a .netdev, or a systemd update) must
# not cut the clients' link-local addresses nor a WireGuard peer behind a NAT.
{
  pkgs,
  networkFabricModule,
}:
let
  keys = import "${pkgs.path}/nixos/tests/wireguard/snakeoil-keys.nix";
  node =
    {
      id,
      key,
      peerKey,
      wireguard ? { },
      peer ? { },
    }:
    { ... }:
    {
      imports = [ networkFabricModule ];

      virtualisation.vlans = [ 1 ];
      networking.useNetworkd = true;
      networking.useDHCP = false;
      networking.firewall.enable = false;
      networking.nftables.enable = true;
      environment.systemPackages = [ pkgs.wireguard-tools ];
      services.bird = {
        package = pkgs.bird2;
        enable = true;
        config = ''
          router id 198.51.100.${toString id};
          protocol device {}
          protocol bgp client {
            vrf "vrf-inet";
            local 169.254.1.${toString id} as ${toString (64512 + id)};
            neighbor 169.254.1.${toString (3 - id)} as ${toString (64515 - id)};
            connect delay time 1;
            ipv4 { import none; export none; };
          }
        '';
      };
      boot.kernel.sysctl = {
        "net.ipv4.tcp_l3mdev_accept" = 1;
        "net.ipv4.udp_l3mdev_accept" = 1;
        "net.ipv4.raw_l3mdev_accept" = 1;
      };

      tiu.networkFabric = {
        enable = true;
        vrfs.inet = {
          name = "vrf-inet";
          table = 100;
        };
        leakRoutes = [
          {
            vrf = "vrf-inet";
            destination = "0.0.0.0/0";
          }
        ];
        vlans.client = {
          name = "peer_client";
          id = 42;
        };
        networks = {
          "30-underlay" = {
            matchConfig.Name = "eth1";
            networkConfig = {
              VRF = "vrf-inet";
              VLAN = [ "peer_client" ];
            };
            addresses = [ { Address = "198.51.100.${toString id}/24"; } ];
          };
          "30-client" = {
            matchConfig.Name = "peer_client";
            networkConfig.VRF = "vrf-inet";
            addresses = [ { Address = "169.254.1.${toString id}/30"; } ];
          };
          "30-wg" = {
            matchConfig.Name = "wg_peer";
            networkConfig.VRF = "vrf-inet";
            addresses = [ { Address = "169.254.5.${toString id}/30"; } ];
          };
        };
        netdevs."30-wg" = {
          netdevConfig = {
            Kind = "wireguard";
            Name = "wg_peer";
          };
          wireguardConfig = {
            PrivateKeyFile = pkgs.writeText "snakeoil" key.privateKey;
          }
          // wireguard;
          wireguardPeers = [
            (
              {
                PublicKey = peerKey.publicKey;
                AllowedIPs = [ "0.0.0.0/0" ];
              }
              // peer
            )
          ];
        };
      };
    };
in
pkgs.testers.runNixOSTest {
  name = "networkd-restart";

  nodes = {
    router = node {
      id = 1;
      key = keys.peer0;
      peerKey = keys.peer1;
      wireguard.ListenPort = 51820;
    };
    remote = node {
      id = 2;
      key = keys.peer1;
      peerKey = keys.peer0;
      peer = {
        Endpoint = "198.51.100.1:51820";
        PersistentKeepalive = 25;
      };
    };
  };

  testScript = ''
    links = {"client": "169.254.1", "wg": "169.254.5"}

    start_all()
    for net in links.values():
        remote.wait_until_succeeds(f"ip vrf exec vrf-inet ping -c1 -W1 {net}.1", timeout=60)
    router.wait_for_unit("wireguard-endpoints.service")
    assert not remote.succeed("systemctl list-unit-files 'wireguard-endpoints*' --no-legend || :").strip()

    router.wait_until_succeeds("birdc show protocols client | grep Established", timeout=60)
    session = router.succeed("birdc show protocols client | grep Established")

    # From the router, as BFD does there: that traffic is what redials the peer.
    # One ping per packet, because a single one quits on the first send error.
    for name, net in links.items():
        router.succeed(
            f"systemd-run --unit=ping-{name} sh -c 'PATH=/run/current-system/sw/bin; "
            f"for _ in $(seq 150); do ip vrf exec vrf-inet ping -c1 -W1 {net}.2 >/dev/null 2>&1 "
            f"&& date +%s.%N; sleep 0.1; done > /tmp/{name}; date +%s.%N >> /tmp/{name}'")
    router.sleep(2)
    router.succeed("systemctl restart systemd-networkd.service")
    for name in links:
        router.wait_until_fails(f"systemctl is-active ping-{name}", timeout=60)
        # The last line is the end of the run: silence up to there counts too.
        times = [float(t) for t in router.succeed(f"cat /tmp/{name}").split()]
        gap = max(b - a for a, b in zip(times, times[1:]))
        print(f"RESULT {name}: longest gap {gap:.1f}s")
        # WireGuard needs a new handshake, and a lost ping holds the loop for a second.
        assert gap < {"client": 1, "wg": 5}[name], name
    assert router.succeed("birdc show protocols client | grep client") == session, "BGP reset"
    router.succeed("test -z \"$(systemctl --failed --no-legend)\"")
  '';
}
