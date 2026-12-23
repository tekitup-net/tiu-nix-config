"""Draw the traffic of each backbone link, from the routers' interface counters."""

import http.client
import math
import os
import re
import sys
import time
from concurrent.futures import ThreadPoolExecutor

INTERVAL = 60
ROUTERS = {
    "fr-par1": "191.96.88.3",
    "de-dus1": "191.96.88.1",
    "fr-mlh1": "191.96.88.2",
    "fr-mrs1": "191.96.88.4",
    "router-fr-mlh1": "191.96.88.64",
}

ROUTER, TRANSIT, EXCHANGE, NETWORK = "#00a0ff", "#000", "#00a651", "#ff7000"  # border colours

# Layer 3: the tunnels between the routers, and what enters and leaves the AS.
# name: (x, y, width, height, second line, border)
LAYER3_BOXES = {
    "Webconex": (30, 317, 150, 36, "", TRANSIT),
    "fr-par1": (430, 220, 130, 230, "Paris", ROUTER),
    "de-dus1": (1040, 220, 130, 230, "Düsseldorf", ROUTER),
    "BGP peers Mulhouse": (270, 27, 150, 36, "", NETWORK),
    "fr-mlh1": (710, 10, 180, 70, "Mulhouse", ROUTER),
    "router-fr-mlh1": (1080, 10, 150, 70, "Mulhouse edge", ROUTER),
    "TekitUp network": (1420, 27, 150, 36, "", NETWORK),
    "fr-mrs1": (710, 590, 180, 70, "Marseille", ROUTER),
    "BGP peer Marseille": (1080, 607, 150, 36, "", NETWORK),
    "Servperso": (1420, 231, 150, 36, "", TRANSIT),
    "LocIX Düsseldorf": (1420, 287, 150, 36, "", EXCHANGE),
    "ixFabric": (1420, 343, 150, 36, "", EXCHANGE),
    "Route64 (backup)": (1420, 399, 150, 36, "", TRANSIT),
}

# Between two routers: (A, B, note, capacity in Mbit/s, interfaces on A, interfaces on B, A end, B end).
# The note is written on the left of the link, going from A to B.
# The GRE tunnels are capped at 700M by the traffic shaping of the routers.
BACKBONE = [
    ("fr-par1", "de-dus1", "GRE over IPv6", 700, ["gre_de_dus1"], ["gre_fr_par1"], (560, 335), (1040, 335)),
    ("fr-par1", "fr-mlh1", "GRE over IPv4", 700, ["gre_fr_mlh1_v4"], ["gre_fr_par1_v4"], (455, 220), (725, 80)),
    ("fr-mlh1", "fr-par1", "GRE over IPv6 (backup)", 700, ["gre_fr_par1"], ["gre_fr_mlh1"], (805, 80), (535, 220)),
    ("fr-mlh1", "de-dus1", "GRE over IPv6", 700, ["gre_de_dus1"], ["gre_fr_mlh1"], (865, 80), (1125, 220)),
    ("fr-mrs1", "fr-par1", "WireGuard", 1000, ["wg_fr_par1"], ["wg_fr_mrs1"], (755, 590), (495, 450)),
    ("de-dus1", "fr-mrs1", "WireGuard", 1000, ["wg_fr_mrs1"], ["wg_de_dus1"], (1105, 450), (845, 590)),
    ("fr-mlh1", "router-fr-mlh1", "", 10000, ["peer_tekitup"], ["peer_fr_mlh1"], (890, 45), (1080, 45)),
]

# To a neighbour: (router, neighbour, note, capacity, interfaces, tunnels they carry, router end, neighbour end).
# Those tunnels are drawn as links of their own, so they are taken off this one.
# BGP peers in Mulhouse and our own VMs are only shown as a sum: this page is public.
EDGE = [
    ("fr-par1", "Webconex", "", 1000, ["ens18"], ["ip6tnl_de_dus1", "ip6tnl_fr_mlh1", "gre_fr_mlh1_v4", "wg_fr_mrs1"], (430, 335), (180, 335)),
    ("de-dus1", "Servperso", "", 1000, ["ens21"], ["ip6tnl_fr_par1", "ip6tnl_fr_mlh1", "gre_route64", "gretap_ixfabric", "wg_fr_mrs1"], (1170, 249), (1420, 249)),
    ("de-dus1", "LocIX Düsseldorf", "", 1000, ["ens20"], [], (1170, 305), (1420, 305)),
    ("de-dus1", "ixFabric", "GRE", 1000, ["gretap_ixfabric"], [], (1170, 361), (1420, 361)),
    ("de-dus1", "Route64 (backup)", "GRE", 200, ["gre_route64"], [], (1170, 417), (1420, 417)),
    ("fr-mlh1", "BGP peers Mulhouse", "", 10000, ["peer_bentgnu", "peer_chrydel", "peer_vmbr0"], [], (710, 45), (420, 45)),
    ("router-fr-mlh1", "TekitUp network", "", 10000, ["opnsense_wan", "vm_191_67", "vm_191_68", "vm_191_69", "vm_191_126"], [], (1230, 45), (1420, 45)),
    ("fr-mrs1", "BGP peer Marseille", "", 1000, ["peer_mrssite"], [], (890, 625), (1080, 625)),
]

