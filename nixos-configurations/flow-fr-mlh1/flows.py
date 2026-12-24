"""Which VM was it? Searches the connections that OPNsense saw, see README.md."""

import argparse
import datetime
import ipaddress
import os
import re
import subprocess
import zoneinfo

STUDENTS = "(src net 10.40.20.0/24 or src net 2a0c:b641:891:1::/64)"  # before the NAT: the VM itself
# OPNsense sends a long connection in pieces, at the latest after 30 minutes, then nfcapd closes its file after 5.
LATE = datetime.timedelta(minutes=36)
FIELDS = ("tsr", "ter", "pr", "sa", "sp", "da", "dp", "pkt", "byt", "in", "out")


def network(text):
    return str(ipaddress.ip_network(text))


def when(text, zone):
    return datetime.datetime.fromisoformat(text).replace(tzinfo=zone)


def files(directory, start, end):
    """The files that may hold connections of this period. Their names are in UTC."""
    first, last = (f"nfcapd.{t.astimezone(datetime.UTC):%Y%m%d%H%M}" for t in (start - datetime.timedelta(minutes=5), end + LATE))
    return [name for name in sorted(os.listdir(directory)) if re.fullmatch(r"nfcapd\.\d{12}", name) and first <= name <= last]


def read(directory, names, *options):
    command = ["nfdump", "-R", f"{directory}/{names[0]}:{names[-1]}", "-q", "-N", *options]
    result = subprocess.run(command, capture_output=True, text=True)
    if result.returncode:
        raise SystemExit(f"nfdump: {result.stderr.strip()}")
    for line in result.stdout.splitlines():
        if line.count("|") == len(FIELDS) - 1:
            yield dict(zip(FIELDS, (field.strip() for field in line.split("|"))))


def search(directory, start, end, wanted):
    """One line for each connection of a VM. IPv6 is seen twice, on the VLAN and on the WAN: only the biggest is kept."""
    names, found = files(directory, start, end), {}
    for flow in read(directory, names, "-6", "-o", "fmt:" + "|".join(f"%{f}" for f in FIELDS), " and ".join([STUDENTS, *wanted])) if names else ():
        first, last = float(flow["tsr"]), float(flow["ter"])
        if first <= end.timestamp() and last >= start.timestamp():
            key = (int(first), *(flow[f] for f in ("pr", "sa", "sp", "da", "dp")))
            found[key] = max(found.get(key, 0), int(flow["pkt"]))
    return sorted(found.items())


def top(directory, start, end, order):
    """What each VM sent. The WAN counts the IPv6 again: for each VM, only the busiest interface is kept."""
    names, found = files(directory, start, end), {}
    form = "fmt:" + "|".join(f"%{f}" if f in ("sa", "in", "pkt", "byt") else "%fl" for f in FIELDS)
    for flow in read(directory, names, "-6", "-A", "srcip,inif", "-o", form, STUDENTS) if names else ():
        line = [int(flow["byt"]), int(flow["tsr"]), int(flow["pkt"])]  # tsr: here, the number of connections
        found[flow["sa"]] = max(found.get(flow["sa"], [0, 0, 0]), line)
    return sorted(found.items(), key=lambda item: item[1][1 if order == "connexions" else 0], reverse=True)


def parse(arguments=None):
    parser = argparse.ArgumentParser(prog="flows", description="Quelle VM a fait ça ? Les 5 dernières minutes ne sont pas encore visibles.")
    parser.add_argument("--time", metavar='"2027-01-03 14:32"', help="heure de la plainte, en heure de Paris")
    parser.add_argument("--utc", action="store_true", help="l'heure est en UTC, et l'affichage aussi")
    parser.add_argument("--margin", type=int, default=10, metavar="MINUTES", help="minutes avant et après cette heure (10)")
    parser.add_argument("--since", metavar="24h", help="à la place de --time : les dernières 24h, 7d...")
    parser.add_argument("--ip", type=network, help="adresse ou réseau contacté par la VM")
    parser.add_argument("--vm", type=network, nargs="+", help="adresses de la VM (10.40.20.x et son IPv6)")
    parser.add_argument("--port", type=int, help="port de la VM ou de la destination")
    parser.add_argument("--all", action="store_true", help="toutes les lignes, pas seulement les 200 premières")
    parser.add_argument("--top", nargs="?", const="volume", choices=("volume", "connexions"), help="les VM les plus actives")
    parser.add_argument("--directory", default="/var/lib/flows", help=argparse.SUPPRESS)
    args = parser.parse_args(arguments)
    args.zone = datetime.UTC if args.utc else zoneinfo.ZoneInfo("Europe/Paris")
    if bool(args.time) == bool(args.since):
        parser.error("il faut --time ou --since")
    try:
        if args.time:
            middle, margin = when(args.time, args.zone), datetime.timedelta(minutes=args.margin)
            args.start, args.end = middle - margin, middle + margin
        else:
            number, unit = re.fullmatch(r"(\d+)([hd])", args.since).groups()
            args.end = datetime.datetime.now(args.zone)
            args.start = args.end - datetime.timedelta(**{{"h": "hours", "d": "days"}[unit]: int(number)})
    except (ValueError, AttributeError):
        parser.error('écris --time "2027-01-03 14:32", ou --since 24h, ou --since 7d')
    return args


def main():
    args = parse()
    if args.top:
        print(f"{'VM':40} {'ENVOYÉ (Mo)':>12} {'CONNEXIONS':>11} {'PAQUETS':>12}")
        for vm, (size, count, packets) in top(args.directory, args.start, args.end, args.top)[:20]:
            print(f"{vm:40} {size / 1e6:12.1f} {count:11} {packets:12}")
        return
    wanted = [f"dst net {args.ip}"] if args.ip else []
    wanted += ["(" + " or ".join(f"src net {vm}" for vm in args.vm) + ")"] if args.vm else []
    wanted += [f"port {args.port}"] if args.port else []
    found = search(args.directory, args.start, args.end, wanted)
    print(f"{args.start:%d/%m/%Y %H:%M} - {args.end:%d/%m/%Y %H:%M} ({args.start:%Z})\n")
    print(f"{'HEURE':14}  {'VM':28} {'PORT':>5}    {'DESTINATION':39} {'PORT':>5} {'PAQUETS':>10}")
    for (first, _, source, sport, dest, dport), packets in found if args.all else found[:200]:
        print(f"{datetime.datetime.fromtimestamp(first, args.zone):%d/%m %H:%M:%S}  {source:28} {sport:>5} -> {dest:39} {dport:>5} {packets:10}")
    print(f"\n{len(found)} connexions, vers {len({key[4] for key, _ in found})} adresses.", "" if args.all or len(found) <= 200 else "Seules les 200 premières sont affichées : ajoute --all.")


if __name__ == "__main__":
    main()
