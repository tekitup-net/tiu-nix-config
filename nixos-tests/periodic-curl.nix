{ pkgs }:
# The heartbeat reaches the address that a file holds, and the unit that every account can read does not show it.
pkgs.testers.runNixOSTest {
  name = "periodic-curl";

  nodes.machine = {
    imports = [ ../nixos-modules/periodic-curl ];
    tiu.periodicCurl = {
      enable = true;
      urlFile = "/run/heartbeat-url";
      interval = "2s";
    };
    # What sops does on a real machine: a file of root alone.
    systemd.tmpfiles.rules = [
      "f /run/heartbeat-url 0400 root root - http://localhost:8000/the-secret-path"
      "f /srv/the-secret-path 0444 root root -"
    ];
    systemd.services.listener = {
      wantedBy = [ "multi-user.target" ];
      serviceConfig.ExecStart = "${pkgs.python3}/bin/python3 -m http.server 8000 --directory /srv";
    };
  };

  testScript = ''
    machine.wait_for_unit("listener.service")
    machine.wait_until_succeeds("journalctl -u listener | grep -q 'GET /the-secret-path HTTP/1.1\" 200'", timeout=60)
    shown = machine.succeed("systemctl cat tiu-periodic-curl.service tiu-periodic-curl.timer; systemctl show tiu-periodic-curl.service; cat $(systemctl show -P ExecStart tiu-periodic-curl.service | grep -oE '/nix/store/[^ ;]+' | head -1)")
    assert "the-secret-path" not in shown and "--config" in shown, shown
    machine.fail("su -s /bin/sh nobody -c 'cat /run/heartbeat-url'")
  '';
}