# Layer 2: the ports themselves, with all they carry, tunnels included.
LAYER2_BOXES = {
    "Webconex": (30, 37, 150, 36, "", TRANSIT),
    "fr-par1": (430, 10, 130, 90, "Paris", ROUTER),
    "de-dus1": (1040, 10, 130, 90, "Düsseldorf", ROUTER),
    "Servperso": (1420, 10, 150, 36, "", TRANSIT),
    "LocIX Düsseldorf": (1420, 64, 150, 36, "", EXCHANGE),
    "FTTH Mulhouse": (30, 162, 150, 36, "", TRANSIT),
    "fr-mlh1": (430, 135, 130, 90, "Mulhouse", ROUTER),
    "VLAN bridge": (750, 135, 100, 90, "Mulhouse", NETWORK),
    "router-fr-mlh1": (1040, 135, 130, 90, "Mulhouse edge", ROUTER),
    "Site uplink": (30, 287, 150, 36, "", TRANSIT),
    "fr-mrs1": (430, 260, 130, 90, "Marseille", ROUTER),
}
PORTS = [
    ("fr-par1", "Webconex", "ens18", 1000, ["ens18"], [], (430, 55), (180, 55)),
    ("de-dus1", "Servperso", "ens21", 1000, ["ens21"], [], (1170, 28), (1420, 28)),
    ("de-dus1", "LocIX Düsseldorf", "ens20", 1000, ["ens20"], [], (1170, 82), (1420, 82)),
    ("fr-mlh1", "FTTH Mulhouse", "ens19", 850, ["ens19"], [], (430, 180), (180, 180)),
    ("fr-mlh1", "VLAN bridge", "ens20", 10000, ["ens20"], [], (560, 180), (750, 180)),
    ("router-fr-mlh1", "VLAN bridge", "ens19", 10000, ["ens19"], [], (1040, 180), (850, 180)),
    ("fr-mrs1", "Site uplink", "eth0", 1000, ["eth0"], [], (430, 305), (180, 305)),
]

# Bytes that each packet has on the wire on top of what the tunnel interface counts.
OVERHEAD = {"ip6tnl": 54, "gre": 38, "gretap": 38, "wg": 42}

SCALE = [
    (1, "#ffffff", "0-1%"),
    (10, "#8c00ff", "1-10%"),
    (25, "#2020ff", "10-25%"),
    (40, "#00c0ff", "25-40%"),
    (55, "#00f000", "40-55%"),
    (70, "#f0f000", "55-70%"),
    (85, "#ffc000", "70-85%"),
    (math.inf, "#ff0000", "85-100%"),
]
GREY = "#808080"

COUNTER = re.compile(r'^node_network_(receive|transmit)_(bytes|packets)_total\{device="([^"]+)"\} (\S+)$', re.M)


def parse(text):
    return {(device, way, unit): float(value) for way, unit, device, value in COUNTER.findall(text)}


def get(address, port, path):
    """The text a router answers, or None."""
    connection = http.client.HTTPConnection(address, port, timeout=5)
    try:
        connection.request("GET", path)
        response = connection.getresponse()
        if response.status != 200:
            raise OSError(f"HTTP {response.status}")
        return response.read().decode()
    except (OSError, http.client.HTTPException) as error:
        print(f"{address}: {error}", file=sys.stderr)
        return None
    finally:
        connection.close()


def fetch(address):
    """The time and counters of a router, or None if it does not answer."""
    text = get(address, 9100, "/metrics")
    return text and (time.monotonic(), parse(text))


