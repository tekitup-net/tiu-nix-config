"""Reads the "name address" lines of the panel, writes the ones nginx may follow: sites.py DOMAIN PREFIX < list."""
import ipaddress
import re
import sys

domain, prefix = sys.argv[1], ipaddress.ip_network(sys.argv[2])
name = re.compile(r"[a-z0-9][a-z0-9-]{1,28}[a-z0-9]\." + re.escape(domain))
for line in sys.stdin:
    try:
        host, address = line.split()
        address = ipaddress.ip_address(address)
        # Only to the servers of the students: a wrong line must not open a way to our own machines.
        if not name.fullmatch(host) or address not in prefix:
            raise ValueError
    except ValueError:
        print(f"line left out: {line.strip()[:100]!r}", file=sys.stderr)
        continue
    print(f"{host} {address};")
