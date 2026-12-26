{ pkgs }:
# gateway-fr-mlh1 between a visitor who only has IPv4 and the server of a student who only has IPv6: the name of
# the panel leads to the server on ports 80 and 443, HTTPS ends on the server, and nothing else is reached.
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
    networking.interfaces.eth1.ipv6.addresses = [
      {
        address = "2a0c:b641:891:1::ffff";
        prefixLength = 64;
      }
    ];
    systemd.services.gateway-sites.environment = {
      LIST = pkgs.lib.mkForce "http://[${student}]:8080/list";
      DOMAIN = pkgs.lib.mkForce "sites.example";
    };
    systemd.timers.gateway-sites.enable = false; # the test says when
  };

  # The server of a student, and on port 8080 what the panel would answer.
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

  nodes.visitor.environment.systemPackages = [ pkgs.curl ];

  testScript =
    { nodes, ... }:
    let
      v4 = nodes.gateway.networking.primaryIPAddress;
    in
    ''
      start_all()
      student.wait_for_open_port(443)
      gateway.wait_for_open_port(443)
      visitor.wait_for_unit("multi-user.target")

      get = lambda name, scheme="http": f"curl -4 -sS --max-time 10 --cacert ${cert}/cert.pem --resolve {name}:80:${v4} --resolve {name}:443:${v4} {scheme}://{name}/"
      status = lambda name: visitor.succeed(get(name) + " -o /dev/null -w '%{http_code}'")

      def panel(lines):
          student.succeed(f"printf '{lines}' > /srv/list")
          gateway.succeed("systemctl start gateway-sites")

      # nginx takes the new names a moment after its reload.
      until = lambda name, code: visitor.wait_until_succeeds(f"[ $({get(name)} -o /dev/null -w '%{{http_code}}') = {code} ]", timeout=20)

      with subtest("no name yet: nothing is reached"):
          assert status("blog.sites.example") == "404"
          visitor.fail(get("blog.sites.example", "https"))

      with subtest("a name of the panel leads to the server of the student, on both ports"):
          panel("blog.sites.example ${student}\\n")
          until("blog.sites.example", 200)
          out = visitor.succeed(get("blog.sites.example"))
          assert "the blog, asked as blog.sites.example by ${nodes.visitor.networking.primaryIPAddress}" in out, out
          # The certificate is the one of the student, checked by the visitor: the gateway did not open HTTPS.
          assert "the blog, asked as blog.sites.example" in visitor.succeed(get("blog.sites.example", "https"))

      with subtest("other names, and lines that are not a server of a student, lead nowhere"):
          # nginx on the gateway itself listens on its address ::ffff... of another network: 2001:db8::1 stands for our own machines.
          panel("blog.sites.example ${student}\\nours.sites.example 2001:db8::1\\nshop.sites.example ${student}; include /etc/shadow\\n")
          assert status("blog.sites.example") == "200"
          for name in ("ours.sites.example", "shop.sites.example", "other.sites.example", "${v4}"):
              assert status(name) == "404", name
          visitor.fail(get("ours.sites.example", "https"))
          assert "left out" in gateway.succeed("journalctl -u gateway-sites --no-pager")

      with subtest("the panel does not answer: the names stay"):
          student.succeed("rm /srv/list")
          gateway.fail("systemctl start gateway-sites")
          assert status("blog.sites.example") == "200"

      with subtest("nothing changed: nginx is left alone; a name removed leads nowhere again"):
          panel("blog.sites.example ${student}\\nours.sites.example 2001:db8::1\\n")
          reloads = lambda: gateway.succeed("journalctl -u nginx --no-pager | grep -c -i reload || true").strip()
          before = reloads()
          panel("blog.sites.example ${student}\\n")
          assert reloads() == before, "reloaded for the same names"
          panel("")
          until("blog.sites.example", 404)
          visitor.fail(get("blog.sites.example", "https"))
    '';
}
