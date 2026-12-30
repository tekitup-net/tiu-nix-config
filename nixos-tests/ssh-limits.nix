{ pkgs }:
# One address that opens SSH connections and says nothing does not keep the others out.
pkgs.testers.runNixOSTest {
  name = "ssh-limits";

  nodes.server = {
    imports = [ ../nixos-modules/common-host/ssh-limits.nix ];
    services.openssh = {
      enable = true;
      startWhenNeeded = true; # as on every machine of ours
    };
  };
  nodes.silent.environment.systemPackages = [ pkgs.netcat ];
  nodes.admin.environment.systemPackages = [ pkgs.netcat ];

  testScript = ''
    start_all()
    server.wait_for_open_port(22)
    silent.wait_for_unit("multi-user.target")
    admin.wait_for_unit("multi-user.target")
    banner = lambda machine: machine.succeed("(nc -w 3 server 22 < /dev/null 2>/dev/null | head -c 7) || true")
    held = lambda: int(server.succeed("systemctl list-units --no-legend --state=running 'sshd@*' | wc -l"))

    with subtest("80 connections that say nothing, from one address: 8 are let in, and the others still reach SSH"):
        silent.succeed("for i in $(seq 80); do (sleep 100 | nc server 22 > /dev/null 2>&1 &); done; sleep 3")
        assert held() == 8, held()
        assert banner(silent) == "", "one more from the same address"
        assert banner(admin) == "SSH-2.0"

    with subtest("after 30 seconds without signing in, they are closed"):
        server.wait_until_succeeds("[ $(systemctl list-units --no-legend --state=running 'sshd@*' | wc -l) = 0 ]", timeout=60)
  '';
}
