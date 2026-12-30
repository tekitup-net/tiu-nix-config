# gateway-fr-mlh1

The gateway of the students. A server of a student only has a public IPv6 address; here it gets a way in for
visitors with IPv4 too. Two services of the panel use it. nginx does both, but for the UDP ports.

- **Websites**: the owner gives a name to a server. `NAME.app.tekitup.fr` leads here (`*.app.tekitup.fr`, at
  Cloudflare, "DNS only"). Port 80 goes on by the name asked, with the address of the visitor in
  `X-Forwarded-For`. Port 443 goes on by the name in the first packet of TLS, as it is: the certificate is on the
  server of the student, who asks Let's Encrypt for it as on any server, and the server sees our address.
- **Ports**: the owner gets a port from 20000 to 20999 of `191.96.88.70` for a port of a server, over TCP, UDP or
  both. The connection goes on as it is. The server sees our address, not the visitor's. A UDP port is one
  `gateway-udp@PORT` (socat), not nginx: a reload of nginx cuts every UDP conversation, and the list changes
  whenever anybody adds a name or a port. At most 128 visitors at once on a UDP port.

Every 15 seconds `gateway-lists` asks the panel which name and which port go where (`/api/gateway/sites` and
`/api/gateway/ports`, which only answer this machine). A line that does not lead to a server of a student
(`2a0c:b641:891:1::/64`) is left out. When the panel does not answer, everything stays as it is.

    systemctl start gateway-lists; cat /run/gateway/sites.map /run/gateway/ports.conf   # ask now; what nginx follows
    grep . /run/gateway/udp/*; systemctl list-units 'gateway-udp@*'                     # the UDP ports, and their socat
    journalctl -u gateway-lists                                                         # the lines left out

Whose name or port it is: the Gateway tab of the admin pages of the panel. Whose it was on a given day: its
audit log ("Gave a server a website name", "Took a public port for a server"). Nothing is kept here about the visitors.

Let's Encrypt gives 50 new certificates a week for the whole of `tekitup.fr`, one more every 202 minutes, and
renewals do not count: a student who is refused tries again the next day. The Public Suffix List would make each
name count alone, but it refuses requests made for this limit, and projects with fewer than thousands of users.
