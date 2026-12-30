{ pkgs }:
# provision-fr-mlh1 with the orders that the panel really accepts over SSH, and a fake Proxmox:
# a student gets the VM they have, another one a new VM, and a reinstallation keeps its number.
let
  inherit (pkgs) lib;
  source = pkgs.callPackage ../nixos-configurations/provision-fr-mlh1/source.nix { };
  orders = "${(pkgs.callPackage ../nixos-configurations/panel-fr-mlh1/package.nix { }).src}/machines/provisioning.py";
  python = "${pkgs.python3}/bin/python3 -B";
  keys = pkgs.runCommand "keys" { } ''
    mkdir $out
    for name in host panel; do ${pkgs.openssh}/bin/ssh-keygen -q -t ed25519 -N "" -C "" -f $out/$name; done
  '';
  proxmox = pkgs.writeText "proxmox.py" ''
    import sys
    from http.server import ThreadingHTTPServer
    sys.path[:0] = ["${source}", "${source}/provision"]
    import machine, settings, test_provision

    class Server(ThreadingHTTPServer):
        late = property(lambda _: None, lambda *_: None)  # here, the list is never late

    s = Server(("", 8006), test_provision.Proxmox)
    s.calls, s.broken, s.exitstatus = [], [], "OK"
    s.group = [{"type": "out", "action": "DROP", "enable": 1, "dest": ",".join(settings.BLOCKED)}]
    s.nodes = [{"node": n, "status": "online", "mem": 2**30, "maxmem": 64 * 2**30} for n in settings.NODES]
    s.vms = {1000: {"vmid": 1000, "node": settings.NODES[0], "name": "ada", "tags": machine.owner_tag("ada@epitech.eu"), "status": "running", "pool": settings.POOL,
                    "maxdisk": 64 * 2**30, "rules": [], "ipset": None, "options": {}, "config": {"cores": 8, "virtio0": "x,size=64G", "net0": "virtio=BC:24:11:00:00:01,firewall=1"}}}
    s.serve_forever()
  '';
  # The part of the database of the panel that these orders use.
  database = pkgs.writeText "panel.sql" ''
    CREATE TABLE users (id INTEGER PRIMARY KEY, email TEXT, os TEXT, ssh_keys TEXT, vm_size TEXT, max_servers INTEGER DEFAULT 1, is_admin INTEGER DEFAULT 0, deleting INTEGER DEFAULT 0);
    CREATE TABLE students (email TEXT PRIMARY KEY);
    INSERT INTO students VALUES ('ada@epitech.eu'), ('bob@epitech.eu');
    CREATE TABLE vms (vmid INTEGER PRIMARY KEY, user_id INTEGER, reinstall TEXT, ostype TEXT, setup INTEGER, resize TEXT, remove INTEGER NOT NULL DEFAULT 0, suspended INTEGER NOT NULL DEFAULT 0);
    CREATE TABLE vm_links (asker INTEGER REFERENCES vms(vmid) ON DELETE CASCADE, other INTEGER REFERENCES vms(vmid) ON DELETE CASCADE, accepted INTEGER DEFAULT 0, open INTEGER DEFAULT 0);
    CREATE TABLE audit_log (vmid INTEGER, action TEXT, detail TEXT);
    CREATE TABLE runners (id INTEGER PRIMARY KEY AUTOINCREMENT, user_id INTEGER, forge TEXT, url TEXT, token TEXT, vmid INTEGER, address TEXT, state TEXT DEFAULT 'asked', error TEXT, created_at TEXT DEFAULT CURRENT_TIMESTAMP);
    INSERT INTO users (email) VALUES ('ada@epitech.eu'), ('bob@epitech.eu'), ('stranger@epitech.eu');
    -- Bob is an admin too, and has servers like the others. An admin who is not a member is never offered one.
    UPDATE users SET is_admin = 1 WHERE id = 2;
    INSERT INTO users (email, is_admin) VALUES ('root@tekitup.example', 1);
  '';
