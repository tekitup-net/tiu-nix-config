{ pkgs, self }:
# The web and panel VMs behind router-fr-mlh1, with the addresses, routes and VLANs of the
# real configurations: a stranger must reach them over IPv4 and IPv6, and a student only
# their own VM. The addresses without a machine must not loop between the router and OPNsense.
let
  inherit (pkgs) lib;
  routerConfig = self.nixosConfigurations.router-fr-mlh1.config;
  router = routerConfig.systemd.network;
  vlan = name: {
    inherit (lib.findFirst (n: n.netdevConfig.Name == name) null (lib.attrValues router.netdevs))
      netdevConfig
      vlanConfig
      ;
  };
  plain = {
    networking.useNetworkd = true;
    networking.useDHCP = false;
    networking.nftables.enable = true;
  };
  # What provision-fr-mlh1 uses to talk to the panel, made for this test.
  key = pkgs.runCommand "key" { } ''
    mkdir $out
    ${pkgs.openssh}/bin/ssh-keygen -q -t ed25519 -N "" -f $out/key
  '';
  panelPackage = pkgs.callPackage ../nixos-configurations/panel-fr-mlh1/package.nix { };
  vm = vlanId: host: module: {
    imports = [
      plain
      module
      {
        options.environment.persistence = lib.mkOption { type = lib.types.anything; };
        options.sops = lib.mkOption { type = lib.types.anything; };
      }
    ];
    # In production, Proxmox tags the frames.
    systemd.network = {
      netdevs."20-uplink" = {
        netdevConfig = {
          Kind = "vlan";
          Name = "uplink";
        };
        vlanConfig.Id = vlanId;
      };
      networks = {
        "10-eth1" = {
          matchConfig.Name = "eth1";
          networkConfig.VLAN = [ "uplink" ];
        };
        "30-uplink" = {
          matchConfig.Name = "uplink";
          inherit (self.nixosConfigurations.${host}.config.systemd.network.networks."30-uplink")
            networkConfig
            addresses
            routes
            ;
        };
      };
    };
  };
  sameNetwork = name: {
    inherit (router.networks.${name})
      matchConfig
      networkConfig
      addresses
      routes
      ;
  };
