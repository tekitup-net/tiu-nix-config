"""python3 -m unittest: the whole service against a fake Proxmox and a fake panel."""

import json
import re
import sys
import tempfile
import threading
import time
import unittest
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from unittest import mock
from urllib.parse import parse_qsl, unquote, urlsplit

sys.path.insert(0, __file__.rsplit("/", 1)[0] + "/provision")
import ledger
import links
import machine
import panel
import proxmox
import runners
import servers
import service
import settings
from errors import Refused


class Proxmox(BaseHTTPRequestHandler):
    def log_message(self, *_):
        pass

    def handle_any(self):
        url, body = urlsplit(self.path), self.rfile.read(int(self.headers.get("Content-Length") or 0)).decode()
        path, q = unquote(url.path.removeprefix("/api2/json")), dict(parse_qsl(url.query) + parse_qsl(body))
        s = self.server
        assert self.headers["Authorization"] == "PVEAPIToken=t"
        if self.command != "GET":
            s.calls.append((self.command, path, q))
        code, data = 200, None
        if (self.command, path) in s.broken:
            s.broken.remove((self.command, path))
            code = 500
        elif path == "/nodes":
            data = s.nodes
        elif path == "/cluster/firewall/groups/student-isolation":
            data = s.group
        elif path == "/cluster/nextid":
            code = 400 if int(q["vmid"]) in s.vms else 200
        elif path == "/cluster/resources":
            data = [{k: v for k, v in vm.items() if k not in ("rules", "ipset", "config", "options")} for vm in s.vms.values()]
            # Like the real one, the list is late: it shows what was there at the first call.
            s.late = data = s.late or data
        elif "/tasks/" in path:
            data = {"status": "stopped", "exitstatus": s.exitstatus}
        elif re.fullmatch(r"/nodes/[^/]+/qemu", path):
            vmid, node = int(q["vmid"]), path.split("/")[2]
            assert vmid not in s.vms, "the VM exists"
            assert "tags" not in q, "403 Permission check failed (VM.Config.Options): it is not in the pool yet"
            s.vms[vmid] = {"vmid": vmid, "node": node, "name": q["name"], "pool": q["pool"], "status": "stopped"}
            q["virtio0"] += ",size=3584M"
            s.vms[vmid].update(config=q, rules=[], ipset=None, options={}, maxdisk=2**30)
            data = f"UPID:{node}:create:"
        else:
            _, _, node, _, vmid, rest = (path + "/").split("/", 5)
            rest = rest.rstrip("/")
            vm = s.vms[int(vmid)]
            assert vm["node"] == node
            if rest == "status/start":
                assert vm["options"].get("policy_in") == "DROP" and vm["rules"], "started without its firewall"
                vm["status"], data = "running", f"UPID:{node}:start:"
            elif rest == "status/stop":
                vm["status"], data = "stopped", f"UPID:{node}:stop:"
            elif rest == "" and self.command == "DELETE":
                assert vm["status"] == "stopped", "Proxmox does not erase a running VM"
                del s.vms[int(vmid)]
                data = f"UPID:{node}:destroy:"
            elif rest == "config" and self.command == "GET":
                data = {**vm.get("config", {}), "tags": vm.get("tags", "")}
            elif rest == "config" and "tags" in q | dict.fromkeys(q.get("delete", "").split(",")):
                vm["tags"] = q.get("tags", "")
                vm["name"] = q.get("name", vm["name"])
            elif rest == "config":
                vm["config"].update(q)
            elif rest == "firewall/options":
                vm["options"] = q
            elif rest == "firewall/ipset":
                data = [{"name": "ipfilter-net0"}] if vm["ipset"] is not None else []
                if self.command == "POST":
                    vm["ipset"] = []
            elif rest == "firewall/ipset/ipfilter-net0":
                data = [{"cidr": c} for c in vm["ipset"]]
                if self.command == "POST":
                    vm["ipset"].append(q["cidr"])
            elif rest == "firewall/rules":
                data = [{**rule, "pos": i} for i, rule in enumerate(vm["rules"])]
                if self.command == "POST":  # like the real one: first, and off unless told otherwise
                    vm["rules"].insert(0, {**q, "enable": int(q.get("enable", 0))})
            elif rest.startswith("firewall/rules/"):
                vm["rules"].pop(int(rest.split("/")[2]))
            else:
                assert rest == "resize", rest
                old, new = re.search(r"size=(\d+)([MG])", vm["config"]["virtio0"]), int(q["size"].removesuffix("G"))
                step = new - int(old[1]) / (1024 if old[2] == "M" else 1)
                assert 0 < step <= 50, "smaller, or too slow for the 10 seconds of Proxmox"
                vm["config"]["virtio0"] = vm["config"]["virtio0"].replace(old[0], f"size={new}G")
        self.send_response(code)
        self.end_headers()
        self.wfile.write(json.dumps({"data": data}).encode())

    do_GET = do_POST = do_PUT = do_DELETE = handle_any