in
pkgs.testers.runNixOSTest {
  name = "provision";

  nodes = {
    outside = {
      networking.firewall.enable = false;
      networking.interfaces.eth1.ipv4.addresses = [
        {
          address = "191.96.88.69";
          prefixLength = 32;
        }
      ];
      services.openssh = {
        enable = true;
        hostKeys = lib.mkForce [ ];
        extraConfig = ''
          HostKey /etc/ssh/host
          Match User pve-panel
            ForceCommand ${pkgs.python3}/bin/python3 -I ${orders}
        '';
      };
      environment.etc."ssh/host" = {
        source = "${keys}/host";
        mode = "0600";
      };
      users.users.pve-panel = {
        isNormalUser = true;
        openssh.authorizedKeys.keyFiles = [ "${keys}/panel.pub" ];
      };
      systemd.services.proxmox = {
        wantedBy = [ "multi-user.target" ];
        script = "${python} ${proxmox}";
      };
      environment.systemPackages = [ pkgs.sqlite ];
    };

    provision =
      { nodes, ... }:
      {
        imports = [ ../nixos-configurations/provision-fr-mlh1/provision.nix ];
        options.environment.persistence = lib.mkOption { type = lib.types.anything; };
        options.sops = lib.mkOption { type = lib.types.anything; };
        config = {
          networking.interfaces.eth1.ipv4.routes = [
            {
              address = "191.96.88.69";
              prefixLength = 32;
            }
          ];
          programs.ssh.knownHosts.panel-fr-mlh1.publicKey = lib.mkForce (
            builtins.readFile "${keys}/host.pub"
          );
          systemd.services.provision.environment = {
            PVE_URL = "http://${nodes.outside.networking.primaryIPAddress}:8006";
          };
          sops.secrets = {
            pve_token.path = pkgs.writeText "pve_token" "t";
            ssh_key.path = "${keys}/panel";
          };
        };
      };
  };

  testScript = ''
    start_all()
    outside.succeed("install -d -o pve-panel /var/lib/pve-panel && sqlite3 /var/lib/pve-panel/panel.db < ${database} && chown pve-panel /var/lib/pve-panel/panel.db")
    outside.wait_for_open_port(22)
    outside.wait_for_open_port(8006)
    provision.wait_for_unit("multi-user.target")

    # The panel runs an order with the words it takes, and nothing else.
    order = "runuser -u pve-panel -- env SSH_ORIGINAL_COMMAND=\"{}\" ${pkgs.python3}/bin/python3 -I ${orders} 2>&1"
    for words in ("", "drop", "students now", "changes SELECT", "assign x ada@epitech.eu", "resized 1 2", "runner-failed 1", "linked 1"):
        assert outside.fail(order.format(words)).startswith("refused: assign VMID EMAIL, changes, "), words
    assert outside.succeed(order.format("students")).split() == ["ada@epitech.eu", "bob@epitech.eu"]
    provision.succeed("cp -r ${source} /tmp/source && cd /tmp/source && ${python} -m unittest 2>&1")

    def sql(query):
        # provision holds the database for a moment at each round: wait for it.
        return outside.succeed(f'sqlite3 -cmd ".timeout 5000" /var/lib/pve-panel/panel.db "{query}"').split()
    def wait(query, answer):
        outside.wait_until_succeeds(f'[ "$(sqlite3 /var/lib/pve-panel/panel.db "{query}" | xargs)" = "{answer}" ]', timeout=60)

    # Without the database, nothing starts and nothing is made.
    assert provision.execute("systemctl is-active provision")[1].strip() == "inactive"
    provision.fail("systemctl is-failed provision")
    assert sql("SELECT * FROM vms") == []

    provision.succeed("""cd /tmp/source/provision && ${python} -c '
    import ledger, settings
    d = ledger.open_database("/tmp/infra.db")
    d.execute("INSERT INTO assignments (user_id, ipv4_address, ipv6_address, node, vmid) VALUES (?, ?, ?, ?, ?)", (ledger.key("ada@epitech.eu"), "10.40.20.1", "2a0c:b641:891:1::a", settings.NODES[0], 1000))
    d.commit()'
    install -d -m 700 -o provision -g provision /var/lib/provision # in production, the persistence does it
    install -m 600 -o provision -g provision /tmp/infra.db /var/lib/provision/
    systemctl start provision""")

    # Ada has a VM already. Bob must choose first. The stranger is not in the list.
    wait("SELECT vmid, user_id FROM vms", "1000|1")
    wait("SELECT id FROM users WHERE os = '''", "2")
    sql("UPDATE users SET os = 'debian-13', vm_size = '4 8192 64' WHERE id = 2; UPDATE vms SET reinstall = 'almalinux-10' WHERE vmid = 1000")
    wait("SELECT vmid, user_id FROM vms WHERE reinstall IS NULL ORDER BY vmid", "1000|1 1001|2")
    # Both have a new system: the panel waits for the end of cloud-init.
    assert sql("SELECT COUNT(*) FROM vms WHERE setup > strftime('%s', 'now') - 60") == ["2"]
    journal = provision.succeed("journalctl -u provision -o cat")
    assert "stranger@epitech.eu: not in the list of students" in journal and "failed" not in journal, journal
    # The panel tells the stranger, where it would let them wait for a server.
    assert sql("SELECT email FROM users WHERE os = 'refused'") == ["stranger@epitech.eu"]
    # An admin adds the stranger to the list of members in the panel: they get the offer.
    sql("INSERT INTO students VALUES ('stranger@epitech.eu')")
    wait("SELECT email FROM users WHERE os = '''", "stranger@epitech.eu")
    assert "stranger@epitech.eu: in the list of members of the panel from now on" in provision.succeed("journalctl -u provision -o cat")
    # The admin takes them out of the list: the panel tells the stranger again.
    sql("DELETE FROM students WHERE email = 'stranger@epitech.eu'")
    wait("SELECT email FROM users WHERE os = 'refused'", "stranger@epitech.eu")
    assert "stranger@epitech.eu: no longer in the list of members of the panel" in provision.succeed("journalctl -u provision -o cat")
    assert "erasing VM 1000" in journal and "creating VM 1000 with almalinux-10" in journal and "creating VM 1001 with debian-13" in journal, journal

    # Bob's VM has the size chosen in the panel, Ada's keeps its own.
    def cores(vmid):
        url = f"http://127.0.0.1:8006/api2/json/nodes/HV-MUL-TIU-ISLAND/qemu/{vmid}/config"
        return outside.succeed(f"curl -sf -H 'Authorization: PVEAPIToken=t' {url} | grep -oE '\"(cores|memory)\": \"[0-9]+' | tr -dc '0-9\n'").split()
    assert cores(1001) == ["4", "8192"] and cores(1000)[0] == "8", cores(1000) + cores(1001)

    # One more for Bob: nothing is made before he chooses again.
    sql("UPDATE users SET max_servers = 2, vm_size = NULL WHERE id = 2")
    wait("SELECT id FROM users WHERE os = '''", "2")
    assert sql("SELECT COUNT(*) FROM vms") == ["2"]
    sql("UPDATE users SET os = 'ubuntu-26.04' WHERE id = 2")
    wait("SELECT vmid, user_id FROM vms ORDER BY vmid", "1000|1 1001|2 1002|2")
    assert cores(1002) == ["2", "4096"], cores(1002)
    assert "bob@epitech.eu 2: creating VM 1002 with ubuntu-26.04" in provision.succeed("journalctl -u provision -o cat")

    # The two VMs of Bob may talk to each other at once, until he disconnects them.
    wait("SELECT asker, other, open FROM vm_links", "1002|1001|1")
    outside.succeed("curl -sf -H 'Authorization: PVEAPIToken=t' http://127.0.0.1:8006/api2/json/nodes/HV-MUL-TIU-ISLAND/qemu/1001/firewall/rules | grep -q 'link made in the panel'")
    sql("DELETE FROM vm_links")
    provision.wait_until_succeeds("journalctl -u provision -o cat | grep -q 'VM 1001 and VM 1002: not linked any more'", timeout=60)

    # Two VMs may talk to each other once both owners said yes, still after a reinstallation, and until one says no.
    def first_rule(vmid):
        url = f"http://127.0.0.1:8006/api2/json/nodes/HV-MUL-TIU-ISLAND/qemu/{vmid}/firewall/rules"
        return outside.succeed(f"curl -sf -H 'Authorization: PVEAPIToken=t' {url} | grep -oE '\"dest\": \"[^\"]+' | head -1 || true").strip()
    sql("INSERT INTO vm_links (asker, other, accepted) VALUES (1001, 1000, 1), (1002, 1000, 0)")
    wait("SELECT asker, open FROM vm_links ORDER BY asker", "1001|1 1002|0")
    assert first_rule(1001).endswith("2a0c:b641:891:1::a") and first_rule(1000) and not first_rule(1002), first_rule(1001)
    sql("UPDATE vms SET reinstall = 'debian-13' WHERE vmid = 1001")
    wait("SELECT reinstall IS NULL, open FROM vms JOIN vm_links ON asker = vmid WHERE asker = 1001", "1|1")
    assert first_rule(1001).endswith("2a0c:b641:891:1::a")
    sql("DELETE FROM vm_links")
    provision.wait_until_succeeds("journalctl -u provision -o cat | grep -q 'VM 1000 and VM 1001: not linked any more'", timeout=60)
    assert not first_rule(1001) and not first_rule(1000)

    # Bob's first VM gets bigger, and the second one is deleted with its link. Its number stays Bob's.
    sql("INSERT INTO vm_links (asker, other, accepted) VALUES (1002, 1001, 1); UPDATE vms SET resize = '3 6144 70' WHERE vmid = 1001")
    wait("SELECT open FROM vm_links", "1")
    wait("SELECT COUNT(*) FROM vms WHERE resize IS NOT NULL", "0")
    assert cores(1001) == ["3", "6144"], cores(1001)
    sql("UPDATE users SET max_servers = 1 WHERE id = 2; UPDATE vms SET remove = 1 WHERE vmid = 1002")
    outside.wait_until_succeeds('[ "$(sqlite3 /var/lib/pve-panel/panel.db "SELECT COUNT(*) FROM vms")" = 2 ]', timeout=100)
    # The command of the README of tekitup-net/provision, to find whose an address was.
    address = provision.succeed("sqlite3 /var/lib/provision/infra.db 'SELECT ipv6_address FROM assignments WHERE vmid = 1002'").strip()
    assert provision.succeed(f"sqlite3 /var/lib/provision/infra.db \"SELECT user_id FROM assignments WHERE '{address}' IN (ipv4_address, ipv6_address)\"").startswith("bob@epitech.eu"), address
    assert sql("SELECT COUNT(*) FROM vm_links") == ["0"] and sql("SELECT vmid, detail FROM audit_log WHERE action = 'server_deleted'") == ['1002|{"email":"bob@epitech.eu"}']
    outside.fail("curl -sf -H 'Authorization: PVEAPIToken=t' http://127.0.0.1:8006/api2/json/nodes/HV-MUL-TIU-ISLAND/qemu/1002/config")
    # The rule goes a moment after the VM. The journal already has this line, from the first time, so it is not what to wait for.
    retry(lambda _: not first_rule(1001), 30)
    sql("UPDATE users SET max_servers = 2, vm_size = '16 65536 32' WHERE id = 2")
    wait("SELECT id FROM users WHERE os = '''", "2")
    sql("UPDATE users SET os = 'debian-13' WHERE id = 2") # no node has so much memory
    wait("SELECT id FROM users WHERE os = 'full'", "2")
    sql("UPDATE users SET os = 'debian-13', vm_size = '1 2048 32' WHERE id = 2")
    wait("SELECT vmid, user_id FROM vms ORDER BY vmid", "1000|1 1001|2 1002|2")
    assert cores(1002) == ["1", "2048"], cores(1002)

    # Someone who signs in does not wait for the next round.
    outside.succeed("sleep 5")
    sql("UPDATE users SET max_servers = 3 WHERE id = 2")
    outside.wait_until_succeeds('[ "$(sqlite3 /var/lib/pve-panel/panel.db "SELECT LENGTH(os) FROM users WHERE id = 2")" = 0 ]', timeout=6)

    # A CI runner is a VM of its own, which the panel knows by its IPv6 address. Deleted, nothing is left of it.
    sql("INSERT INTO runners (user_id, forge, url, token) VALUES (2, 'github', 'https://github.com/bob/project', 'token'), (3, 'github', 'https://github.com/x/y', 'token')")
    wait("SELECT state, error, token IS NULL FROM runners WHERE id = 2", "failed|Your account is not on our list of members.|1")
    wait("SELECT state, token, address LIKE '2a0c:b641:891:1:%' FROM runners WHERE id = 1", "starting|token|1")
    [runner] = sql("SELECT vmid FROM runners WHERE id = 1")
    made = outside.succeed(f"curl -sf -H 'Authorization: PVEAPIToken=t' http://127.0.0.1:8006/api2/json/nodes/HV-MUL-TIU-ISLAND/qemu/{runner}/config")
    assert "runner-vendor.yaml" in made and "owner-bob;runner" in made and "sshkeys" not in made, made
    sql("UPDATE runners SET state = 'deleting' WHERE id = 1")
    wait("SELECT COUNT(*) FROM runners WHERE id = 1", "0")
    outside.fail(f"curl -sf -H 'Authorization: PVEAPIToken=t' http://127.0.0.1:8006/api2/json/nodes/HV-MUL-TIU-ISLAND/qemu/{runner}/config")
    assert sql("SELECT COUNT(*) FROM vms") == ["3"], "a runner is not one of their servers"
    # Its address goes to the next runner: the audit log keeps whose it was, from when to when.
    [address] = sql(f"SELECT DISTINCT json_extract(detail, '$.address') FROM audit_log WHERE vmid = {runner}")
    assert address.startswith("2a0c:b641:891:1:"), address
    assert sql(f"SELECT action, json_extract(detail, '$.email') FROM audit_log WHERE vmid = {runner}") == ["runner_made|bob@epitech.eu", "runner_deleted|bob@epitech.eu"]

    # An admin suspends a VM in the panel: it is stopped and gets its tag in seconds.
    sql("UPDATE vms SET suspended = 1 WHERE vmid = 1001")
    provision.wait_until_succeeds("journalctl -u provision -o cat | grep -q 'VM 1001: seized'", timeout=6)
    outside.succeed("curl -sf -H 'Authorization: PVEAPIToken=t' http://127.0.0.1:8006/api2/json/nodes/HV-MUL-TIU-ISLAND/qemu/1001/config | grep -q 'seizure'")

    # Ada left the list of members: what she asks herself changes nothing. An admin deletes her account: her VM goes with it.
    sql("DELETE FROM students WHERE email = 'ada@epitech.eu'; UPDATE vms SET remove = 1 WHERE vmid = 1000")
    provision.succeed("sleep 8")
    assert sql("SELECT COUNT(*) FROM vms WHERE vmid = 1000") == ["1"], "somebody who is not in the list deletes nothing"
    sql("UPDATE users SET deleting = 1 WHERE id = 1")
    wait("SELECT COUNT(*) FROM vms WHERE vmid = 1000", "0")
    assert sql("SELECT detail FROM audit_log WHERE action = 'server_deleted' AND vmid = 1000") == ['{"email":"ada@epitech.eu"}']

    # The secrets and the database are only for the service.
    assert provision.succeed("stat -c '%U %a' /var/lib/provision /var/lib/provision/infra.db").split() == ["provision", "700", "provision", "600"]
    print(provision.succeed("systemd-analyze security provision --no-pager | tail -1"))
    provision.succeed("systemctl restart provision && sleep 5 && systemctl is-active provision")
    assert sql("SELECT COUNT(*) FROM vms") == ["2"]
    assert sql("SELECT os IS NULL FROM users WHERE id = 4") == ["1"], "an admin who is not a member is not offered a server"
  '';
}
