"""What provision-fr-mlh1 may ask over SSH: who waits for a VM or a new system, with which SSH keys, which VMs may talk to each other, and to say that it is done."""

import json
import os
import sqlite3
import sys

words = os.environ.get("SSH_ORIGINAL_COMMAND", "").split()
database = sqlite3.connect("file:/var/lib/pve-panel/panel.db?mode=rw", uri=True, timeout=20, isolation_level=None)
WAITING = "NOT is_admin AND NOT deleting AND (SELECT COUNT(*) FROM vms WHERE user_id = users.id) < vm_count"
NOW = "CAST(strftime('%s', 'now') AS INTEGER)"

if words == ["list"]:
    # The system: "-" before the offer, "?" before the choice.
    for email, system in database.execute(f"SELECT email, os FROM users WHERE {WAITING} ORDER BY id"):
        print(email, "-" if system is None else system or "?")
    reinstalls = "SELECT email, reinstall, vmid FROM vms JOIN users ON users.id = user_id WHERE reinstall IS NOT NULL"
    for row in database.execute(reinstalls):
        print(*row)
elif len(words) == 2 and words[0] == "offer":
    database.execute(f"UPDATE users SET os = '' WHERE email = ? AND os IS NULL AND {WAITING}", (words[1],))
elif len(words) == 2 and words[0] == "keys":
    for (keys,) in database.execute("SELECT ssh_keys FROM users WHERE email = ? AND ssh_keys != ''", (words[1],)):
        print(keys)
elif len(words) == 2 and words[0] == "size":
    # "cores MB GB", only if an admin chose a size.
    for (size,) in database.execute("SELECT vm_size FROM users WHERE email = ? AND vm_size IS NOT NULL", (words[1],)):
        print(size)
elif len(words) == 2 and words[0] == "servers":
    for (vmid,) in database.execute("SELECT vmid FROM vms JOIN users ON users.id = user_id WHERE email = ?", (words[1],)):
        print(vmid)
elif len(words) == 3 and words[0] == "assign" and words[1].isdecimal():
    vmid, email = int(words[1]), words[2]
    # Only a VM that nobody has, only to a student who may have one more.
    done = database.execute(
        f"INSERT OR IGNORE INTO vms (vmid, user_id) SELECT ?, id FROM users WHERE email = ? AND {WAITING}", (vmid, email)
    ).rowcount
    if not done:
        sys.exit("refused: the VM is taken, or the student is unknown or has enough")
    # A new system, unlike a VM that existed before: the panel waits for the end of cloud-init.
    database.execute(f"UPDATE vms SET setup = {NOW} WHERE vmid = ? AND EXISTS (SELECT 1 FROM users WHERE id = user_id AND os != '')", (vmid,))
    # One more? They choose its system too.
    database.execute(f"UPDATE users SET os = NULL WHERE email = ? AND {WAITING}", (email,))
    detail = json.dumps({"email": email})
    database.execute("INSERT INTO audit_log (vmid, action, detail) VALUES (?, 'vm_creator_assign', ?)", (vmid, detail))
elif len(words) == 2 and words[0] == "reinstalled" and words[1].isdecimal():
    database.execute(f"UPDATE vms SET reinstall = NULL, ostype = NULL, setup = {NOW} WHERE vmid = ?", (int(words[1]),))
    # Its firewall is new too.
    database.execute("UPDATE vm_links SET open = 0 WHERE ? IN (asker, other)", (int(words[1]),))
elif words == ["links"]:
    # The pairs that both owners want, and 1 once the firewall lets them through.
    for row in database.execute("SELECT asker, other, open FROM vm_links WHERE accepted ORDER BY asker, other"):
        print(*row)
elif len(words) == 3 and words[0] == "linked" and words[1].isdecimal() and words[2].isdecimal():
    database.execute("UPDATE vm_links SET open = 1 WHERE accepted AND asker = ? AND other = ?", (int(words[1]), int(words[2])))
else:
    sys.exit("refused: list, offer EMAIL, keys EMAIL, size EMAIL, servers EMAIL, assign VMID EMAIL, reinstalled VMID, links, or linked VMID VMID")
