"""What provision-fr-mlh1 may ask over SSH: who waits for a VM, a new system, a new size or a deletion,
with which SSH keys, which VMs may talk to each other, to wait for the next one who asks, and to say that it is done.

What each column means is written in one place: "how a request travels", in src/db.js of our fork of the panel.
"""

import hashlib
import ipaddress
import json
import os
import sqlite3
import sys
import time

words = os.environ.get("SSH_ORIGINAL_COMMAND", "").split()
database = sqlite3.connect("file:/var/lib/pve-panel/panel.db?mode=rw", uri=True, timeout=20, isolation_level=None)
# An admin who is also in the list of members has servers like the others. An admin who is not is never offered one.
MEMBER = "EXISTS (SELECT 1 FROM students WHERE students.email = lower(users.email))"
WAITING = f"(NOT is_admin OR {MEMBER}) AND NOT deleting AND (SELECT COUNT(*) FROM vms WHERE user_id = users.id) < max_servers"
NOW = "CAST(strftime('%s', 'now') AS INTEGER)"
USERS = f"SELECT email, os FROM users WHERE {WAITING} ORDER BY id"
REINSTALLS = "SELECT email, reinstall, vmid FROM vms JOIN users ON users.id = user_id WHERE reinstall IS NOT NULL"
# What the owners ask for the VMs that exist: "email vmid delete", or "email vmid cores MB GB".
# "email vmid delete account": an admin deletes the whole account, also of somebody who is not in the list of members.
CHANGES = "SELECT email, vmid, CASE WHEN remove AND deleting THEN 'delete account' WHEN remove THEN 'delete' ELSE resize END FROM vms JOIN users ON users.id = user_id WHERE remove OR resize != 'full' ORDER BY vmid"
# The pairs that both owners want, and 1 once the firewall lets them through.
LINKS = "SELECT asker, other, open FROM vm_links WHERE accepted ORDER BY asker, other"
# The VMs that an admin suspended: provision-fr-mlh1 stops them and gives them the tag "seizure".
SUSPENDED = "SELECT vmid FROM vms WHERE suspended ORDER BY vmid"
# The CI runners to make and to delete, "id email asked" or "id email deleting": see src/routes/runners.js of our fork.
RUNNERS = "SELECT runners.id, email, state FROM runners JOIN users ON users.id = user_id WHERE state IN ('asked', 'deleting') ORDER BY runners.id"
# The list of members that the admins keep in the panel: provision-fr-mlh1 makes servers for these people only.
STUDENTS = "SELECT email FROM students ORDER BY email"
# Whose a server or a runner was stays in the audit log, with the address of the person and not their number:
# an abuse report comes after months, the account may be gone by then, and the address of a runner goes to the next one.
SERVER_LINE = "INSERT INTO audit_log (vmid, action, detail) SELECT vmid, 'server_deleted', json_object('email', email) FROM vms LEFT JOIN users ON users.id = user_id WHERE vmid = ? AND remove"
RUNNER_LINE = "INSERT INTO audit_log (vmid, action, detail) SELECT vmid, ?, json_object('email', email, 'address', address) FROM runners JOIN users ON users.id = user_id WHERE runners.id = ? AND state = ? AND address IS NOT NULL"

if words == ["list"]:
    # Fails until the panel has started once with the quotas: before that, "os" can be the system of a VM that exists.
    database.execute("SELECT resize FROM vms LIMIT 1")
    # The system: "-" before the offer, "?" before the choice, "!" once told that they are not in the list.
    for email, system in database.execute(USERS):
        print(email, "-" if system is None else "?" if system in ("", "full") else "!" if system == "refused" else system)
    for row in database.execute(REINSTALLS):
        print(*row)
elif len(words) == 2 and words[0] == "offer":
    database.execute(f"UPDATE users SET os = '' WHERE email = ? AND (os IS NULL OR os = 'refused') AND {WAITING}", (words[1],))
elif len(words) == 2 and words[0] == "refuse":
    # Not in the list of students: the panel tells them, where it would let them wait for a server.
    database.execute(f"UPDATE users SET os = 'refused' WHERE email = ? AND {WAITING}", (words[1],))
elif len(words) == 2 and words[0] == "keys":
    for (keys,) in database.execute("SELECT ssh_keys FROM users WHERE email = ? AND ssh_keys != ''", (words[1],)):
        print(keys)
elif words == ["changes"]:
    for row in database.execute(CHANGES):
        print(*row)
elif len(words) == 2 and words[0] == "resized" and words[1].isdecimal():
    database.execute("UPDATE vms SET resize = NULL WHERE vmid = ?", (int(words[1]),))