class Test(unittest.TestCase):
    def setUp(self):
        s = self.s = ThreadingHTTPServer(("127.0.0.1", 0), Proxmox)
        s.calls, s.broken, s.exitstatus, s.late = [], [], "OK", None
        s.group = [{"type": "out", "action": "DROP", "enable": 1, "dest": ",".join(settings.BLOCKED)}]
        s.nodes = [{"node": n, "status": "online", "mem": m * 2**30, "maxmem": 10 * 2**30} for n, m in zip(settings.NODES, (5, 2, 9))]
        old = {"vmid": 1000, "node": settings.NODES[2], "name": "Ada-Old-epitech-eu-Microsoft-SSO", "status": "running", "pool": "customers", "tags": "owner-ada.old"}
        s.vms = {1000: old, 1002: {**old, "vmid": 1002, "name": "not-a-student", "tags": ""}}
        threading.Thread(target=s.serve_forever, daemon=True).start()
        self.addCleanup(s.server_close)
        self.addCleanup(s.shutdown)
        self.assigned, self.offered, self.reinstalled, self.panel_is_down, self.keys, self.size, self.given = {}, [], [], False, [], [], []
        self.linked, self.told = [], []
        self.db = ledger.open_database(":memory:")
        self.addCleanup(self.db.close)
        self.add("Ada.Old@epitech.eu", "10.40.20.1", 1000)
        for patch in (
            mock.patch.object(settings, "PVE_URL", f"http://127.0.0.1:{s.server_port}"),
            mock.patch.object(panel, "ask", self.panel),
            mock.patch.object(machine, "JUST_SEIZED", {}),
            mock.patch.object(proxmox, "token", lambda: "t"),
        ):
            patch.start()
            self.addCleanup(patch.stop)

    def later(self, work, *words):
        self.s.late = None
        work(self.db, *words)

    def delete(self, *words):
        with mock.patch.object(time, "sleep", lambda _: setattr(self.s, "late", None)):
            self.later(servers.delete, *words)

    def panel(self, order, *words):
        if order == "offer":
            self.offered += words
        elif order == "keys":
            return self.keys
        elif order == "size":
            return self.size
        elif order == "servers":
            return self.given
        elif order == "reinstalled":
            if self.panel_is_down:
                raise OSError("the panel is down")
            self.reinstalled += words
        elif order == "linked":
            self.linked.append(words)
        elif order in ("full", "resized", "deleted", "runner-made", "runner-failed", "runner-deleted"):
            self.told.append((order, *words))
        else:
            self.assigned[words[1]] = words[0]

    def add(self, email, ipv4, vmid):
        values = (ledger.key(email), ipv4, f"2a0c:b641:891:1::{vmid}", settings.NODES[0], vmid)
        self.db.execute("INSERT INTO assignments (user_id, ipv4_address, ipv6_address, node, vmid) VALUES (?, ?, ?, ?, ?)", values)

    def test_a_student_finds_the_vm_they_have(self):
        self.later(servers.serve, "ada.old@epitech.eu", "debian-13")
        self.assertEqual(self.assigned, {"ada.old@epitech.eu": 1000})
        self.assertEqual(self.s.calls, [])

    def test_only_a_student_without_a_vm_may_choose(self):
        self.later(servers.serve, "ada.old@epitech.eu", "-")
        self.later(servers.serve, "bob.new@epitech.eu", "-")
        self.assertEqual((self.offered, self.assigned), (["bob.new@epitech.eu"], {"ada.old@epitech.eu": 1000}))
        with self.assertRaisesRegex(Refused, "unknown"):
            self.later(servers.serve, "bob.new@epitech.eu", "windows")
        self.assertEqual(self.s.calls, [])
        self.assertIsNone(ledger.find(self.db, "bob.new@epitech.eu"))

    def test_a_vm_outside_the_pool_is_left_alone(self):
        del self.s.vms[1000]["pool"]
        with self.assertRaisesRegex(Refused, "not in the pool"):
            self.later(servers.serve, "ada.old@epitech.eu", "debian-13")
        self.assertEqual((self.assigned, self.s.calls), ({}, []))

    def test_a_new_student_gets_a_vm(self):
        self.later(servers.serve, "bob.new@epitech.eu", "debian-13")
        vm = self.s.vms[1001]
        self.assertEqual(self.assigned, {"bob.new@epitech.eu": 1001})
        self.assertEqual((vm["node"], vm["status"], vm["name"]), (settings.NODES[1], "running", "vps-1001"))
        self.assertEqual(vm["tags"], "owner-bob.new")
        self.assertIn("import-from=proxmox-storage:import/debian-13.qcow2,", vm["config"]["virtio0"])
        self.assertIn(",cache=writeback,", vm["config"]["virtio0"])
        self.assertNotIn("discard", vm["config"]["virtio0"])
        self.assertIn(f",{settings.DISK_SPEED},", vm["config"]["virtio0"])
        self.assertIn("ip=10.40.20.2/24,gw=10.40.20.254,ip6=2a0c:b641:891:1:", vm["config"]["ipconfig0"])
        self.assertEqual(len(vm["ipset"]), 2)
        self.assertEqual([r["action"] for r in vm["rules"]], ["DROP", "student-isolation", "ACCEPT"])
        self.assertTrue(all(r["enable"] for r in vm["rules"]))
        self.assertNotIn("assword", json.dumps(self.s.calls))
        # The number of a machine that is not a student's is skipped.
        self.later(servers.serve, "eve.new@epitech.eu", "debian-13")
        self.assertEqual(self.assigned["eve.new@epitech.eu"], 1003)

    def test_the_ssh_keys_of_the_student_are_in_the_new_vm(self):
        good = "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIOMqqnkVzrm0SdG6UOoqKLsabgH5C9okWi0dh2l9GKJl"
        self.keys = [good, good[:-9]]  # the second one is cut: Proxmox would refuse everything
        self.later(servers.serve, "bob.new@epitech.eu", "debian-13")
        self.big_old_vm()
        self.later(servers.reinstall, "ada.old@epitech.eu", "debian-13", 1000)
        for vmid in (1000, 1001):
            self.assertEqual(unquote(self.s.vms[vmid]["config"]["sshkeys"]), good)
        self.keys = []
        self.later(servers.reinstall, "ada.old@epitech.eu", "debian-13", 1000)
        self.assertNotIn("sshkeys", self.s.vms[1000]["config"])

    def test_a_failure_is_picked_up_where_it_stopped(self):
        path = f"/nodes/{settings.NODES[1]}/qemu/1001"
        self.s.broken = [
            ("POST", f"/nodes/{settings.NODES[1]}/qemu"),
            ("POST", f"{path}/firewall/rules"),
            ("POST", f"{path}/status/start"),
            ("PUT", f"{path}/config"),
        ]
        for _ in range(4):
            with self.assertRaises(OSError):
                self.later(servers.serve, "bob.new@epitech.eu", "debian-13")
            self.assertEqual(self.assigned, {})
        self.later(servers.serve, "bob.new@epitech.eu", "debian-13")
        self.assertEqual(self.assigned, {"bob.new@epitech.eu": 1001})
        self.assertEqual(len(self.s.vms[1001]["rules"]), len(settings.RULES))
        self.assertEqual(self.db.execute("SELECT COUNT(*) FROM assignments").fetchone(), (2,))
        self.assertEqual(sum(path.endswith("/qemu") for _, path, _ in self.s.calls), 2)

    def big_old_vm(self):
        net0 = "virtio=BC:24:11:66:88:B4,bridge=vmbr0,firewall=1,rate=12.5,tag=4020"
        self.s.vms[1000].update(config={"cores": 8, "memory": "16384", "net0": net0, "cicustom": "user=x", "virtio0": "proxmox-storage:1000/d.qcow2,discard=on,iops_rd=2000,mbps_rd=100,size=64G"}, tags="overclock;owner-ada.old", maxdisk=64 * 2**30)
        return net0

    def test_reinstall_keeps_the_number_the_addresses_and_the_size(self):
        net0 = self.big_old_vm()
        self.later(servers.reinstall, "ada.old@epitech.eu", "debian-13", 1000)
        vm, config = self.s.vms[1000], self.s.vms[1000]["config"]
        self.assertEqual((vm["status"], vm["tags"], vm["node"], vm["pool"]), ("running", "owner-ada.old;overclock", settings.NODES[2], "customers"))
        self.assertEqual((config["cores"], config["memory"], config["net0"]), ("8", "16384", net0))
        self.assertIn("ip=10.40.20.1/24", config["ipconfig0"])
        self.assertIn("import/debian-13.qcow2", config["virtio0"])
        self.assertEqual(config["cicustom"], settings.VM["cicustom"])
        # Its own speed is kept; the new disk has the cache and no longer the discard that the old one had.
        self.assertTrue(config["virtio0"].endswith(",cache=writeback,iops_rd=2000,mbps_rd=100,size=64G"), config["virtio0"])
        self.assertNotIn("discard", config["virtio0"])
        self.assertEqual((self.reinstalled, len(vm["rules"])), ([1000], len(settings.RULES)))

    def do_links(self, *lines):
        self.s.late = None
        for _, work, words in links.jobs(self.db, lines):
            work(*words)

    def test_two_vms_talk_to_each_other_when_both_owners_want_it(self):
        self.big_old_vm()
        self.later(servers.serve, "bob.new@epitech.eu", "debian-13")
        ada, bob = self.s.vms[1000], self.s.vms[1001]
        ada["rules"] = [{"type": "group", "action": "client-isolation", "enable": 1}]
        before = [dict(rule) for rule in bob["rules"]]
        [bob_ipv6] = self.db.execute("SELECT ipv6_address FROM assignments WHERE vmid = 1001").fetchone()

        def first(vm):
            return tuple(vm["rules"][0].get(key) for key in ("type", "action", "dest", "enable"))

        self.do_links("1001 1000 0")
        self.assertEqual(self.linked, [("1001", "1000")])
        self.assertEqual((first(ada), first(bob)), (("out", "ACCEPT", bob_ipv6, 1), ("out", "ACCEPT", "2a0c:b641:891:1::1000", 1)))
        self.assertEqual((ada["rules"][1]["action"], bob["rules"][1:]), ("client-isolation", before))
        # The panel is told until it knows, and nothing is done twice.
        self.s.calls.clear()
        self.do_links("1001 1000 0")
        self.do_links("1001 1000 1")
        self.assertEqual((self.linked, self.s.calls), ([("1001", "1000")] * 2, []))
        # A reinstallation empties the firewall: the link is made again.
        self.later(servers.reinstall, "ada.old@epitech.eu", "debian-13", 1000)
        self.assertEqual((len(self.s.vms[1000]["rules"]), len(bob["rules"])), (len(settings.RULES), len(settings.RULES)), "Bob's side is closed too")
        self.do_links("1001 1000 0")
        self.assertEqual((first(self.s.vms[1000])[2], len(self.s.vms[1000]["rules"]), len(bob["rules"])), (bob_ipv6, len(settings.RULES) + 1, len(settings.RULES) + 1))
        # Only this rule goes away, even if someone put another one before it.
        bob["rules"].insert(0, {"type": "in", "action": "DROP", "enable": 1})
        self.do_links()
        self.assertEqual((bob["rules"][1:], len(self.s.vms[1000]["rules"])), (before, len(settings.RULES)))
        self.assertEqual(self.db.execute("SELECT COUNT(*) FROM links").fetchone(), (0,))

    def test_a_link_that_fails_half_way_and_one_that_is_refused(self):
        self.big_old_vm()
        self.later(servers.serve, "bob.new@epitech.eu", "debian-13")
        ada, bob = self.s.vms[1000], self.s.vms[1001]
        ada["rules"] = []
        self.s.broken = [("POST", f"/nodes/{settings.NODES[1]}/qemu/1001/firewall/rules")]
        with self.assertRaises(OSError):
            self.do_links("1000 1001 0")
        self.do_links("1000 1001 0")
        self.assertEqual((len(ada["rules"]), len(bob["rules"])), (1, len(settings.RULES) + 1))
        self.s.calls.clear()
        for pair in ("1000 1002 0", "1000 7 0"):  # not the VM of a student
            with self.assertRaisesRegex(Refused, "by hand"):
                self.do_links("1000 1001 1", pair)
        self.add("eve@epitech.eu", "10.40.20.9", 1009)
        with self.assertRaisesRegex(Refused, "missing"):
            self.do_links("1000 1001 1", "1000 1009 0")
        self.assertEqual(len(ada["rules"]), 1, "no rule stays without its row")
        with mock.patch.object(settings, "MAX_LINKS", 1), self.assertRaisesRegex(Refused, "already 1"):
            self.do_links("1000 1001 1", "1001 1009 0")
        # Two VMs of the same person do not count.
        self.add("Ada.Old@epitech.eu 2", "10.40.20.10", 1010)
        self.s.vms[1010] = {**ada, "vmid": 1010, "rules": []}
        self.s.late = None
        with mock.patch.object(settings, "MAX_LINKS", 1):
            self.do_links("1000 1001 1", "1010 1000 0")
        self.assertEqual(len(self.s.vms[1010]["rules"]), 1)
        self.db.execute("DELETE FROM links WHERE b = 1001")  # only the pair of hers is left
        with mock.patch.object(settings, "MAX_LINKS", 1):
            links.link(self.db, 1000, 1001, True)
        # A VM that is gone from Proxmox does not keep the other one open.
        del self.s.vms[1000]
        self.do_links()
        self.assertEqual(len(bob["rules"]), len(settings.RULES))

    def test_the_tag_of_the_owner(self):
        self.assertEqual(machine.owner_tag("Bob.New@Epitech.eu 2"), "owner-bob.new")
        self.assertEqual(machine.owner_tag("jo.doe@gmail.com"), "owner-jo.doe_gmail.com")
        self.assertEqual(machine.owner_tag("jo@notepitech.eu"), "owner-jo_notepitech.eu")

    def test_nothing_changes_a_vm_without_the_tag_of_its_owner(self):
        ada, vm = "ada.old@epitech.eu", self.s.vms[1000]
        self.big_old_vm()
        for tags in ("", "overclock", "owner-bob", "owner-ada.old2;overclock"):
            vm["tags"] = tags
            for work in ((servers.serve, ada, "-"), (servers.delete, ada, 1000), (servers.reinstall, ada, "debian-13", 1000), (servers.resize, ada, 1000, "2", "4096", "64")):
                with self.subTest(tags=tags, work=work), self.assertRaisesRegex(Refused, "does not have the tag owner-ada.old:"):
                    self.later(*work)
        self.assertEqual((self.s.calls, self.assigned), ([], {}))
        vm["tags"] = "overclock;owner-ada.old"
        self.delete(ada, 1000)
        self.assertNotIn(1000, self.s.vms)

    def test_a_seized_vm_is_shown_and_never_changed(self):
        ada = "ada.old@epitech.eu"
        self.big_old_vm()
        self.s.vms[1000].update(tags="owner-ada.old;seizure;provisioning", status="stopped")
        self.later(servers.serve, ada, "-")
        self.assertEqual((self.assigned, self.offered), ({ada: 1000}, []), "the panel shows it as suspended")
        self.given = ["1000"]
        for system in ("-", "debian-13"):
            self.later(servers.serve, ada, system)
        self.assertEqual((self.assigned, self.offered), ({ada: 1000}, []), "and she gets no other one")
        for work in ((servers.delete, ada, 1000), (servers.reinstall, ada, "debian-13", 1000), (servers.resize, ada, 1000, "2", "4096", "64"), (links.let_through, "2a0c::1", True)):
            with self.subTest(work=work), self.assertRaisesRegex(Refused, "has the tag seizure"):
                self.s.late = None
                work[0](1000, *work[1:]) if work[0] is links.let_through else work[0](self.db, *work[1:])
        links.let_through(1000, "2a0c::1", False)
        # The tag is read again just before a VM is erased: the list may not show it yet.
        self.s.vms[1002]["tags"] = "seizure"
        with self.assertRaisesRegex(Refused, "has the tag seizure"):
            machine.erase({"vmid": 1002, "node": settings.NODES[2], "status": "running"})
        self.assertEqual(self.s.calls, [])

    def test_an_admin_suspends_a_vm_in_the_panel(self):
        ada, path = self.s.vms[1000], f"/nodes/{settings.NODES[2]}/qemu/1000"
        machine.seize(1000, dry_run=True)
        self.assertEqual(self.s.calls, [])
        machine.seize(1000)
        self.assertEqual((ada["tags"], ada["status"]), ("owner-ada.old;seizure", "stopped"))
        change = {"tags": "owner-ada.old;seizure", "onboot": "0", "protection": "1"}
        self.assertEqual(self.s.calls, [("POST", f"{path}/status/stop", {}), ("PUT", f"{path}/config", change)])
        # Once, also while the list of Proxmox is late: an admin may start it to look at it.
        ada["status"] = "running"
        machine.seize(1000)
        self.s.late = None
        machine.seize(1000)
        self.assertEqual((len(self.s.calls), ada["status"]), (2, "running"))
        del self.s.vms[1002]["pool"]
        self.s.late = None
        for vmid in (1002, 7):
            with self.assertRaisesRegex(Refused, "by hand"):
                machine.seize(vmid)
        # Never more than MAX_SEIZED at once, however the panel asks, and while the list of Proxmox is late.
        more = range(2000, 2000 + settings.MAX_SEIZED)
        self.s.vms.update({vmid: {**ada, "vmid": vmid, "tags": ""} for vmid in more})
        self.s.late, done = None, []
        for vmid in more:
            try:
                machine.seize(vmid)
                done.append(vmid)
            except Refused as error:
                self.assertIn("already", str(error))
        self.assertEqual(done, [*more][:-1], "with the VM of Ada")

    def test_the_size_that_an_admin_chose(self):
        self.size = ["4 6144 120"]
        self.s.broken = [("PUT", f"/nodes/{settings.NODES[1]}/qemu/1001/firewall/options")]
        with self.assertRaises(OSError):
            self.later(servers.serve, "bob.new@epitech.eu", "debian-13")
        self.later(servers.serve, "bob.new@epitech.eu", "debian-13")
        config = self.s.vms[1001]["config"]
        self.assertEqual((config["cores"], config["memory"], self.s.vms[1001]["status"]), ("4", "6144", "running"))
        self.assertEqual([q["size"] for _, path, q in self.s.calls if path.endswith("/resize")], ["50G", "100G", "120G"])
        # It is for the next VM: a reinstall keeps the size of the one it erases.
        self.big_old_vm()
        self.later(servers.reinstall, "ada.old@epitech.eu", "debian-13", 1000)
        config = self.s.vms[1000]["config"]
        self.assertEqual((config["cores"], config["memory"]), ("8", "16384"))

    def test_a_second_vm(self):
        ada = "ada.old@epitech.eu"
        self.big_old_vm()
        self.given = ["1000"]  # the panel lists her again: she may have one more
        self.later(servers.serve, ada, "-")
        self.assertEqual((self.offered, self.s.calls), ([ada], []))
        self.s.broken = [("POST", f"/nodes/{settings.NODES[1]}/qemu/1001/status/start")]
        with self.assertRaises(OSError):
            self.later(servers.serve, ada, "debian-13")
        self.later(servers.serve, ada, "debian-13")
        first, second = self.s.vms[1000], self.s.vms[1001]
        self.assertEqual((self.assigned, second["name"], second["status"]), ({ada: 1001}, "vps-1001", "running"))
        self.assertIn("Student: ada.old@epitech.eu\n", second["config"]["description"])
        self.assertEqual(self.db.execute("SELECT COUNT(DISTINCT ipv6_address), COUNT(*) FROM assignments").fetchone(), (2, 2))
        self.assertEqual(sum(path.endswith("/qemu") for _, path, _ in self.s.calls), 1)
        # Each one is reinstalled alone, with its own name and addresses.
        self.given = ["1000", "1001"]
        self.later(servers.reinstall, ada, "almalinux-10", 1001)
        self.assertIs(self.s.vms[1000], first)
        again = self.s.vms[1001]
        self.assertEqual((again["name"], again["ipset"]), (second["name"], second["ipset"]))
        self.assertIn("almalinux-10", again["config"]["virtio0"])
        self.later(servers.reinstall, ada, "debian-13", 1000)
        self.assertEqual((self.s.vms[1000]["name"], self.s.vms[1001]), ("vps-1000", again))
        # The first one is gone from Proxmox and from the panel: it is the one made again.
        del self.s.vms[1000]
        self.given = ["1001"]
        self.later(servers.serve, ada, "debian-13")
        self.assertEqual((self.assigned[ada], sorted(self.s.vms)), (1000, [1000, 1001, 1002]))

    def test_not_too_many_vms(self):
        ada = "ada.old@epitech.eu"
        self.given = ["1000", *(str(3000 + number) for number in range(2, settings.MAX_SERVERS + 1))]
        for number in range(2, settings.MAX_SERVERS + 1):
            self.add(f"{ada} {number}", f"10.40.20.{number}", 3000 + number)
        self.later(servers.serve, ada, "debian-13")
        for i in range(settings.MAX_EXTRA - settings.MAX_SERVERS + 1):
            self.add(f"s{i}@epitech.eu 2", f"10.40.20.{100 + i}", 4000 + i)
        self.add("bob.new@epitech.eu", "10.40.20.90", 5000)
        self.given = ["5000"]
        self.later(servers.serve, "bob.new@epitech.eu", "debian-13")
        self.assertEqual((self.told, self.s.calls), ([("full", ada), ("full", "bob.new@epitech.eu")], []))

    def test_a_size_that_makes_no_sense_makes_nothing(self):
        self.s.calls.clear()
        for size in ("17 4096 32", "2 999999 32", "2 4096 501", "0 4096 32", "2 4096", "2 -1 32"):
            self.size = [size]
            with self.assertRaises(Refused):
                self.later(servers.serve, "bob.new@epitech.eu", "debian-13")
        self.size = ["16 65536 500"]  # allowed, but no node has so much
        self.later(servers.serve, "bob.new@epitech.eu", "debian-13")
        self.assertEqual((self.told, self.s.calls, ledger.find(self.db, "bob.new@epitech.eu")), ([("full", "bob.new@epitech.eu")], [], None))

    def test_the_last_memory_is_for_first_vms(self):
        ada = "ada.old@epitech.eu"
        self.given = ["1000"]
        with mock.patch.object(settings, "MAX_MEMORY", 19):  # 16 GB are used
            self.later(servers.serve, ada, "debian-13")
            self.assertEqual((self.told, self.s.calls), ([("full", ada)], []))
            self.later(servers.serve, "bob.new@epitech.eu", "debian-13")
            self.assertEqual(self.assigned, {"bob.new@epitech.eu": 1001})
            self.size = ["1 2048 32"]
            self.later(servers.serve, ada, "debian-13")
            self.assertEqual(self.assigned[ada], 1003)

    def test_a_new_size(self):
        ada, path = "ada.old@epitech.eu", f"/nodes/{settings.NODES[2]}/qemu/1000"
        self.big_old_vm()
        self.s.nodes[2]["mem"] = 5 * 2**30
        for size in (["17", "4096", "64"], ["2", "4096"], ["2", "4096", "501"], ["0", "4096", "64"]):
            with self.assertRaises(Refused):
                self.later(servers.resize, ada, 1000, *size)
        with self.assertRaises(Refused):
            self.later(servers.resize, "bob.new@epitech.eu", 1000, "2", "4096", "64")
        self.later(servers.resize, ada, 1000, "8", str(16384 + 6144), "64")  # its node has 5 GB left
        with mock.patch.object(settings, "MAX_MEMORY", 12):
            self.later(servers.resize, ada, 1000, "8", str(16384 + 2048), "64")
        self.assertEqual((self.told, self.s.calls), ([("full", 1000)] * 2, []))
        self.s.broken = [("PUT", f"{path}/config")]
        with self.assertRaises(OSError):
            self.later(servers.resize, ada, 1000, "4", "18432", "130")
        self.later(servers.resize, ada, 1000, "4", "18432", "130")
        config = self.s.vms[1000]["config"]
        self.assertEqual((config["cores"], config["sockets"], config["memory"], self.told[2:]), ("4", "1", "18432", [("resized", 1000)]))
        self.assertTrue(config["virtio0"].endswith("size=130G"))
        self.assertEqual((self.s.vms[1000]["status"], self.s.vms[1000]["tags"]), ("running", "overclock;owner-ada.old"))
        # Less memory needs no room, and a disk never gets smaller.
        with mock.patch.object(settings, "MAX_MEMORY", 0):
            self.later(servers.resize, ada, 1000, "1", "2048", "32")
        self.assertEqual((config["memory"], config["virtio0"][-9:]), ("2048", "size=130G"))

    def test_a_deleted_vm_leaves_its_number_and_addresses_to_its_owner(self):
        ada = "ada.old@epitech.eu"
        self.big_old_vm()
        before = ledger.find(self.db, ada)
        with mock.patch.object(time, "sleep"):
            self.later(servers.delete, ada, 1000)
        self.assertNotIn(1000, self.s.vms)
        self.assertEqual(self.told, [], "Proxmox still shows it: the panel is not told")
        self.later(servers.delete, ada, 1000)
        self.assertEqual(self.told, [("deleted", 1000)])
        self.later(servers.serve, "bob.new@epitech.eu", "debian-13")
        self.later(servers.serve, ada, "-")
        self.assertEqual((self.offered, sorted(self.s.vms)), ([ada], [1001, 1002]))
        self.later(servers.serve, ada, "almalinux-10")
        self.assertEqual((self.assigned[ada], ledger.find(self.db, ada)), (1000, before))
        self.assertIn(f"ip6={before[2]}/64", self.s.vms[1000]["config"]["ipconfig0"])

    def test_a_ci_runner_is_a_vm_of_its_own_and_leaves_nothing_behind(self):
        bob = "bob.new@epitech.eu"
        self.later(runners.serve, 7, bob, "asked")
        vm = self.s.vms[1001]
        [(order, number, vmid, address)] = self.told
        self.assertEqual((order, number, vmid), ("runner-made", 7, 1001))
        self.assertIn(f"ip6={address}/64", vm["config"]["ipconfig0"], "the panel knows the VM by this address")
        self.assertEqual((vm["status"], vm["tags"], len(vm["rules"])), ("running", "owner-bob.new;runner", len(settings.RULES)))
        self.assertEqual([vm["config"][key] for key in ("cores", "memory", "cicustom")], ["2", "4096", "vendor=proxmox-storage:snippets/runner-vendor.yaml"])
        self.assertIn("import/debian-13.qcow2", vm["config"]["virtio0"])
        self.assertIn("size=30G", vm["config"]["virtio0"])
        self.assertNotIn("sshkeys", vm["config"], "nobody signs in")
        # It is not one of their servers: their first server is still their first.
        self.later(servers.serve, bob, "debian-13")
        self.assertEqual((self.assigned[bob], ledger.find(self.db, bob)[0], ledger.find(self.db, "bob.new@epitech.eu 2")), (1003, 1003, None))
        # Asked twice, after a failure of the panel: the same VM.
        self.later(runners.serve, 7, bob, "asked")
        self.assertEqual((sorted(self.s.vms), self.told[1:]), ([1000, 1001, 1002, 1003], [("runner-made", 7, 1001, address)]))

        # Not the runner of another person, not a VM without the tag, and the late list hides no VM.
        with self.assertRaises(Refused):
            self.later(runners.serve, 7, "eve@epitech.eu", "deleting")
        vm["tags"] = "owner-bob.new"
        with self.assertRaises(Refused):
            self.later(runners.serve, 7, bob, "deleting")
        vm["tags"] = "owner-bob.new;runner"
        self.s.late = [g for g in (self.s.late or []) if g["vmid"] != 1001]
        with self.assertRaises(OSError):
            runners.serve(self.db, 7, bob, "deleting")
        self.assertIn(1001, self.s.vms)
        self.told.clear()
        with mock.patch.object(time, "sleep", lambda _: setattr(self.s, "late", None)):
            self.later(runners.serve, 7, bob, "deleting")
        self.assertEqual((sorted(self.s.vms), self.told, ledger.find(self.db, "runner-7")), ([1000, 1002, 1003], [("runner-deleted", 7)], None))
        # Deleted before it was made, and the next one gets the address that came back.
        self.later(runners.serve, 8, bob, "deleting")
        self.later(runners.serve, 9, bob, "asked")
        self.assertEqual(self.told[1:], [("runner-deleted", 8), ("runner-made", 9, 1004, ledger.find(self.db, "runner-9")[2])])
        self.assertEqual(ledger.find(self.db, "runner-9")[1], "10.40.20.2", "the IPv4 address of the deleted runner")

    def test_not_too_many_ci_runners_and_servers_first(self):
        with mock.patch.object(settings, "MAX_RUNNERS", 1):
            self.later(runners.serve, 1, "bob.new@epitech.eu", "asked")
            self.later(runners.serve, 2, "eve@epitech.eu", "asked")
        self.assertEqual([told[:2] for told in self.told], [("runner-made", 1), ("runner-failed", 2)])
        self.assertEqual(sorted(self.s.vms), [1000, 1001, 1002])
        with mock.patch.object(settings, "MAX_MEMORY", 16):  # the nodes use 16 GB
            self.later(runners.serve, 3, "eve@epitech.eu", "asked")
        self.assertEqual((self.told[2][:2], sorted(self.s.vms)), (("runner-failed", 3), [1000, 1001, 1002]))
        with mock.patch.object(ledger, "check_erased", side_effect=Refused("too many in a day")), self.assertRaises(Refused):
            self.later(runners.serve, 1, "bob.new@epitech.eu", "deleting")
        self.assertIn(1001, self.s.vms)

    def test_the_late_list_of_proxmox_is_not_believed(self):
        self.big_old_vm()
        self.later(servers.reinstall, "ada.old@epitech.eu", "debian-13", 1000)
        self.later(servers.serve, "bob.new@epitech.eu", "debian-13")
        for vmid in (1000, 1001):
            self.assertEqual((self.s.vms[vmid]["status"], len(self.s.vms[vmid]["rules"])), ("running", len(settings.RULES)))

    def test_a_failed_reinstall_continues_and_never_erases_the_new_vm(self):
        net0 = self.big_old_vm()
        path = f"/nodes/{settings.NODES[2]}/qemu"
        # The third one: between the creation and its tag.
        self.s.broken = [("DELETE", f"{path}/1000"), ("POST", path), ("PUT", f"{path}/1000/config"), ("POST", f"{path}/1000/status/start")]
        for _ in range(4):
            with self.assertRaises(OSError):
                self.later(servers.reinstall, "ada.old@epitech.eu", "debian-13", 1000)
        self.panel_is_down = True
        for _ in range(2):
            with self.assertRaisesRegex(OSError, "panel is down"):
                self.later(servers.reinstall, "ada.old@epitech.eu", "debian-13", 1000)
        self.panel_is_down = False
        self.later(servers.reinstall, "ada.old@epitech.eu", "debian-13", 1000)
        self.assertEqual(self.s.vms[1000]["config"]["net0"], net0)
        self.assertEqual(self.s.vms[1000]["tags"], "owner-ada.old;overclock")
        self.assertEqual(sum(call[0] == "DELETE" and call[1] == f"{path}/1000" for call in self.s.calls), 2)
        # Asked again later, it is done again.
        self.later(servers.reinstall, "ada.old@epitech.eu", "almalinux-10", 1000)
        self.assertIn("import/almalinux-10.qcow2", self.s.vms[1000]["config"]["virtio0"])
        self.assertEqual(str(self.s.vms[1000]["config"]["ciupgrade"]), "0", "no upgrade at the first start")

    def test_what_is_never_erased(self):
        self.big_old_vm()
        self.add("carl@epitech.eu", "10.40.20.9", 1002)
        self.s.vms[1002]["config"] = self.s.vms[1000]["config"]
        for email, system, vmid in (
            ("ada.old@epitech.eu", "debian-13", 1002),  # of someone else
            ("bob.new@epitech.eu", "debian-13", 1000),  # of someone else
            ("carl@epitech.eu", "debian-13", 1002),  # another machine behind the number
            ("ada.old@epitech.eu", "windows", 1000),
        ):
            with self.assertRaises(Refused):
                self.later(servers.reinstall, email, system, vmid)
            if system != "windows":
                with self.assertRaises(Refused):
                    self.later(servers.delete, email, vmid)
        servers.reinstall(self.db, "ada.old@epitech.eu", "debian-13", 1000, dry_run=True)
        good, self.s.group = self.s.group, []
        with self.assertRaisesRegex(Refused, "student-isolation"):
            self.later(servers.reinstall, "ada.old@epitech.eu", "debian-13", 1000)
        self.s.group = good
        self.db.executemany("INSERT INTO reinstalls (vmid, kept, state) VALUES (?, '', 'told')", [(1,)] * settings.MAX_ERASED)
        with self.assertRaisesRegex(Refused, "in a day"):
            self.later(servers.reinstall, "ada.old@epitech.eu", "debian-13", 1000)
        with self.assertRaisesRegex(Refused, "in a day"):
            self.later(servers.delete, "ada.old@epitech.eu", 1000)
        self.assertEqual((self.s.calls, self.reinstalled, self.told), ([], [], []))

    def test_a_reinstallation_that_waited_counts_on_the_day_it_erases(self):
        ada = "ada.old@epitech.eu"
        self.big_old_vm()
        with mock.patch.object(panel, "ssh_keys", side_effect=OSError("the panel does not answer")), self.assertRaises(OSError):
            self.later(servers.reinstall, ada, "debian-13", 1000)
        # Days later, when 20 other VMs were erased in the day, it still waits.
        self.db.execute("UPDATE reinstalls SET started_at = datetime('now', '-3 days')")
        self.db.executemany("INSERT INTO reinstalls (vmid, kept, state) VALUES (?, '', 'told')", [(1,)] * settings.MAX_ERASED)
        with self.assertRaisesRegex(Refused, "in a day"):
            self.later(servers.reinstall, ada, "debian-13", 1000)
        self.assertEqual(self.s.calls, [])
        self.db.execute("DELETE FROM reinstalls WHERE vmid = 1")
        self.later(servers.reinstall, ada, "debian-13", 1000)
        recent = "SELECT COUNT(*) FROM reinstalls WHERE started_at > datetime('now', '-1 minute')"
        self.assertEqual((self.reinstalled, self.db.execute(recent).fetchone()), ([1000], (1,)))

    def test_the_list_of_members_of_the_panel_takes_so_many_new_people_a_day(self):
        people = [f"new{n:03}@epitech.eu" for n in range(settings.MAX_ADDED + 1)]
        with self.assertLogs(level="INFO") as journal:
            # A stolen panel can answer anything: what is not an address is left out.
            self.assertEqual(ledger.members(self.db, [*people, "x y@epitech.eu", "owner;seizure", "a@b", ""]), set(people[:-1]))
            self.assertEqual(ledger.members(self.db, people), set(people[:-1]), "the last one waits for tomorrow")
            self.assertEqual(sum("not before tomorrow" in line for line in journal.output), 1, "told once")
            # The panel does not answer: those of before stay. Then one is taken out, and comes back without a new count.
            self.assertEqual(ledger.members(self.db, None), set(people[:-1]))
            self.assertEqual(ledger.members(self.db, []), set(people[:-1]), "an empty list is a panel that lost its database")
            self.assertEqual(ledger.members(self.db, people[1:]), set(people[1:-1]))
            self.assertEqual(ledger.members(self.db, people), set(people[:-1]), "taking one away makes no room for another")
            # The day after, the last one gets in.
            self.db.execute("UPDATE members SET at = datetime('now', '-2 days')")
            self.assertEqual(ledger.members(self.db, people), set(people))

    def test_nothing_the_panel_answers_stops_the_service(self):
        rounds = iter([["one-word"], KeyboardInterrupt()])

        def fake_panel(order, *words):
            answer = next(rounds) if order == "list" else []
            if isinstance(answer, BaseException):
                raise answer
            return answer

        with mock.patch.object(panel, "ask", fake_panel), mock.patch.object(ledger, "open_database", lambda _: self.db), mock.patch.object(time, "sleep") as sleep:
            with self.assertRaises(KeyboardInterrupt):
                service.main()
        self.assertEqual(sleep.call_count, 1)

    def test_a_task_that_fails_is_a_failure(self):
        self.s.exitstatus = "no space left"
        with self.assertRaisesRegex(OSError, "no space left"):
            self.later(servers.serve, "bob.new@epitech.eu", "debian-13")
        self.assertEqual(self.assigned, {})

    def test_the_vm_of_someone_else_is_never_given(self):
        self.add("carl@epitech.eu", "10.40.20.9", 1002)
        with self.assertRaises(Refused):
            self.later(servers.serve, "carl@epitech.eu", "debian-13")
        self.assertEqual((self.assigned, self.s.calls), ({}, []))

    def test_no_new_vm_without_the_isolation(self):
        [good] = self.s.group
        for group in ([], [{**good, "enable": 0}], [{**good, "dest": "10.0.0.0/8"}], [{**good, "dport": "22"}], [{**good, "action": "ACCEPT", "dest": "10.40.20.254"}, good]):
            self.s.group = group
            with self.assertRaisesRegex(Refused, "student-isolation"):
                self.later(servers.serve, "bob.new@epitech.eu", "debian-13")
        self.assertEqual((self.assigned, self.s.calls), ({}, []))

    def test_dry_run_changes_nothing(self):
        for email in ("ada.old@epitech.eu", "bob.new@epitech.eu"):
            servers.serve(self.db, email, "debian-13", dry_run=True)
        self.assertEqual((self.assigned, self.s.calls), ({}, []))
        self.assertIsNone(ledger.find(self.db, "bob.new@epitech.eu"))

    def test_the_gateway_is_not_given(self):
        for last in range(2, 254):
            self.add(f"s{last}@epitech.eu", f"10.40.20.{last}", 2000 + last)
        with self.assertRaisesRegex(Refused, "no IPv4"):
            self.later(servers.serve, "bob.new@epitech.eu", "debian-13")

    def test_only_an_online_node_is_used(self):
        self.s.nodes[1]["status"] = "offline"
        self.assertEqual(proxmox.freest_node(1), settings.NODES[0])

    def test_the_loop_only_serves_the_list_and_waits_after_a_failure(self):
        served = []

        def serve(_, email, system, dry_run):
            served.append(email)
            raise OSError("broken")

        rounds = iter([["bob@epitech.eu debian-13", "stranger@epitech.eu -", "eve@epitech.eu ?", "eve@epitech.eu debian-13 1007"], OSError("panel is down"), ["bob@epitech.eu debian-13"]])
        # The pair of infra.db stays open while the panel does not answer. Then nobody wants it any more.
        changes = iter([["bob@epitech.eu 1005 delete", "stranger@epitech.eu 1006 delete", "eve@epitech.eu 1007 2 4096 32"], []])
        wanted = iter([["1001 1000 1", "1003 1002 0"], OSError("panel is down"), ["1002 1003 0"]])
        self.db.execute("INSERT INTO links VALUES (1000, 1001)")
        linked = []

        def link(_, a, b, allowed):
            linked.append((a, b, allowed))
            if allowed:
                raise Refused("broken")

        waits, states = iter([["a"], OSError("panel is down"), KeyboardInterrupt()]), []
        # One VM to suspend, then the panel is down, then something that is not a VM.
        suspended, seized = iter([["1004"], OSError("panel is down"), ["x"]]), []

        told = []
        # One of a member, one of a stranger, a deletion of a stranger; then the panel is down; then words that are no runner.
        runner_lines = iter([["3 Bob@epitech.eu asked", "4 stranger@epitech.eu asked", "5 stranger@epitech.eu deleting"], OSError("panel is down"), ["x"]])
        made, failed = [], []

        def fake_panel(order, *words):
            if order == "refuse":
                return told.append(words)
            if order == "students":
                return ["Bob@epitech.eu", "eve@epitech.eu"]
            if order == "runner-failed":
                return failed.append(words)
            answer = next({"list": rounds, "changes": changes, "links": wanted, "wait": waits, "suspended": suspended, "runners": runner_lines}[order])
            if order == "wait":
                states.append(words)
            if isinstance(answer, BaseException):
                raise answer
            return answer

        def reinstall(_, email, system, vmid, dry_run):
            served.append((email, system, vmid))

        changed = []

        def change(_, *words):
            changed.append(words)

        fakes = {
            servers: {"serve": serve, "reinstall": reinstall, "delete": change, "resize": change},
            runners: {"serve": lambda _, *words: made.append(words)},
            links: {"link": link},
            machine: {"seize": lambda vmid, _: seized.append(vmid)},
            panel: {"ask": fake_panel},
            ledger: {"open_database": lambda _: self.db},
        }
        for module, names in fakes.items():
            self.enterContext(mock.patch.multiple(module, **names))
        with mock.patch.object(time, "sleep") as sleep, self.assertRaises(KeyboardInterrupt):
            service.main()
        self.assertEqual((states, sleep.call_count), ([(), ("a",), ("a",)], 1))
        self.assertEqual(told, [("stranger@epitech.eu",)], "the panel tells who is not in the list")
        self.assertEqual(served, ["bob@epitech.eu", ("eve@epitech.eu", "debian-13", 1007)])
        self.assertEqual(changed, [("bob@epitech.eu", 1005), ("eve@epitech.eu", 1007, "2", "4096", "32")])
        self.assertEqual(linked, [(1002, 1003, True), (1000, 1001, False)])
        self.assertEqual(seized, [1004])
        self.assertEqual(made, [(3, "bob@epitech.eu", "asked"), (5, "stranger@epitech.eu", "deleting")])
        self.assertEqual(failed, [(4, "Your account is not on our list of members.")])

    def test_an_empty_database_stops_the_service(self):
        with mock.patch.object(settings, "DATA", self.enterContext(tempfile.TemporaryDirectory())):
            with self.assertRaisesRegex(SystemExit, "knows no VM"):
                service.main()

    def test_the_database_of_the_old_service_is_read_as_it_is(self):
        columns = [row[1] for row in self.db.execute("PRAGMA table_info(assignments)")]
        self.assertEqual(columns, ["id", "user_id", "ipv4_address", "ipv6_address", "node", "vmid", "assigned_at"])


if __name__ == "__main__":
    unittest.main()
