# gateway-fr-mlh1

The gateway of the student websites. A server of a student only has a public IPv6 address. In the panel
("Websites") its owner gives it a name: `NAME.app.tekitup.fr` leads here over IPv4 and IPv6 (`*.app.tekitup.fr`, at
Cloudflare, "DNS only"), and nginx sends ports 80 and 443 on to the IPv6 address of the server.

- Port 80: by the name asked. The server gets the address of the visitor in `X-Forwarded-For`.
- Port 443: by the name in the first packet of TLS, and the connection goes on as it is. The certificate is on the
  server of the student, who asks Let's Encrypt for it as on any server. The server sees our address, not the visitor's.
- Every minute `gateway-sites` asks the panel which name goes where (`/api/gateway/sites`, which only answers this
  machine). A line that is not a name of ours to a server of a student (`2a0c:b641:891:1::/64`) is left out. When
  the panel does not answer, the names stay as they are.

    systemctl start gateway-sites; cat /run/gateway/sites.map    # ask now; the names that nginx follows
    journalctl -u gateway-sites                                  # the lines left out

Whose name it is: "Websites" of the person in the panel, or the audit log ("Gave a server a website name").
Nothing is kept here about the visitors of port 443.