elif len(words) == 2 and words[0] == "deleted" and words[1].isdecimal():
    database.execute("PRAGMA foreign_keys = ON")  # with it go the people it is shared with, and its links
    database.execute(SERVER_LINE, (int(words[1]),))
    database.execute("DELETE FROM vms WHERE vmid = ? AND remove", (int(words[1]),))
elif len(words) == 2 and words[0] == "full":
    # No room for the new VM of this person, or for the new size of this VM.
    if words[1].isdecimal():
        database.execute("UPDATE vms SET resize = 'full' WHERE vmid = ? AND resize IS NOT NULL", (int(words[1]),))
    else:
        database.execute(f"UPDATE users SET os = 'full' WHERE email = ? AND os IS NOT NULL AND {WAITING}", (words[1],))
elif len(words) == 2 and words[0] == "size":
    # "cores MB GB", what they chose for their next VM.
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
    # The VMs of one person may talk to each other, until they disconnect them in the panel.
    database.execute(
        "INSERT OR IGNORE INTO vm_links (asker, other, accepted) SELECT ?1, vmid, 1 FROM vms"
        " WHERE vmid != ?1 AND user_id = (SELECT user_id FROM vms WHERE vmid = ?1)", (vmid,)
    )
    # This system is not for the next one.
    database.execute("UPDATE users SET os = NULL WHERE email = ?", (email,))
    detail = json.dumps({"email": email})
    database.execute("INSERT INTO audit_log (vmid, action, detail) VALUES (?, 'vm_creator_assign', ?)", (vmid, detail))
elif len(words) == 2 and words[0] == "reinstalled" and words[1].isdecimal():
    database.execute(f"UPDATE vms SET reinstall = NULL, ostype = NULL, setup = {NOW} WHERE vmid = ?", (int(words[1]),))
    # Its firewall is new too.
    database.execute("UPDATE vm_links SET open = 0 WHERE ? IN (asker, other)", (int(words[1]),))
elif len(words) in (1, 2) and words[0] == "wait":
    # Answers when the state is no longer the one given, after 25 s at most.
    end = time.monotonic() + 25
    while True:
        rows = [database.execute(query).fetchall() for query in (USERS, REINSTALLS, CHANGES, LINKS, SUSPENDED, STUDENTS, RUNNERS)]
        state = hashlib.sha256(repr(rows).encode()).hexdigest()
        if words[1:] != [state] or time.monotonic() > end:
            break
        time.sleep(0.5)
    print(state)
elif words == ["students"]:
    for row in database.execute(STUDENTS):
        print(*row)
elif words == ["runners"]:
    for row in database.execute(RUNNERS):
        print(*row)
elif len(words) == 4 and words[0] == "runner-made" and words[1].isdecimal() and words[2].isdecimal():
    # The VM exists and starts. Its address as the panel writes the one of who asks: it gives the token to this address only.
    address = ipaddress.ip_address(words[3]).compressed
    # Not one that was deleted meanwhile: the next round deletes its VM.
    made = database.execute(
        "UPDATE runners SET vmid = ?, address = ?, state = 'starting', created_at = CURRENT_TIMESTAMP WHERE id = ? AND state = 'asked'",
        (int(words[2]), address, int(words[1])),
    )
    if made.rowcount:
        database.execute(RUNNER_LINE, ("runner_made", int(words[1]), "starting"))
elif len(words) > 2 and words[0] == "runner-failed" and words[1].isdecimal():
    # No VM was made, and the person reads why.
    database.execute("UPDATE runners SET state = 'failed', error = ?, token = NULL WHERE id = ? AND state = 'asked'", (" ".join(words[2:]), int(words[1])))
elif len(words) == 2 and words[0] == "runner-deleted" and words[1].isdecimal():
    database.execute(RUNNER_LINE, ("runner_deleted", int(words[1]), "deleting"))
    database.execute("DELETE FROM runners WHERE id = ? AND state = 'deleting'", (int(words[1]),))
elif words == ["suspended"]:
    for row in database.execute(SUSPENDED):
        print(*row)
elif words == ["links"]:
    for row in database.execute(LINKS):
        print(*row)
elif len(words) == 3 and words[0] == "linked" and words[1].isdecimal() and words[2].isdecimal():
    database.execute("UPDATE vm_links SET open = 1 WHERE accepted AND asker = ? AND other = ?", (int(words[1]), int(words[2])))
else:
    sys.exit("refused: list, students, runners, runner-made ID VMID ADDRESS, runner-failed ID WHY, runner-deleted ID, offer EMAIL, refuse EMAIL, keys EMAIL, size EMAIL, servers EMAIL, assign VMID EMAIL, reinstalled VMID, changes, resized VMID, deleted VMID, full EMAIL|VMID, links, linked VMID VMID, suspended, or wait STATE")
