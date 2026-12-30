{ pkgs }:
# gateway-fr-mlh1 between a visitor who only has IPv4 and the server of a student who only has IPv6: a name of
# the panel leads to the server on ports 80 and 443, HTTPS ends on the server, a port of the panel leads to a
# port of the server, and nothing else is reached.
let
  # The certificate of the student: the gateway never has its key.
  cert = pkgs.runCommand "cert" { nativeBuildInputs = [ pkgs.openssl ]; } ''
    mkdir $out
    openssl req -x509 -newkey rsa:2048 -nodes -days 3650 -subj /CN=blog.sites.example \
      -addext subjectAltName=DNS:blog.sites.example -keyout $out/key.pem -out $out/cert.pem
  '';
  student = "2a0c:b641:891:1::5";
in
pkgs.testers.runNixOSTest {
  name = "gateway";

  nodes.gateway = {
    imports = [ ../nixos-configurations/gateway-fr-mlh1/gateway.nix ];
    networking.nftables.enable = true; # as on every machine of ours: the limit for one visitor is written for it
    networking.interfaces.eth1.ipv6.addresses = [
      {
        address = "2a0c:b641:891:1::ffff";
        prefixLength = 64;
      }
    ];
    systemd.services.gateway-lists.environment = {
      PANEL = pkgs.lib.mkForce "http://[${student}]:8080";
      DOMAIN = pkgs.lib.mkForce "sites.example";
    };
    systemd.timers.gateway-lists.enable = false; # the test says when
  };

  # The server of a student, with a website and SSH, and on port 8080 what the panel would answer.
  nodes.student = {
    networking.interfaces.eth1.ipv6.addresses = [
      {
        address = student;
        prefixLength = 64;
      }
    ];
    networking.firewall.allowedTCPPorts = [
      80
      443
      8080
    ];
    # Over UDP, the server says again what it hears.
    networking.firewall.allowedUDPPorts = [ 5000 ];
    systemd.services.echo = {
      wantedBy = [ "multi-user.target" ];
      serviceConfig.ExecStart = "${pkgs.socat}/bin/socat UDP6-LISTEN:5000,fork,reuseaddr EXEC:cat";
    };
    environment.systemPackages = [ pkgs.netcat ];
    services.openssh.enable = true;
    systemd.tmpfiles.rules = [ "d /srv 0755 nginx nginx -" ];
    services.nginx = {
      enable = true;
      virtualHosts."blog.sites.example" = {
        addSSL = true;
        sslCertificate = "${cert}/cert.pem";
        sslCertificateKey = "${cert}/key.pem";
        locations."/".return = "200 'the blog, asked as $host by $http_x_forwarded_for\\n'";
      };
      virtualHosts.panel = {
        listen = [
          {
            addr = "[::]";
            port = 8080;
          }
        ];
        root = "/srv";
      };
    };
  };

  nodes.visitor.environment.systemPackages = [
    pkgs.curl
    pkgs.netcat
  ];

  testScript =
    { nodes, ... }:
    let
      v4 = nodes.gateway.networking.primaryIPAddress;
      me = nodes.visitor.networking.primaryIPAddress;
    in
    ''
      start_all()
      student.wait_for_open_port(443)
      student.wait_for_open_port(22)
      gateway.wait_for_open_port(443)
      visitor.wait_for_unit("multi-user.target")

      get = lambda name, scheme="http": f"curl -4 -sS --max-time 10 --cacert ${cert}/cert.pem --resolve {name}:80:${v4} --resolve {name}:443:${v4} {scheme}://{name}/"
      status = lambda name, scheme="http": visitor.succeed(get(name, scheme) + " -o /dev/null -w '%{http_code}'")
      # What answers on a port of the gateway: the first line that SSH sends, or nothing.
      banner = lambda port: visitor.succeed(f"(nc -w 3 ${v4} {port} < /dev/null 2>/dev/null | head -c 7) || true")

      def panel(sites="", ports=""):
          student.succeed(f"printf '{sites}' > /srv/sites; printf '{ports}' > /srv/ports")
          gateway.succeed("systemctl start gateway-lists")

      # nginx takes the new lists a moment after its reload, and an old worker may still answer once: three times in a row.
      until = lambda name, code: visitor.wait_until_succeeds(f"for i in 1 2 3; do [ $({get(name)} -o /dev/null -w '%{{http_code}}') = {code} ] || exit 1; done", timeout=20)

      with subtest("nothing in the panel yet: nothing is reached, and the gateway says that it is up"):
          panel()
          out = visitor.succeed("curl -sS -m 10 -H 'Host: 191.96.88.70' http://${v4}/healthz")
          assert out == "ok", repr(out)
          assert status("blog.sites.example") == "404"
          visitor.fail(get("blog.sites.example", "https"))
          assert banner(20001) == ""

      with subtest("a name of the panel leads to the server of the student, on both ports"):
          panel("blog.sites.example ${student}\\n")
          until("blog.sites.example", 200)
          out = visitor.succeed(get("blog.sites.example"))
          assert "the blog, asked as blog.sites.example by ${me}" in out, out
          # The certificate is the one of the student, checked by the visitor: the gateway did not open HTTPS.
          assert "the blog, asked as blog.sites.example" in visitor.succeed(get("blog.sites.example", "https"))

      with subtest("a port of the panel leads to the port of the server"):
          panel("blog.sites.example ${student}\\n", "20001 ${student} 22\\n")
          visitor.wait_until_succeeds("nc -w 3 ${v4} 20001 < /dev/null | grep -q ^SSH-2.0", timeout=20)
          assert banner(20002) == ""

      with subtest("lines that are not a server of a student lead nowhere"):
          # 2001:db8::1 stands for our own machines.
          panel(
              "blog.sites.example ${student}\\nours.sites.example 2001:db8::1\\nshop.sites.example ${student}; include /etc/shadow\\n",
              "20001 ${student} 22\\n20002 2001:db8::1 22\\n22 ${student} 22\\n20003 ${student} 22; }\\n20001 ${student} 80\\n",
          )
          assert status("blog.sites.example") == "200" and banner(20001) == "SSH-2.0"
          for name in ("ours.sites.example", "shop.sites.example", "other.sites.example", "${v4}"):
              assert status(name) == "404", name
          for port in (20002, 20003):
              assert banner(port) == "", port
          visitor.fail(get("ours.sites.example", "https"))
          # Port 22 of the gateway is its own SSH, not the one of the student.
          assert gateway.succeed("ss -ltnp 'sport = :22' | grep -c nginx || true").strip() == "0"
          assert gateway.succeed("journalctl -u gateway-lists --no-pager | grep -c 'left out'").strip() == "6"

      with subtest("a UDP port leads to the server, and one visitor does not take all of its conversations"):
          panel("blog.sites.example ${student}\\n", "20001 ${student} 22\\n20010 ${student} 5000 udp\\n")
          said = lambda machine: machine.succeed("(echo hello | nc -u -w 2 ${v4} 20010) || true").strip()
          visitor.wait_until_succeeds("echo hello | nc -u -w 2 ${v4} 20010 | grep -q hello", timeout=20)
          # 60 conversations at once from one address: 32 at most get to the server.
          visitor.succeed("for i in $(seq 60); do (echo hello | nc -u -w 4 ${v4} 20010 > /tmp/udp$i 2>/dev/null &); done; sleep 6")
          answered = int(visitor.succeed("cat /tmp/udp* | grep -c hello || true"))
          assert 0 < answered <= 32, answered
          assert said(visitor) == "", "one more from the same address"
          assert said(student) == "hello", "somebody else still gets in"
          # The same rule for TCP and for IPv6, not played here.
          assert gateway.succeed("nft list chain inet gateway-visitors input | grep -c 'ct count over'").strip() == "4"
          assert status("blog.sites.example") == "200" and banner(20001) == "SSH-2.0"

      with subtest("the panel does not answer: everything stays"):
          student.succeed("rm /srv/ports")
          gateway.fail("systemctl start gateway-lists")
          assert status("blog.sites.example") == "200" and banner(20001) == "SSH-2.0"

      with subtest("nothing changed: nginx is left alone"):
          panel("blog.sites.example ${student}\\n", "20001 ${student} 22\\n")
          reloads = lambda: gateway.succeed("journalctl -u nginx --no-pager | grep -c -i reload || true").strip()
          before = reloads()
          panel("blog.sites.example ${student}\\n", "20001 ${student} 22\\n")
          assert reloads() == before, "reloaded for the same lists"

      with subtest("every student with every port: nginx holds them"):
          student.succeed("for p in $(seq 20000 20599); do echo \"$p ${student} 22\"; done > /srv/ports")
          gateway.succeed("systemctl start gateway-lists")
          visitor.wait_until_succeeds("nc -w 3 ${v4} 20599 < /dev/null | grep -q ^SSH-2.0", timeout=30)
          assert banner(20000) == "SSH-2.0" and status("blog.sites.example", "https") == "200"
          gateway.succeed("systemctl restart nginx")
          gateway.wait_for_open_port(20599)
          assert banner(20300) == "SSH-2.0"

      with subtest("a name and a port removed lead nowhere again"):
          panel()
          until("blog.sites.example", 404)
          visitor.fail(get("blog.sites.example", "https"))
          visitor.wait_until_succeeds("! nc -w 3 ${v4} 20001 < /dev/null 2>/dev/null | grep -q ^SSH", timeout=20)
    '';
}