in
pkgs.testers.runNixOSTest {
  name = "web";

  nodes = {
    router = {
      imports = [ plain ];
      virtualisation.vlans = [
        1
        2
      ];
      networking.firewall.enable = false;
      networking.nftables.tables.no-loop = {
        inherit (routerConfig.networking.nftables.tables.no-loop) family content;
      };
      boot.kernel.sysctl = {
        "net.ipv4.conf.all.forwarding" = 1;
        "net.ipv6.conf.all.forwarding" = 1;
      };
      systemd.network = {
        netdevs."30-vm-191-68" = vlan "vm_191_68";
        netdevs."30-vm-191-69" = vlan "vm_191_69";
        netdevs."30-opnsense-wan" = vlan "opnsense_wan";
        networks = {
          "10-trunk" = {
            matchConfig.Name = "eth1";
            networkConfig.VLAN = [
              "vm_191_68"
              "vm_191_69"
              "opnsense_wan"
            ];
          };
          "10-outside" = {
            matchConfig.Name = "eth2";
            addresses = [
              { Address = "198.51.100.1/24"; }
              { Address = "2001:db8::1/64"; }
            ];
          };
          "30-vm-191-68" = sameNetwork "30-vm-191-68";
          "30-vm-191-69" = sameNetwork "30-vm-191-69";
          "30-opnsense-wan" = sameNetwork "30-opnsense-wan";
        };
      };
    };
    opnsense = {
      imports = [ plain ];
      networking.firewall.enable = false;
      boot.kernel.sysctl = {
        "net.ipv4.conf.all.forwarding" = 1;
        "net.ipv6.conf.all.forwarding" = 1;
      };
      systemd.network = {
        netdevs."20-wan" = {
          netdevConfig = {
            Kind = "vlan";
            Name = "wan";
          };
          vlanConfig.Id = 200;
        };
        networks = {
          "10-eth1" = {
            matchConfig.Name = "eth1";
            networkConfig.VLAN = [ "wan" ];
          };
          "30-wan" = {
            matchConfig.Name = "wan";
            addresses = [
              { Address = "169.254.1.2/30"; }
              { Address = "191.96.88.65/32"; }
              { Address = "fe80::200:2/64"; }
              { Address = "2a0c:b641:891:200::65/128"; }
            ];
            routes = [
              { Gateway = "169.254.1.1"; }
              { Gateway = "fe80::200:1"; }
            ];
          };
        };
      };
    };
    web = vm 203 "web-fr-mlh1" ../nixos-configurations/web-fr-mlh1/web.nix;
    panel = {
      imports = [ (vm 204 "panel-fr-mlh1" ../nixos-configurations/panel-fr-mlh1/panel.nix) ];
      services.openssh.enable = true;
      users.users.pve-panel.openssh.authorizedKeys.keyFiles = [ "${key}/key.pub" ];
      sops.secrets."panel.env".path = pkgs.writeText "panel.env" ''
        JWT_SECRET=only-for-this-test-only-for-this-test
        PVE_TOKEN_SECRET=x
        INITIAL_ADMIN_PASSWORD=admin-password
      '';
      systemd.services.pve-panel.environment = {
        PVE_URL = lib.mkForce "http://127.0.0.1:8006";
        INITIAL_ADMIN_REQUIRE_2FA = lib.mkForce "false";
      };
      # The panel's own fake Proxmox: VM 101 is stopped, VM 102 is running.
      systemd.services.proxmox = {
        wantedBy = [ "multi-user.target" ];
        script = ''
          ${pkgs.nodejs_24}/bin/node -e 'import("${panelPackage}/lib/node_modules/pve-panel/test/support/mock-pve.mjs").then((m) => m.startMockPve({ port: 8006 }))'
        '';
      };
    };
    stranger = {
      imports = [ plain ];
      virtualisation.vlans = [ 2 ];
      systemd.network.networks."10-eth1" = {
        matchConfig.Name = "eth1";
        addresses = [
          { Address = "198.51.100.2/24"; }
          { Address = "2001:db8::2/64"; }
        ];
        routes = [
          { Gateway = "198.51.100.1"; }
          { Gateway = "2001:db8::1"; }
        ];
      };
    };
  };

  testScript = ''
    import json
    import re

    start_all()
    web.wait_for_unit("nginx.service")

    site = "${../nixos-configurations/web-fr-mlh1/website}"
    index = stranger.succeed(f"cat {site}/index.html")
    files = {f for f in re.findall(r'assets/[\w.-]+', index)}
    assert len(files) >= 5, files

    for address in ("191.96.88.68", "[2a0c:b641:891:203::2]"):
        def curl(url, options=""):
            return (f"curl -sk -m 10 --resolve '*:80:{address}' --resolve '*:443:{address}' {options} {url}")

        stranger.wait_until_succeeds(curl("https://tekitup.net/", "-f"), timeout=60)
        assert stranger.succeed(curl("https://tekitup.net/", "-f")) == index
        for file in files:
            stranger.succeed(curl(f"https://tekitup.net/{file}", "-f") + f" | cmp - {site}/{file}")
        assert "191.96.88.0/24,FR," in stranger.succeed(curl("https://geofeed.tekitup.net/geofeed.txt", "-f"))
        for url in ("http://tekitup.net/", "http://geofeed.tekitup.net/geofeed.txt"):
            headers = stranger.succeed(curl(url, "-I"))
            assert " 301 " in headers and "ocation: https" in headers, headers
        headers = stranger.succeed(curl("https://geofeed.tekitup.net/geofeed.txt", "-I"))
        assert "text/plain" in headers, headers

    # The VM can reach the Internet, from its public addresses.
    web.succeed("ping -c1 -W2 198.51.100.2", "ping -c1 -W2 2001:db8::2")
    assert "src 191.96.88.68" in web.succeed("ip route get 198.51.100.2")

    # The panel: the admin gives VM 101 to one student and VM 102 to another.
    panel.wait_for_unit("nginx.service")
    panel.wait_for_open_port(3001)
    panel.wait_for_open_port(8006)

    def call(machine, who, method, url, body=None, options=""):
        data = f"-H 'content-type: application/json' -d '{json.dumps(body)}'" if body is not None else ""
        out = machine.succeed(f"curl -sk -m 20 -w '\\n%{{http_code}}' -b /tmp/{who} -c /tmp/{who} -X {method} {data} {options} {url}")
        text, code = out.rsplit("\n", 1)
        return int(code), text

    admin = "http://127.0.0.1:3001/api"
    assert call(panel, "admin", "POST", f"{admin}/auth/login", {"email": "noc@tekitup.net", "password": "admin-password"})[0] == 200
    for student, vmid in (("ada", 101), ("bob", 102)):
        code, text = call(panel, "admin", "POST", f"{admin}/admin/users", {"email": f"{student}@example.org", "password": f"{student}-password"})
        assert code == 201, text
        code, text = call(panel, "admin", "PUT", f"{admin}/admin/vms/{vmid}", {"userId": json.loads(text)["id"]})
        assert code == 200, text

    site = "https://panel.tekitup.net"
    for address in ("191.96.88.69", "[2a0c:b641:891:204::2]"):
        to = f"--resolve '*:443:{address}' --resolve '*:80:{address}'"
        stranger.wait_until_succeeds(f"curl -skf -m 10 {to} {site}/healthz", timeout=60)
        assert "TekitUp" in call(stranger, "nobody", "GET", f"{site}/api/brand", options=to)[1]
        assert call(stranger, "nobody", "GET", "http://panel.tekitup.net/", options=to)[0] == 301
        assert f"location: {site}/" in stranger.succeed(f"curl -ski -m 10 {to} https://pve.tekitup.net/").lower()
        assert call(stranger, "nobody", "GET", f"{site}/api/vms", options=to)[0] == 401
        assert call(stranger, "ada", "GET", f"{site}/api/admin/users", options=to)[0] == 404
        for port in (3000, 3001, 8006):
            stranger.fail(f"curl -s -m 5 http://{address}:{port}/")

        assert call(stranger, "ada", "POST", f"{site}/api/auth/login", {"email": "ada@example.org", "password": "ada-password"}, to)[0] == 200
        code, text = call(stranger, "ada", "GET", f"{site}/api/vms", options=to)
        assert code == 200 and [v["vmid"] for v in json.loads(text)] == [101], text
        for method, path in (("GET", ""), ("POST", "/power/stop"), ("POST", "/console"), ("GET", "/snapshots")):
            assert call(stranger, "ada", method, f"{site}/api/vms/102{path}", options=to)[0] == 404, path

    code, text = call(stranger, "ada", "POST", f"{site}/api/vms/101/power/start", options=to)
    assert code == 200, text

    # The console goes through nginx, up to Proxmox.
    assert call(stranger, "bob", "POST", f"{site}/api/auth/login", {"email": "bob@example.org", "password": "bob-password"}, to)[0] == 200
    code, text = call(stranger, "bob", "POST", f"{site}/api/vms/102/console", options=to)
    assert code == 200, text
    session = json.loads(text)["session"]
    upgrade = "-H 'Connection: Upgrade' -H 'Upgrade: websocket' -H 'Sec-WebSocket-Version: 13' -H 'Sec-WebSocket-Key: dGhlIHNhbXBsZSBub25jZQ=='"
    assert "RFB 003.008" in stranger.succeed(f"curl -sk --http1.1 -m 5 -N -b /tmp/bob {to} {upgrade} {site}/api/console/{session} | tr -d '\\0' || true")

    # A VM with a serial port gets a text terminal, and the panel keeps the ticket for itself.
    # Its public IPv4 comes from its tag.
    config = "-H 'Authorization: PVEAPIToken=panel@pve!panel=x' -d vga=memory=16,type=serial0 -d 'tags=cust;ip-191.96.88.80' --data-urlencode ipconfig0=ip=10.40.20.2/24,gw=10.40.20.254,ip6=2001:db8::102/64"
    panel.succeed(f"curl -sf -X PUT {config} http://127.0.0.1:8006/api2/json/nodes/pve1/qemu/102/config")
    code, text = call(stranger, "bob", "GET", f"{site}/api/vms/102", options=to)
    assert code == 200 and json.loads(text)["ips"] == ["2001:db8::102", "191.96.88.80", "10.40.20.2"], text
    assert json.loads(text)["distro"] == "ubuntu", text  # an older VM, without a system in its notes
    assert json.loads(text)["systems"] is None, text  # made by hand: no reinstall
    code, text = call(stranger, "bob", "POST", f"{site}/api/vms/102/console", options=to)
    assert code == 200 and json.loads(text)["terminal"] and "PVEVNC" not in text, text
    session = json.loads(text)["session"]
    assert "OK" in stranger.succeed(f"curl -sk --http1.1 -m 5 -N -b /tmp/bob {to} {upgrade} {site}/api/console/{session} | tr -d '\\0' || true")
    for file in ("xterm.mjs", "xterm.css"):
        assert call(stranger, "nobody", "GET", f"{site}/xterm/{file}", options=f"{to} -o /dev/null")[0] == 200, file

    # The page is public: the password of the admin only works on the admin pages.
    assert call(stranger, "thief", "POST", f"{site}/api/auth/login", {"email": "noc@tekitup.net", "password": "admin-password"}, to)[0] == 401

    # Changing the announced address does not give more tries.
    wrong = {"email": "bob@example.org", "password": "wrong"}
    codes = [call(stranger, "thief", "POST", f"{site}/api/auth/login", wrong, f"{to} -H 'X-Forwarded-For: 203.0.113.{i}'")[0] for i in range(12)]
    assert codes[0] == 401 and codes[-1] == 429, codes

    # The accounts survive a restart, and only the panel can read them.
    panel.succeed("systemctl restart pve-panel")
    panel.wait_for_open_port(3000)
    assert call(stranger, "ada", "GET", f"{site}/api/vms", options=to)[0] == 200
    assert panel.succeed("stat -c '%U %a' /var/lib/pve-panel /var/lib/pve-panel/panel.db").split() == ["pve-panel", "700", "pve-panel", "600"]
    print(panel.succeed("systemd-analyze security pve-panel --no-pager | tail -1; systemctl show pve-panel -p MemoryCurrent"))

    # provision-fr-mlh1: who has no VM, one VM for them, and nothing else.
    stranger.succeed("install -m 600 ${key}/key /tmp/key")

    def order(words, options=""):
        return f"ssh -i /tmp/key -o BatchMode=yes -o StrictHostKeyChecking=no {options} pve-panel@191.96.88.69 {words} </dev/null"

    assert stranger.succeed(order("list")) == ""
    code, text = call(panel, "admin", "POST", f"{admin}/admin/users", {"email": "Eve@example.org", "password": "eve-password"})
    assert code == 201, text
    assert stranger.succeed(order("list")).strip().lower() == "eve@example.org -"

    # The size that an admin chose for them, or nothing.
    assert stranger.succeed(order("size eve@example.org")) == ""
    path = f"{admin}/admin/users/{json.loads(text)['id']}"
    assert call(panel, "admin", "PATCH", path, {"vmSize": {"cores": 4, "memoryGb": 8, "diskGb": 64}})[0] == 200
    assert stranger.succeed(order("size eve@example.org")) == "4 8192 64\n"

    # Nothing to choose before the offer, one choice after it, and only for a student without a VM.
    assert call(stranger, "eve", "POST", f"{site}/api/auth/login", {"email": "eve@example.org", "password": "eve-password"}, to)[0] == 200
    def account(who):
        code, text = call(stranger, who, "GET", f"{site}/api/account", options=to)
        assert code == 200, text
        return json.loads(text)
    def choose(who, system, **keys):
        return call(stranger, who, "POST", f"{site}/api/system", {"system": system, **keys}, to)[0]
    key = " ".join(stranger.succeed("cat ${key}/key.pub").split()[:2])
    assert account("eve")["systems"] is None and choose("eve", "debian-13") == 409
    stranger.succeed(order("offer eve@example.org"), order("offer bob@example.org"))
    assert stranger.succeed(order("list")).strip().lower() == "eve@example.org ?"
    assert set(account("eve")["systems"]) == {"ubuntu-26.04", "debian-13", "almalinux-10"}
    assert account("bob")["systems"] is None and choose("bob", "debian-13") == 409
    assert choose("nobody", "debian-13") == 401 and choose("eve", "windows") == 400
    # Only whole public keys, without their comment.
    for bad in (key[:-8], key.replace("ssh-ed25519", "ssh-rsa"), "ssh-ed25519 AAAA", "hello", f"{key}\nhello", stranger.succeed("cat ${key}/key")):
        assert choose("eve", "debian-13", sshKeys=bad) == 400, bad
    assert choose("eve", "debian-13", sshKeys=f"\n{key} a: b\n") == 202 and choose("eve", "ubuntu-26.04") == 409
    assert account("eve")["sshKeys"] == key == stranger.succeed(order("keys eve@example.org")).strip()
    assert stranger.succeed(order("keys bob@example.org")) == ""
    stranger.succeed(order("offer eve@example.org"))  # does not take the choice back
    assert account("eve")["system"] == "Debian 13" and account("eve")["systems"] is None
    assert stranger.succeed(order("list")).strip().lower() == "eve@example.org debian-13"

    stranger.fail(order("assign 101 eve@example.org"))  # the VM of Ada
    stranger.fail(order("assign 103 bob@example.org"))  # Bob has one
    stranger.fail(order("assign 103 noc@tekitup.net"))  # an admin
    stranger.fail(order("assign 103 nobody@example.org"))
    for words in ("", "id", "bash", "'list; id'", "'assign 1;id eve@example.org'"):
        assert "uid=" not in stranger.fail(order(words) + " 2>&1"), words
    stranger.fail(order("list", "-W 127.0.0.1:3001"))
    stranger.fail("sftp -b /dev/null -i /tmp/key -o BatchMode=yes -o StrictHostKeyChecking=no pve-panel@191.96.88.69")
    stranger.succeed(order("assign 103 eve@example.org"))
    assert stranger.succeed(order("list")) == ""
    text = panel.succeed("${pkgs.sqlite}/bin/sqlite3 /var/lib/pve-panel/panel.db 'SELECT vmid, email FROM vms JOIN users ON users.id = user_id ORDER BY vmid; SELECT detail FROM audit_log WHERE vmid = 103'").lower().split()
    assert text[:3] == ["101|ada@example.org", "102|bob@example.org", "103|eve@example.org"], text
    assert json.loads(" ".join(text[3:])) == {"email": "eve@example.org"}, text

    # One more VM for Eve: she chooses its system too, and it does not take the last one.
    assert stranger.succeed(order("servers eve@example.org")).split() == ["103"]
    assert call(panel, "admin", "PATCH", path, {"vmCount": 2})[0] == 200
    assert stranger.succeed(order("list")).strip().lower() == "eve@example.org -" and account("eve")["system"] is None
    stranger.succeed(order("offer eve@example.org"))
    assert account("eve")["systems"] and choose("eve", "almalinux-10") == 202 and account("eve")["system"] == "AlmaLinux 10"
    assert stranger.succeed(order("list")).strip().lower() == "eve@example.org almalinux-10"
    stranger.succeed(order("assign 104 eve@example.org"))
    stranger.fail(order("assign 105 eve@example.org"))
    assert stranger.succeed(order("servers eve@example.org")).split() == ["103", "104"] and stranger.succeed(order("list")) == ""
    assert account("eve")["systems"] is None and account("eve")["system"] is None

    # A student shares their VM: seen and used by the other one, who still counts as a student with their own VM only.
    def share(who, email):
        return call(stranger, who, "POST", f"{site}/api/vms/101/members", {"email": email}, to)[0]
    assert share("bob", "bob@example.org") == 404 and share("ada", "bob@example.org") == 200
    shared = json.loads(call(stranger, "bob", "GET", f"{site}/api/vms", options=to)[1])
    assert [(v["vmid"], v["sharedBy"]) for v in shared] == [(102, None), (101, "ada@example.org")], shared
    assert call(stranger, "bob", "POST", f"{site}/api/vms/101/system", {"system": "debian-13"}, to)[0] == 404 and stranger.succeed(order("list")) == ""

    # A student may ask for a new system on their own VM, which is then left alone until it is done.
    def reinstall(who, vmid, system):
        return call(stranger, who, "POST", f"{site}/api/vms/{vmid}/system", {"system": system}, to)[0]
    assert reinstall("ada", 102, "debian-13") == 404 and reinstall("nobody", 101, "debian-13") == 401
    assert reinstall("bob", 102, "debian-13") == 409  # made by hand
    assert json.loads(call(stranger, "ada", "GET", f"{site}/api/vms/101", options=to)[1])["systems"]
    assert reinstall("ada", 101, "windows") == 400 and stranger.succeed(order("list")) == ""
    assert reinstall("ada", 101, "almalinux-10") == 202
    assert reinstall("ada", 101, "debian-13") == 409
    assert call(stranger, "ada", "POST", f"{site}/api/vms/101/power/start", options=to)[0] == 409
    assert stranger.succeed(order("list")).strip() == "ada@example.org almalinux-10 101"
    [vm] = json.loads(call(stranger, "ada", "GET", f"{site}/api/vms", options=to)[1])
    assert vm["state"] == "creating" and vm["progress"] == "Reinstalling with AlmaLinux 10", vm
    notes = "--data-urlencode 'description=Student: ada@example.org\n\nSystem: almalinux-10\n\nIPv4: 10.40.20.1'"
    panel.succeed(f"curl -sf -X PUT -H 'Authorization: PVEAPIToken=panel@pve!panel=x' {notes} http://127.0.0.1:8006/api2/json/nodes/pve1/qemu/101/config")
    stranger.succeed(order("reinstalled 101"))
    assert stranger.succeed(order("list")) == ""
    [vm] = json.loads(call(stranger, "ada", "GET", f"{site}/api/vms", options=to)[1])
    assert vm["distro"] == "almalinux" and vm["os"] == "linux", vm
    assert call(stranger, "ada", "GET", f"{site}/api/vms/101", options=to)[0] == 200

    # OPNsense is reached from outside, and reaches the VM through the router.
    stranger.wait_until_succeeds("ping -c1 -W2 191.96.88.65 && ping -c1 -W2 2a0c:b641:891:200::65", timeout=60)
    opnsense.succeed("ping -c1 -W2 -I 191.96.88.65 191.96.88.68",
                     "ping -c1 -W2 -I 2a0c:b641:891:200::65 2a0c:b641:891:203::2")

    # An address without a machine comes back once from OPNsense, and stops there.
    def dropped():
        return int(router.succeed("nft list table inet no-loop").split("counter packets ")[1].split()[0])

    unused = ("191.96.88.99", "2a0c:b641:891:ffee::1")
    for address in unused:
        before = dropped()
        assert "exceeded" not in stranger.fail(f"ping -c3 -W2 {address}")
        assert dropped() == before + 3, dropped()
    router.succeed("nft delete table inet no-loop")
    for address in unused:
        assert "exceeded" in stranger.fail(f"ping -c3 -W2 {address}"), "the loop is not reproduced"
  '';
}
