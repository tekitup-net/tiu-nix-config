"""Refuse a geofeed (RFC 8805) with a malformed line or a prefix that is not ours."""

import ipaddress
import re
import sys

OURS = [ipaddress.ip_network(net) for net in ("191.96.88.0/24", "2a0c:b641:890::/44")]


def check(text):
    seen = set()
    for number, line in enumerate(text.splitlines(), 1):
        if not line or line.startswith("#"):
            continue
        try:
            prefix, country, region, city, postcode = line.split(",")
            net = ipaddress.ip_network(prefix)
            assert any(net.version == our.version and net.subnet_of(our) for our in OURS), "not our prefix"
            assert net not in seen, "prefix listed twice"
            assert re.fullmatch("[A-Z]{2}", country), "bad country"
            assert re.fullmatch(f"({country}-[A-Z0-9]{{1,3}})?", region), "bad region"
            assert city == city.strip() and not postcode, "bad city, or a postcode (deprecated)"
        except (ValueError, AssertionError) as error:
            sys.exit(f"geofeed.txt, line {number}: {error}: {line}")
        seen.add(net)
    if not seen:
        sys.exit("geofeed.txt is empty")


if __name__ == "__main__":
    good = "191.96.88.0/24,FR,FR-GES,Mulhouse,\n"
    for bad in ("", good * 2, "191.96.88.1/24,FR,,,", "8.8.8.0/24,FR,,,", "191.96.88.0/24,fr,,,", "191.96.88.0/24,FR,DE-BE,,", "191.96.88.0/24,FR"):
        try:
            check(bad)
        except SystemExit:
            continue
        raise AssertionError(f"accepted: {bad!r}")
    check("# comment\n" + good)
    with open(sys.argv[1], encoding="utf-8") as file:
        check(file.read())
