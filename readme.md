# Tor Private Bridge (obfs4 + WebTunnel + dnstt)

One-command setup for a personal Tor bridge with obfs4, WebTunnel, and dnstt on Ubuntu.

## Prerequisites
- Ubuntu VPS with root access (22.04+ recommended)
- A domain/subdomain pointing to the server's public IP
- Ports 80, 443, 9001, 4443 open in the cloud firewall, plus UDP 53

## DNS Records

You need records for two things: the WebTunnel TLS host, and the dnstt tunnel zone.

Add an A record for the WebTunnel hostname (`bridge` is the example used below):

| Type | Name   | Value             |
|------|--------|-------------------|
| A    | bridge | YOUR_SERVER_IP    |

Proxy: OFF

dnstt needs its **own delegated sub-zone**. Assuming your domain is `bridge.example.com`
and you keep the default tunnel label `t`, add:

| Type | Name                 | Value                        |
|------|----------------------|------------------------------|
| A    | tns.bridge.example.com | YOUR_SERVER_IP             |
| NS   | t.bridge.example.com   | tns.bridge.example.com     |

If the server has IPv6, add the matching `AAAA` for `tns`.

Two rules to respect:
- The `tns` label **must not** sit under the tunnel zone (`t.…`) — everything there is reserved
  for tunnel payloads.
- The tunnel label should be **short** — it occupies space in every DNS message. The script
  prompts for it (default `t`).

You can enter DNS records before or after running the installer; dnstt only resolves once the
delegation is live.

## Install

```bash
curl -O -L https://github.com/Delta-Kronecker/Tor-Private-Bridge/raw/refs/heads/main/tor-setup.sh && sudo bash tor-setup.sh
```

The script prompts for: domain, email, nickname, and the dnstt tunnel zone label.

## What it does
- Installs Tor, obfs4proxy, and builds WebTunnel from source
- Builds `dnstt-server` and `dnstt-client` from upstream (bamsoftware.com); installs a Go
  toolchain first if the system Go is older than 1.21
- Configures Nginx with SSL via Let's Encrypt
- Sets up firewall rules (including UDP 53 → 5300 redirection for dnstt)
- Runs dnstt as a systemd service (`dnstt.service`) restarting automatically
- Outputs the obfs4, WebTunnel, and dnstt bridge lines

## Bridge lines

After setup the script prints three lines ready to use:

- **obfs4** — paste into Tor Browser / Orbot as a custom bridge.
- **WebTunnel** — same, when obfs4 is blocked but HTTPS is not.
- **dnstt** — for networks where only DNS gets through. Two forms are printed: one for
  Orbot/mobile (Custom Bridges) and one for desktop torrc via `ClientTransportPlugin`.

dnstt details:
- The tunnel is only encrypted in `-doh`/`-dot` mode; `udp=` is trivially detectable.
- If `dns.google` is blocked for your users, replace `doh=` with another unblocked resolver.
- On the client side, build `dnstt-client` and copy `server.pub` from the server.
- The server key lives at `/etc/dnstt/server.key` and is **reused** on re-runs — regenerating
  it would invalidate every bridge line you have already shared.
- It is slow by design (roughly 25–35× slower than a direct connection). Treat it as a last
  resort that still works when other transports are filtered.

## Managing dnstt

```bash
systemctl status dnstt          # is it running?
journalctl -u dnstt -n 50       # recent logs
systemctl restart dnstt         # apply a new key or zone
```

To verify the zone resolves once DNS is delegated:

```bash
dig +short NS t.bridge.example.com
dig +short A  tns.bridge.example.com
```