def rate(before, after, interface, way, carried=()):
    """Bits per second, 0 if the interface is silent or gone, None if the router is unknown."""
    if not before or not after:
        return None

    def delta(name, unit):
        new = after[1].get((name, way, unit), 0)
        old = before[1].get((name, way, unit), new)
        return new - old if new >= old else new  # smaller: the counter restarted

    count = delta(interface, "bytes")
    if count:
        for name in carried:
            count -= delta(name, "bytes") + OVERHEAD[name.split("_")[0]] * delta(name, "packets")
        count = max(count, 1)  # not silent, even if the estimate says nothing is left
    return count * 8 / (after[0] - before[0])


def total(before, after, interfaces, way, carried=()):
    rates = [rate(before, after, name, way, carried) for name in interfaces]
    return None if None in rates else sum(rates)


def between_routers(before, after, table):
    """(A, B, note, capacity, A to B, B to A, A end, B end), rates in bits per second."""
    for a, b, note, capacity, on_a, on_b, *ends in table:
        # Counted where it arrives: a cut tunnel still counts what it sends.
        yield (a, b, note, capacity, total(before[b], after[b], on_b, "receive"), total(before[a], after[a], on_a, "receive"), *ends)


def to_neighbours(before, after, table):
    """The same, for links where only the router's end is known."""
    for router, name, note, capacity, interfaces, carried, *ends in table:
        back = total(before[router], after[router], interfaces, "receive", carried)
        out = total(before[router], after[router], interfaces, "transmit", carried)
        yield (router, name, note, capacity, out if back else back, back, *ends)


def human(bits):
    if bits is None:
        return "n/a"
    if bits == 0:
        return "down"
    for unit in ("", "K", "M"):
        if bits < 999.5:
            break
        bits /= 1000
    else:
        unit = "G"
    return f"{bits:.3g}{unit}"


def label(x, y, text, size=12):
    width = len(text) * size * 0.62 + 8
    return (
        f'<rect x="{x - width / 2:.1f}" y="{y - size * 0.7:.1f}" width="{width:.1f}" height="{size * 1.4:.1f}" fill="#fff" stroke="#000"/>'
        f'<text x="{x:.1f}" y="{y:.1f}" font-size="{size}">{text}</text>'
    )


def arrow(start, end, bits, capacity, title):
    """Half a link: from its router to the middle, where it meets the other half."""
    (x1, y1), (x2, y2) = start, end
    x2, y2 = (x1 + x2) / 2, (y1 + y2) / 2
    length = math.dist((x1, y1), (x2, y2))
    ux, uy = (x2 - x1) / length, (y2 - y1) / length
    points = [(0, -6), (length - 11, -6), (length - 1, 0), (length - 11, 6), (0, 6)]
    shape = " ".join(f"{x1 + along * ux - side * uy:.1f},{y1 + along * uy + side * ux:.1f}" for along, side in points)
    percent = 100 * (bits or 0) / (capacity * 1e6)
    colour = next(c for limit, c, _ in SCALE if percent < limit) if bits else GREY
    detail = f"{title}: {human(bits)}" + (f"bit/s, {percent:.1f}% of {human(capacity * 1e6)}bit/s" if bits else "")
    return (
        f'<g><title>{detail}</title><polygon points="{shape}" fill="{colour}" stroke="#000"/>'
        + label(x1 + ux * length * 0.6, y1 + uy * length * 0.6, human(bits))
        + "</g>"
    )


def draw(boxes, links, height, title):
    svg = []
    for a, b, note, capacity, forth, back, start, end in links:
        svg.append(arrow(start, end, forth, capacity, f"{a} to {b}"))
        svg.append(arrow(end, start, back, capacity, f"{b} to {a}"))
        length = math.dist(start, end)
        # Beside the middle, far enough for the text to clear the arrows.
        nx, ny = (end[1] - start[1]) / length, (start[0] - end[0]) / length
        gap = 10 + abs(nx) * len(note) * 3.4 + abs(ny) * 6
        svg.append(f'<text x="{(start[0] + end[0]) / 2 + nx * gap:.1f}" y="{(start[1] + end[1]) / 2 + ny * gap:.1f}" font-size="11">{note}</text>')
        for (x, y), (to_x, to_y) in ((start, end), (end, start)):
            svg.append(label(x + (to_x - x) * 18 / length, y + (to_y - y) * 18 / length, human(capacity * 1e6), 11))
    for name, (x, y, width, high, place, border) in boxes.items():
        middle, centre = y + high / 2, x + width / 2
        svg.append(f'<rect x="{x}" y="{y}" width="{width}" height="{high}" fill="#fff" stroke="{border}" stroke-width="2"/>')
        svg.append(label(centre, middle - (11 if place else 0), name))
        if place:
            svg.append(f'<text x="{centre}" y="{middle + 12}" font-size="12">{place}</text>')
    return f'<h2>{title}</h2><svg viewBox="0 0 1600 {height}" role="group" aria-label="{title}">{"".join(svg)}</svg>'


