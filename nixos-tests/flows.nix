{ pkgs }:
# flow-fr-mlh1 with a fake OPNsense that sends NetFlow v9: a VM is found from the time and the
# address of an abuse report, nobody else can send, and old connections are deleted.
let
  sender = pkgs.writeText "sender.py" ''
    import ipaddress, socket, struct, sys, time

    # The fields that ng_netflow, in OPNsense, sends.
    def fields(v):
        a = 16 if v == 6 else 4
        return [(27 if v == 6 else 8, a), (28 if v == 6 else 12, a), (22, 4), (21, 4), (2, 4), (1, 4), (10, 2), (14, 2), (7, 2), (11, 2), (4, 1)]

    def flowset(number, body):
        body += bytes(-len(body) % 4)
        return struct.pack("!HH", number, len(body) + 4) + body

    now, up = int(time.time()), 10**9
    ms = lambda t: up - int((now - float(t)) * 1000)
    out, count = b"", 2
    for v in (4, 6):
        out += flowset(0, struct.pack("!HH", 256 + v, 11) + b"".join(struct.pack("!HH", *f) for f in fields(v)))
    for line in sys.stdin:
        first, last, src, sport, dst, dport, packets, size, interface = line.split()
        src, dst = ipaddress.ip_address(src), ipaddress.ip_address(dst)
        out += flowset(256 + src.version, src.packed + dst.packed + struct.pack(
            "!IIIIHHHHB", ms(first), ms(last), int(packets), int(size), int(interface), 1, int(sport), int(dport), 6))
        count += 1
    s = socket.socket(socket.AF_INET, socket.SOCK_DGRAM)
    s.sendto(struct.pack("!HHIIII", 9, count, up, now, 1, 0) + out, ("10.30.70.216", 2055))
  '';
  address = ip: {
    virtualisation.vlans = [ 1 ];
    networking.useDHCP = false;
    networking.interfaces.eth1.ipv4.addresses = pkgs.lib.mkForce [
      {
        address = ip;
        prefixLength = 24;
      }
    ];
  };
in
pkgs.testers.runNixOSTest {
  name = "flows";

  nodes = {
    opnsense = address "10.30.70.254";
    other = address "10.30.70.200";
    flow = {
      imports = [
        ../nixos-configurations/flow-fr-mlh1/flows.nix
        (address "10.30.70.216")
        # Impermanence is not in this test: the folder only.
        { options.environment.persistence = pkgs.lib.mkOption { type = pkgs.lib.types.anything; }; }
      ];
      networking.nftables.enable = true;
      systemd.tmpfiles.rules = [ "d /var/lib/flows 0755 root root" ]; # as after an installation
    };
  };

  testScript = ''
    import datetime

    start_all()
    flow.wait_for_unit("flows.service")
    opnsense.wait_for_unit("multi-user.target")
    other.wait_for_unit("multi-user.target")
    now = int(flow.succeed("date +%s"))

    def send(machine, *lines):
        machine.succeed(f"echo '{chr(10).join(lines)}' | ${pkgs.python3}/bin/python3 ${sender}")

    def at(ago, zone):
        return flow.succeed(f"TZ=${pkgs.tzdata}/share/zoneinfo/{zone} date -d @{now - ago} '+%Y-%m-%d %H:%M'").strip()

    v6 = "2a0c:b641:891:1:412e:373:654d:1046"
    send(other, f"{now - 600} {now - 590} 10.40.20.66 1 203.0.113.50 22 1 1 3")
    send(
        opnsense,
        f"{now - 600} {now - 590} 10.40.20.17 40000 203.0.113.50 22 4210 90000 3",
        f"{now - 600} {now - 590} 203.0.113.50 22 10.40.20.17 40000 99 99 1",  # the answer
        f"{now - 600} {now - 590} 191.96.88.70 51000 203.0.113.50 22 4210 90000 1",  # after the NAT
        f"{now - 1500} {now - 30} 10.40.20.18 40001 203.0.113.50 443 50 5000000 3",  # long, and open at that time
        f"{now - 1500} {now - 1490} 10.40.20.19 40001 203.0.113.50 443 50 5000 3",  # ended before
        f"{now - 600} {now - 590} {v6} 40000 2001:db8::50 22 10 1000 3",  # seen on the VLAN and on the WAN
        f"{now - 600} {now - 590} {v6} 40000 2001:db8::50 22 9 900 1",
        *(f"{now - 600} {now - 590} 10.40.20.20 {5000 + i} 198.51.100.{i} 22 1 40 3" for i in range(1, 11)),
    )
    flow.sleep(2)
    # The end of the service closes the file, as every 5 minutes.
    flow.succeed("systemctl restart flows && ls /var/lib/flows | grep -E 'nfcapd\\.[0-9]{12}'")

    out = flow.succeed(f"flows --time '{at(600, 'Europe/Paris')}' --ip 203.0.113.50")
    assert "10.40.20.17" in out and "10.40.20.18" in out and "4210" in out and "2 connections, to 1 addresses" in out, out
    assert out.count("10.40.20.17") == 1 and "191.96.88.70" not in out and "10.40.20.66" not in out and "10.40.20.19" not in out, out
    assert flow.succeed(f"flows --utc --time '{at(600, 'UTC')}' --ip 203.0.113.0/24 --port 22").count("10.40.20.17") == 1
    assert "0 connections" in flow.succeed(f"flows --time '{at(9000, 'Europe/Paris')}'")
    out = flow.succeed(f"flows --since 1h --vm 10.40.20.20 {v6}")
    assert "11 connections, to 11 addresses" in out and f"{v6} 40000" in " ".join(out.split()), out
    out = flow.succeed("flows --since 1h --top").splitlines()
    assert out[1].split() == ["10.40.20.18", "5.0", "1", "50"], out
    assert [line.split()[1:] for line in out if v6 in line] == [["0.0", "1", "10"]], out
    out = flow.succeed("flows --since 1h --top connections").splitlines()
    assert out[1].split() == ["10.40.20.20", "0.0", "10", "10"], out
    for wrong in ("--time 14h", "--since x", "--since 1h --ip 1.2.3", "--ip 1.2.3.4"):
        flow.fail(f"flows {wrong}")
    flow.fail("su -s /bin/sh nobody -c 'ls /var/lib/flows'")

    # One year later, the file is gone. The one of eleven months ago and the new ones stay.
    old, kept = ((datetime.datetime.fromtimestamp(now, datetime.UTC) - datetime.timedelta(days=days)).strftime("%Y%m%d%H%M") for days in (366, 330))
    flow.succeed(f"cd /var/lib/flows && first=$(ls | grep -E 'nfcapd\\.[0-9]' | head -1) && cp -p $first nfcapd.{old} && cp -p $first nfcapd.{kept} && rm -f .nfstat")
    flow.succeed("systemctl start flows-expire")
    left = flow.succeed("ls /var/lib/flows")
    assert old not in left and kept in left and left.count("nfcapd.2") > 1, left
    flow.succeed("systemctl is-active flows")
    print(flow.succeed("systemd-analyze security flows --no-pager | tail -1"))
  '';
}
