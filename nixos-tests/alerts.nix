{ pkgs }:
# The alerts end to end: one node plays the routers, the Internet, Discord and Bark, and
# breaks things one after the other.
let
  scripts = pkgs.callPackage ../nixos-configurations/noc-fr-mlh1/source.nix { };
  certificate = pkgs.runCommand "certificate" { nativeBuildInputs = [ pkgs.openssl ]; } ''
    mkdir $out
    openssl req -x509 -newkey rsa:2048 -nodes -days 3650 -subj /CN=tekitup.net \
      -addext subjectAltName=DNS:tekitup.net,DNS:geofeed.tekitup.net,DNS:panel.tekitup.net,DNS:mail.tekitup.net,DNS:paheko.tekitup.net,DNS:passbolt.tekitup.net,DNS:status.tekitup.net \
      -addext keyUsage=critical,digitalSignature,keyCertSign \
      -keyout $out/key.pem -out $out/cert.pem
  '';
  # Files in /tmp steer it: cut (silent interfaces), idle (BGP sessions that are down),
  # nosite (the website answers an error), nodiscord (Discord refuses). It stores what "Discord" receives in /tmp/posts and what "Bark" does in /tmp/rings.
  fakes = pkgs.writeText "fakes.py" ''
    import json, os, ssl, sys, threading, time
    from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer

    sys.path.insert(0, "${scripts}")
    import weathermap as w

    names = {n for l in w.BACKBONE for n in l[4] + l[5]} | {n for l in w.EDGE + w.PORTS for n in l[4]}

    def lines(path):
        return open(path).read().split() if os.path.exists(path) else []

    class Handler(BaseHTTPRequestHandler):
        def answer(self, code, text=""):
            self.send_response(code)
            self.end_headers()
            self.wfile.write(text.encode())

        def do_GET(self):
            if self.path == "/metrics":
                cut = lines("/tmp/cut")
                self.answer(200, "".join(
                    f'node_network_{way}_bytes_total{{device="{n}"}} {0 if n in cut else int(time.time() * 1000)}\n'
                    for n in names for way in ("receive", "transmit")))
            elif self.path in ("/", "/geofeed.txt"):
                self.answer(500 if self.path == "/" and self.headers["Host"] == "tekitup.net" and os.path.exists("/tmp/nosite") else 200)
            else:
                idle = lines("/tmp/idle")
                self.answer(200, "".join(
                    f"{n} BGP --- {'start' if n in idle else 'up'} 2026-12-09 15:00:34 X\n"
                    for n in ("BGP_Webconex_V4", "iBGP_fr_mrs1")))

        def do_POST(self):
            body = self.rfile.read(int(self.headers["Content-Length"]))
            if self.path == "/push":
                push = json.loads(body)
                if push["device_key"] == "wrong":
                    return self.answer(400)
                with open("/tmp/rings", "a") as file:
                    file.write(f"{push['device_key']} {push.get('sound')} {push['title']}\n")
                return self.answer(200)
            if os.path.exists("/tmp/nodiscord"):
                return self.answer(500)
            with open("/tmp/posts", "a") as file:
                for embed in json.loads(body)["embeds"]:
                    kind = {0xD92D20: "RED", 0x079455: "GREEN"}[embed["color"]]
                    file.write("".join(f"{kind} {line}\n" for line in embed["description"].split("\n")))
            self.answer(204)

    for port in (80, 8000, 9000, 9100):  # 80: the gateway
        threading.Thread(target=ThreadingHTTPServer(("0.0.0.0", port), Handler).serve_forever).start()
    context = ssl.create_default_context(ssl.Purpose.CLIENT_AUTH)
    context.load_cert_chain("${certificate}/cert.pem", "${certificate}/key.pem")
    site = ThreadingHTTPServer(("0.0.0.0", 443), Handler)
    site.socket = context.wrap_socket(site.socket, server_side=True)
    threading.Thread(target=site.serve_forever).start()
  '';
