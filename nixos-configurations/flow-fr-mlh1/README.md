# flow-fr-mlh1

Keeps the connections of the student VMs for one year, to find the VM behind an abuse report. Most of them
share one public IPv4, 191.96.88.119 (191.96.88.65 until 27 December 2026, 19:25 UTC), so the address of the report is not enough. OPNsense sends its NetFlow v9 here ("Reporting",
"NetFlow", "Destinations": `10.30.70.216:2055`), and `nfcapd` writes one file every 5 minutes in `/var/lib/flows`:
time, addresses, ports, size. Never the content.

These files say what people do. Look only for an abuse report or a problem of the network, and never keep a copy.

    sudo flows --time "2027-01-03 14:32" --ip 203.0.113.50     # who contacted this address, 10 minutes around
    sudo flows --time "2027-01-03 13:32" --utc --ip ...        # most reports are in UTC
    sudo flows --since 24h --vm 10.40.20.17 2a0c:...           # what a VM did
    sudo flows --since 24h --top                               # who sends the most
    sudo flows --since 24h --top connexions                    # who opens the most: a hacked VM that scans

The last 5 minutes are not visible yet, and a long connection comes after 30 minutes at the latest.

From the address to the person, on a Proxmox server. The name of the file is the number of the VM:

    grep -lwF "10.40.20.17" /etc/pve/firewall/*.fw

It keeps one year or 40 GB: the oldest go first, so look at `du -sh /var/lib/flows` when the traffic grows. Nothing warns when it receives nothing: `ls -t /var/lib/flows | head`.