def page(before, after, now):
    links = [*between_routers(before, after, BACKBONE), *to_neighbours(before, after, EDGE)]
    layer3 = draw(LAYER3_BOXES, links, 675, "Layer 3 - backbone and transit")
    layer2 = draw(LAYER2_BOXES, to_neighbours(before, after, PORTS), 365, "Layer 2 - ports, tunnels included")
    legend = "".join(f'<li><i style="background:{colour}"></i>{text}' for _, colour, text in SCALE)
    stamp = time.strftime("%Y-%m-%d %H:%M UTC", time.gmtime(now))
    return f"""<!DOCTYPE html>
<html lang="en">
<meta charset="utf-8">
<meta name="viewport" content="width=device-width">
<meta http-equiv="refresh" content="{INTERVAL}">
<title>AS208674 weathermap</title>
<style>
body {{ margin: 0 auto; padding: 16px; max-width: 1600px; background: #fff; color: #000; font-family: "DejaVu Sans", sans-serif; text-align: center; }}
h1 {{ margin: 8px; }}
h2 {{ margin: 32px 0 16px; font-weight: 500; }}
svg {{ display: block; width: 100%; min-width: 1000px; }}
text {{ font-family: "DejaVu Sans Mono", monospace; text-anchor: middle; dominant-baseline: central; fill: #000; }}
ul {{ display: inline-flex; flex-wrap: wrap; gap: 4px 16px; margin: 24px 0 0; padding: 8px 16px; border: 1px solid #000; list-style: none; font: 13px "DejaVu Sans Mono", monospace; }}
i {{ display: inline-block; width: 28px; height: 14px; margin-right: 6px; border: 1px solid #000; vertical-align: middle; }}
</style>
<h1>AS208674 weathermap</h1>
<div>Average traffic over the last minute, in bit/s. Updated {stamp}</div>
{layer3}
{layer2}
<ul><li><b>Traffic load</b>{legend}<li><i style="background:{GREY}"></i>down or n/a</ul>
</html>
"""


def self_test():
    text = 'node_network_receive_bytes_total{device="ens18"} 2e+06\nnode_network_receive_packets_total{device="ens18"} 5\n'
    assert parse(text) == {("ens18", "receive", "bytes"): 2e6, ("ens18", "receive", "packets"): 5}
    old = (0, {("ens18", "receive", "bytes"): 100, ("gre_x", "receive", "bytes"): 0, ("gre_x", "receive", "packets"): 0})
    new = (10, {("ens18", "receive", "bytes"): 10100, ("gre_x", "receive", "bytes"): 2000, ("gre_x", "receive", "packets"): 100})
    assert rate(old, new, "ens18", "receive") == 8000
    assert rate(old, new, "ens18", "receive", ["gre_x"]) == (10000 - 2000 - 3800) * 0.8
    assert rate(new, (20, old[1]), "ens18", "receive") == 80  # restarted
    assert rate(old, new, "gone", "receive") == 0
    assert rate(None, new, "ens18", "receive") is None
    assert total(old, new, ["ens18", "gre_x"], "receive") == 9600
    assert [human(b) for b in (None, 0, 46.2, 467e3, 999.9e3, 13.7e6, 1e9, 1e10)] == ["n/a", "down", "46.2", "467K", "1M", "13.7M", "1G", "10G"]


def main(directory):
    before = None
    with ThreadPoolExecutor(len(ROUTERS)) as pool:
        while True:
            after = dict(zip(ROUTERS, pool.map(fetch, ROUTERS.values())))
            if before:
                path = os.path.join(directory, "index.html")
                with open(path + ".new", "w", encoding="utf-8") as file:
                    file.write(page(before, after, time.time()))
                os.replace(path + ".new", path)
            time.sleep(INTERVAL if before else 10)
            before = after


if __name__ == "__main__":
    self_test() if sys.argv[1] == "--self-test" else main(sys.argv[1])