in
pkgs.testers.runNixOSTest {
  name = "alerts";

  nodes = {
    world = {
      virtualisation.vlans = [ 1 ];
      networking.useNetworkd = true;
      networking.useDHCP = false;
      networking.firewall.enable = false;
      systemd.network.networks."10-eth1" = {
        matchConfig.Name = "eth1";
        addresses = map (Address: { inherit Address; }) [
          "191.96.88.1/24"
          "191.96.88.2/24"
          "191.96.88.3/24"
          "191.96.88.4/24"
          "191.96.88.64/24"
          "191.96.88.65/24"
          "191.96.88.68/24"
          "191.96.88.69/24"
          "191.96.88.70/24"
          "191.96.88.126/24"
          "1.1.1.1/32"
          "2a0c:b641:890:ffff::1/64"
          "2a0c:b641:890:ffff::2/64"
          "2a0c:b641:890:ffff::3/64"
          "2a0c:b641:890:ffff::4/64"
          "2a0c:b641:891:ffff::1/64"
          "2a0c:b641:891:203::2/64"
          "2a0c:b641:891:204::2/64"
          "2a0c:b641:891:205::2/64"
          "2606:4700:4700::1111/128"
        ];
        routes = [ { Destination = "2a0c:b641:891:202::/64"; } ];
      };
      systemd.services.fakes = {
        wantedBy = [ "multi-user.target" ];
        serviceConfig.ExecStart = "${pkgs.python3}/bin/python3 -B ${fakes}";
      };
    };
    dus =
      { lib, ... }:
      {
        imports = [ ../nixos-configurations/noc-fr-mlh1/alerts.nix ];
        tiu.alerts.onlyMulhouse = true;
        virtualisation.vlans = [ 1 ];
        networking.useNetworkd = true;
        networking.useDHCP = false;
        systemd.network.networks."10-eth1" = {
          matchConfig.Name = "eth1";
          addresses = [ { Address = "191.96.88.10/24"; } ];
          routes = [
            {
              Destination = "0.0.0.0/0";
              Scope = "link";
            }
          ];
        };
        systemd.services.alerts = {
          environment = {
            INTERVAL = "2";
            BARK = "http://191.96.88.1:9100/push";
            HOURS = "0-24"; # whatever the time the test runs at
          };
          wantedBy = lib.mkForce [ ];
        };
      };
    noc =
      { lib, ... }:
      {
        imports = [ ../nixos-configurations/noc-fr-mlh1/alerts.nix ];
        virtualisation.vlans = [ 1 ];
        networking.useNetworkd = true;
        networking.useDHCP = false;
        networking.hosts."191.96.88.68" = [
          "tekitup.net"
          "geofeed.tekitup.net"
          "mail.tekitup.net"
          "paheko.tekitup.net"
          "passbolt.tekitup.net"
          "status.tekitup.net"
        ];
        networking.hosts."191.96.88.69" = [ "panel.tekitup.net" ];
        security.pki.certificateFiles = [ "${certificate}/cert.pem" ];
        systemd.network.networks."10-eth1" = {
          matchConfig.Name = "eth1";
          addresses = [
            { Address = "191.96.88.67/24"; }
            { Address = "2a0c:b641:891:202::2/64"; }
          ];
          routes = [
            {
              Destination = "0.0.0.0/0";
              Scope = "link";
            }
            { Destination = "::/0"; }
          ];
        };
        systemd.services.alerts = {
          environment = {
            INTERVAL = "2";
            BARK = "http://191.96.88.1:9100/push";
            HOURS = "0-24"; # whatever the time the test runs at
          };
          wantedBy = lib.mkForce [ ];
        };
      };
  };

  testScript = ''
    start_all()
    noc.succeed("cd ${scripts} && ${pkgs.python3}/bin/python3 -B alerts.py --self-test")
    noc.succeed("mkdir -p /run/secrets && echo http://191.96.88.1:9000/hook > /run/secrets/discord_webhook && echo key1 wrong key2 > /run/secrets/bark_keys && chmod 600 /run/secrets/*")
    world.wait_for_open_port(9100)
    world.wait_for_open_port(443)
    for address in ("191.96.88.126", "1.1.1.1", "2606:4700:4700::1111", "2a0c:b641:891:ffff::1"):
        noc.wait_until_succeeds(f"ping -c1 -W1 {address}", timeout=60)
    noc.succeed("systemctl start alerts")
    dus.succeed("mkdir -p /run/secrets && echo key1 > /run/secrets/bark_keys")
    dus.wait_until_succeeds("ping -c1 -W1 191.96.88.67", timeout=60)
    dus.succeed("systemctl start alerts")

    def wait(text):
        world.wait_until_succeeds(f"grep -qF '{text}' /tmp/posts", timeout=60)

    def rings():
        return world.succeed("cat /tmp/rings 2>/dev/null || true").splitlines()

    def wait_ring(*expected):
        """The next rings are these and no others."""
        global rung
        rung += expected
        with world.nested(f"waiting for {expected}"):
            retry(lambda _: len(rings()) >= len(rung), timeout_seconds=90)
        assert rings() == rung, rings()

    rung = []

    # All is well: silence.
    world.sleep(14)
    world.fail("test -e /tmp/posts || test -e /tmp/rings")

    world.succeed("ip addr del 191.96.88.126/24 dev eth1; echo BGP_Webconex_V4 > /tmp/idle; echo gre_fr_mlh1_v4 > /tmp/cut; touch /tmp/nosite")
    wait("RED **Smolder**: not answering ping")
    wait("RED **fr-par1**: BGP session BGP_Webconex_V4 down")
    wait("RED **Link fr-par1 – fr-mlh1 (GRE over IPv4)**: down, traffic is on the backup")
    wait("RED **https://tekitup.net/**: not answering")

    # It ends while Discord is out of reach: the message comes later.
    world.succeed("touch /tmp/nodiscord; rm /tmp/idle /tmp/cut /tmp/nosite; ip addr add 191.96.88.126/24 dev eth1")
    world.sleep(10)
    world.fail("grep GREEN /tmp/posts")
    world.succeed("rm /tmp/nodiscord")
    wait("GREEN **Smolder**: not answering ping")
    wait("GREEN **fr-par1**: BGP session BGP_Webconex_V4 down")
    wait("GREEN **Link fr-par1 – fr-mlh1 (GRE over IPv4)**")
    wait("GREEN **https://tekitup.net/**")

    world.sleep(8)
    posts = world.succeed("cat /tmp/posts")
    print(posts)
    # One alert and one recovery each; the fake answers the same for the 4 BIRD routers.
    assert posts.count("RED **Smolder**") == 1 and posts.count("RED") == posts.count("GREEN") == 7, posts
    # With the website down, the rest was not worth more than Discord.
    assert rings() == [], rings()

    # The panel does not ring: the VMs of the students keep running without it.
    world.succeed("ip addr del 191.96.88.69/24 dev eth1; ip addr del 2a0c:b641:891:204::2/64 dev eth1")
    wait("RED **https://panel.tekitup.net/healthz**: not answering")
    wait("RED **panel-fr-mlh1 (IPv6)**: not answering ping")
    world.wait_until_succeeds("grep -q 'key2 None .*roblem' /tmp/rings", timeout=60)
    world.succeed("ip addr add 191.96.88.69/24 dev eth1; ip addr add 2a0c:b641:891:204::2/64 dev eth1")
    wait("GREEN **https://panel.tekitup.net/healthz**")
    wait("GREEN **panel-fr-mlh1 (IPv6)**")
    rung = rings()
    assert all(" None " in ring and "roblem" in ring for ring in rung), rung

    # Nor does the gateway: the servers keep running, their websites and ports are cut.
    world.succeed("ip addr del 191.96.88.70/24 dev eth1")
    wait("RED **http://191.96.88.70/healthz**: not answering")
    wait("RED **gateway-fr-mlh1 (IPv4)**: not answering ping")
    world.succeed("ip addr add 191.96.88.70/24 dev eth1")
    wait("GREEN **http://191.96.88.70/healthz**")
    wait("GREEN **gateway-fr-mlh1 (IPv4)**")
    rung = rings()
    assert all(" None " in ring for ring in rung), rung

    # A router that only lost IPv4 is a plain notification.
    world.succeed("ip addr del 191.96.88.3/24 dev eth1")
    wait("RED **fr-par1 (IPv4)**")
    wait_ring("key1 None Problem", "key2 None Problem")
    world.succeed("ip addr del 2a0c:b641:890:ffff::3/64 dev eth1")
    wait_ring("key1 astreinte-6-pager fr-par1 is down", "key2 astreinte-6-pager fr-par1 is down")
    world.succeed("ip addr add 191.96.88.3/24 dev eth1; ip addr add 2a0c:b641:890:ffff::3/64 dev eth1")
    wait_ring("key1 None fr-par1 is back", "key2 None fr-par1 is back")

    # Everything answers, but late: the traffic takes another way. Worth a notification, and nothing rings.
    world.succeed("tc qdisc add dev eth1 root netem delay 60ms")
    wait("RED **Latency to fr-par1 (IPv4)**: over 20 ms")
    wait("RED **Latency to fr-mrs1 (IPv6)**: over 50 ms")
    world.succeed("tc qdisc del dev eth1 root")
    wait("GREEN **Latency to fr-par1 (IPv4)**")
    wait("GREEN **Latency to fr-mrs1 (IPv6)**")
    assert "not answering ping" not in world.succeed("grep -h Latency /tmp/posts"), "slow, not down"
    assert len(rings()) > len(rung) and all(" None " in ring and "roblem" in ring for ring in rings()[len(rung):]), rings()
    rung = rings()

    # Mulhouse is cut off: de-dus1 rings, the NOC sees everything down but stays quiet.
    world.succeed("ip addr del 191.96.88.2/24 dev eth1; ip addr del 191.96.88.64/24 dev eth1")
    noc.block()
    wait_ring("key1 astreinte-6-pager Mulhouse is down")
    noc.unblock()
    world.succeed("ip addr add 191.96.88.2/24 dev eth1; ip addr add 191.96.88.64/24 dev eth1")
    wait_ring("key1 None Mulhouse is back")

    # Only the NOC is down.
    noc.block()
    wait_ring("key1 astreinte-6-pager The NOC is down")
    noc.unblock()
    wait_ring("key1 None The NOC is back")
    world.sleep(8)
    assert rings() == rung, rings()

    journal = dus.succeed("journalctl -u alerts --no-pager")
    assert "key1" not in journal and "Traceback" not in journal, journal
    journal = noc.succeed("journalctl -u alerts --no-pager")
    assert "Discord: HTTPError 500" in journal and "/hook" not in journal and "key1" not in journal and "Bark: HTTPError 400" in journal and "Traceback" not in journal, journal
  '';
}
