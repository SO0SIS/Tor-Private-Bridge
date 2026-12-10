cat > /tmp/final-bridge.sh << 'EOF'
#!/usr/bin/env bash
set -uo pipefail
die() { echo -e "\n[ERROR] $*" >&2; exit 1; }
log() { echo -e "[INFO] $*"; }
[[ "$EUID" -ne 0 ]] && die "Run as root."

# dnstt requires Go >= 1.21; the apt package on Ubuntu 22.04 is 1.18 and fails.
# Install an official toolchain when the system one is missing or too old.
ensure_go() {
    local need_major=1 need_minor=21 v major minor
    if command -v go >/dev/null 2>&1; then
        v=$(go version | awk '{print $3}' | sed 's/^go//')
        major=${v%%.*}; minor=$(echo "$v" | cut -d. -f2)
        if [[ "$major" -gt "$need_major" ]] || { [[ "$major" -eq "$need_major" ]] && [[ "$minor" -ge "$need_minor" ]]; }; then
            log "Go $v is sufficient."
            return 0
        fi
        log "Go $v is too old (need >= ${need_major}.${need_minor}); installing a newer toolchain..."
    else
        log "Go not found; installing..."
    fi
    local gover arch url ok=0
    gover=$(curl -fsSL --max-time 20 "https://go.dev/VERSION?m=text" 2>/dev/null | head -n1)
    # Fall back to a known-good pinned release if the version endpoint is blocked/garbled.
    [[ "$gover" =~ ^go[0-9]+\.[0-9]+ ]] || gover="go1.22.12"
    case "$(uname -m)" in
        x86_64|amd64) arch=amd64 ;;
        aarch64|arm64) arch=arm64 ;;
        *) die "Unsupported CPU architecture: $(uname -m)" ;;
    esac
    log "Downloading Go toolchain (linux-$arch), version $gover..."
    # Try several sources: go.dev redirects to dl.google.com; some networks
    # block one or the other, so fall through the list before giving up.
    for url in \
        "https://dl.google.com/go/${gover}.linux-${arch}.tar.gz" \
        "https://go.dev/dl/${gover}.linux-${arch}.tar.gz" \
        "https://golang.google.cn/dl/${gover}.linux-${arch}.tar.gz" \
        "https://mirrors.aliyun.com/golang/${gover}.linux-${arch}.tar.gz" \
        "https://mirrors.ustc.edu.cn/golang/${gover}.linux-${arch}.tar.gz" ; do
        log "  trying $url"
        if curl -fsSL --max-time 300 "$url" -o /tmp/go.tgz; then ok=1; break; fi
    done
    [[ "$ok" -eq 1 ]] || die "Go download failed from all mirrors. Install Go >= ${need_major}.${need_minor} manually and re-run."
    rm -rf /usr/local/go
    tar -C /usr/local -xzf /tmp/go.tgz || die "Go extraction failed."
    rm -f /tmp/go.tgz
    ln -sf /usr/local/go/bin/go /usr/local/bin/go
    ln -sf /usr/local/go/bin/gofmt /usr/local/bin/gofmt
    export PATH="/usr/local/go/bin:$PATH"
    command -v go >/dev/null 2>&1 || die "Go install did not produce a usable 'go' binary."
    log "Installed $(go version)."
}

read -rp "Domain: " DOMAIN
[[ -z "$DOMAIN" ]] && die "Domain required."
read -rp "Email: " EMAIL
[[ -z "$EMAIL" ]] && die "Email required."
read -rp "Nickname (default TorBridge): " NICKNAME
NICKNAME="${NICKNAME:-TorBridge}"

# dnstt needs its own delegated sub-zone inside $DOMAIN (see DNS output at the end).
read -rp "dnstt tunnel zone label (default t): " ZONELABEL
ZONELABEL="${ZONELABEL:-t}"
[[ "$ZONELABEL" =~ ^[a-z0-9]([a-z0-9-]*[a-z0-9])?$ ]] || die "Zone label must be a lowercase DNS label."
[[ "$ZONELABEL" == "tns" ]] && die "Zone label cannot be 'tns' (reserved for the nameserver host)."
[[ ${#ZONELABEL} -gt 20 ]] && die "Zone label too long; dnstt zone labels should be short."

DNSZONE="$ZONELABEL.$DOMAIN"
NSHOST="tns.$DOMAIN"

log "Installing packages..."
apt-get update -qq && apt-get install -y -qq curl git nginx certbot python3-certbot-nginx ufw iptables iproute2 ca-certificates >/dev/null 2>&1

ensure_go

log "Firewall..."
ufw allow 22/tcp; ufw allow 80/tcp; ufw allow 443/tcp; ufw allow 9001/tcp; ufw allow 4443/tcp; ufw allow 53/udp; ufw allow 5300/udp
ufw --force enable >/dev/null 2>&1

log "Tor repo..."
wget -qO- https://deb.torproject.org/torproject.org/A3C4F0F979CAA22CDBA8F512EE8CBC9E886DDD89.asc | gpg --dearmor > /usr/share/keyrings/tor-archive-keyring.gpg
echo "deb [signed-by=/usr/share/keyrings/tor-archive-keyring.gpg] https://deb.torproject.org/torproject.org $(lsb_release -cs) main" > /etc/apt/sources.list.d/tor.list
apt-get update -qq && apt-get install -y -qq tor obfs4proxy >/dev/null 2>&1

log "Configuring Go module proxy..."
# The default proxy.golang.org can be unreachable (403) from some networks.
# Probe candidates and keep a fallback list; 'direct' is the last resort.
# GOSUMDB=off is safe here: both repos commit a go.sum, so hashes are still
# verified against the checked-in file.
setup_goproxy() {
    local cands=(https://goproxy.io https://proxy.golang.org https://goproxy.cn
                 https://mirrors.aliyun.com/goproxy/ https://goproxy.org)
    local chosen="" p
    for p in "${cands[@]}"; do
        if curl -fsS --max-time 12 -o /dev/null "$p/github.com/flynn/noise/@v/list"; then
            chosen="$p"; break
        fi
    done
    if [[ -n "$chosen" ]]; then
        export GOPROXY="${chosen},https://goproxy.io,https://goproxy.cn,https://proxy.golang.org,direct"
        log "Using Go module proxy: $chosen"
    else
        export GOPROXY="https://goproxy.io,https://goproxy.cn,https://proxy.golang.org,direct"
        log "No proxy responded to probe; using fallback list."
    fi
    export GOSUMDB=off
    export GOFLAGS=-mod=mod
}
setup_goproxy

log "Building WebTunnel..."
TMPDIR=$(mktemp -d)
cd "$TMPDIR"
git clone -q https://gitlab.torproject.org/tpo/anti-censorship/pluggable-transports/webtunnel.git
cd webtunnel/main/server
go build -o webtunnel-server .
# Install atomically: on a re-run tor is already executing the old binary, so
# writing to that path directly fails with "Text file busy". Move the new binary
# into place instead, which works whether or not the old one is running.
install -m 0755 webtunnel-server /usr/local/bin/webtunnel-server.new \
    && mv -f /usr/local/bin/webtunnel-server.new /usr/local/bin/webtunnel-server
cd / && rm -rf "$TMPDIR"

log "Building dnstt (server + client)..."
# Full clone required: bamsoftware's git host is dumb-HTTP and rejects --depth 1.
if [[ -d /opt/dnstt/.git ]]; then
    git -C /opt/dnstt pull -q || log "dnstt source update failed; building existing checkout."
else
    rm -rf /opt/dnstt
    git clone -q https://www.bamsoftware.com/git/dnstt.git /opt/dnstt || die "dnstt clone failed."
fi
# Build to a temp name then move into place: on re-runs dnstt.service is
# already executing the old binary and a direct overwrite fails (text file busy).
( cd /opt/dnstt/dnstt-server && go build -o /usr/local/bin/dnstt-server.new . ) || die "dnstt-server build failed."
( cd /opt/dnstt/dnstt-client && go build -o /usr/local/bin/dnstt-client.new . ) || die "dnstt-client build failed."
# Stop the service so the old binary is not held open while we swap it.
systemctl stop dnstt 2>/dev/null || true
mv -f /usr/local/bin/dnstt-server.new /usr/local/bin/dnstt-server
mv -f /usr/local/bin/dnstt-client.new /usr/local/bin/dnstt-client
chmod +x /usr/local/bin/dnstt-server /usr/local/bin/dnstt-client

log "Nginx + SSL..."
PUBLIC_IP=$(curl -4 -s --max-time 5 https://api.ipify.org || curl -4 -s --max-time 5 https://icanhazip.com)
[[ -z "$PUBLIC_IP" ]] && die "No public IP"
rm -rf /etc/nginx/sites-enabled/* /etc/nginx/sites-available/*
mkdir -p /var/www/tor-camouflage
echo "<html><body><h1>Welcome</h1></body></html>" > /var/www/tor-camouflage/index.html
cat > /etc/nginx/sites-available/bridge <<NGX
server { listen 80; server_name $DOMAIN; }
NGX
ln -sf /etc/nginx/sites-available/bridge /etc/nginx/sites-enabled/bridge
nginx -t && systemctl reload nginx

SECRET_PATH=$(tr -dc 'a-zA-Z0-9' < /dev/urandom | head -c 24)
log "Secret: $SECRET_PATH"

# WebTunnel needs a real TLS certificate. Let's Encrypt only issues one if
# $DOMAIN already resolves to this server and TCP/80 is reachable, so this
# can legitimately fail on a fresh setup -- capture the reason instead of
# discarding it, and keep the other two transports working regardless.
WEBTUNNEL_OK=0
CERTBOT_LOG=/var/log/certbot-bridge.log
if certbot --non-interactive --agree-tos --email "$EMAIL" --no-eff-email --nginx -d "$DOMAIN" >"$CERTBOT_LOG" 2>&1; then
    :
fi
if [[ -f "/etc/letsencrypt/live/$DOMAIN/fullchain.pem" ]]; then
    WEBTUNNEL_OK=1
    log "TLS certificate obtained for $DOMAIN."
else
    log "WARNING: could not obtain a TLS certificate for $DOMAIN -- WebTunnel will be skipped."
    log "Reason (last lines of $CERTBOT_LOG):"
    tail -n 12 "$CERTBOT_LOG" 2>/dev/null | sed 's/^/  /' || true
    log "Common causes: $DOMAIN does not yet resolve to $PUBLIC_IP, or TCP/80 is blocked."
    log "Fix DNS/port 80, then re-run; obfs4 and dnstt are unaffected."
fi

if [[ "$WEBTUNNEL_OK" -eq 1 ]]; then
    cat > /etc/nginx/sites-available/bridge <<NGX
server {
    listen 443 ssl http2;
    listen [::]:443 ssl http2;
    server_name $DOMAIN;
    ssl_certificate /etc/letsencrypt/live/$DOMAIN/fullchain.pem;
    ssl_certificate_key /etc/letsencrypt/live/$DOMAIN/privkey.pem;
    ssl_session_timeout 1d;
    ssl_session_cache shared:MozSSL:10m;
    ssl_session_tickets off;
    ssl_protocols TLSv1.2 TLSv1.3;
    ssl_ciphers ECDHE-ECDSA-AES128-GCM-SHA256:ECDHE-RSA-AES128-GCM-SHA256;
    ssl_prefer_server_ciphers off;
    root /var/www/tor-camouflage;
    index index.html;
    location / { try_files \$uri \$uri/ =404; }
    location = /$SECRET_PATH {
        proxy_pass http://127.0.0.1:15000;
        proxy_http_version 1.1;
        proxy_set_header Upgrade \$http_upgrade;
        proxy_set_header Connection "upgrade";
        proxy_set_header Host \$host;
        proxy_set_header X-Real-IP \$remote_addr;
        proxy_set_header X-Forwarded-For \$proxy_add_x_forwarded_for;
        proxy_set_header X-Forwarded-Proto \$scheme;
        proxy_redirect off;
        access_log off;
        error_log off;
    }
}
NGX
    nginx -t && systemctl reload nginx || log "WARNING: nginx reload failed; check 'nginx -t'."
else
    # Keep serving plain HTTP only; hearing nothing on 443 is better than a
    # config that refuses to load and takes the whole web server down.
    log "nginx left on the port-80 configuration."
fi

log "IP: $PUBLIC_IP"

cat > /etc/tor/torrc <<TORE
SocksPort 0
RunAsDaemon 0
DataDirectory /var/lib/tor
DisableDebuggerAttachment 1
BridgeRelay 1
PublishServerDescriptor 0
ORPort 0.0.0.0:9001
ExtORPort auto
Address $PUBLIC_IP
ContactInfo $EMAIL
Nickname $NICKNAME
ServerTransportPlugin obfs4 exec /usr/bin/obfs4proxy
ServerTransportListenAddr obfs4 0.0.0.0:4443
TORE
# Only advertise WebTunnel when its TLS front end actually came up.
if [[ "$WEBTUNNEL_OK" -eq 1 ]]; then
    cat >> /etc/tor/torrc <<TORE
ServerTransportPlugin webtunnel exec /usr/local/bin/webtunnel-server
ServerTransportListenAddr webtunnel 127.0.0.1:15000
ServerTransportOptions webtunnel url=https://$DOMAIN/$SECRET_PATH
TORE
fi
cat >> /etc/tor/torrc <<TORE
RelayBandwidthRate 31 MBytes
RelayBandwidthBurst 35 MBytes
MaxMemInQueues 4096 MB
TORE

systemctl stop tor@default 2>/dev/null || true
systemctl start tor@default
sleep 20

FINGERPRINT=$(awk '{print $2}' /var/lib/tor/fingerprint)
OFS4=$(grep '^Bridge obfs4' /var/lib/tor/pt_state/obfs4_bridgeline.txt | sed -e "s/<IP ADDRESS>/$PUBLIC_IP/g" -e "s/<PORT>/4443/g" -e "s/<FINGERPRINT>/$FINGERPRINT/g")
WT="webtunnel $PUBLIC_IP:443 $FINGERPRINT url=https://$DOMAIN/$SECRET_PATH"

log "Configuring dnstt..."
mkdir -p /etc/dnstt
chmod 700 /etc/dnstt
if [[ -f /etc/dnstt/server.key ]]; then
    log "Existing dnstt key found; keeping it (regenerating would break already-shared bridge lines)."
else
    /usr/local/bin/dnstt-server -gen-key -privkey-file /etc/dnstt/server.key -pubkey-file /etc/dnstt/server.pub \
        || die "dnstt key generation failed."
    chmod 600 /etc/dnstt/server.key
    chmod 644 /etc/dnstt/server.pub
fi
PUBKEY=$(cat /etc/dnstt/server.pub)
[[ -z "$PUBKEY" ]] && die "Could not read dnstt public key."

# Persist iptables across reboots (installed non-interactively).
echo "iptables-persistent iptables-persistent/autosave_v4 boolean true" | debconf-set-selections
echo "iptables-persistent iptables-persistent/autosave_v6 boolean true" | debconf-set-selections
apt-get install -y -qq iptables-persistent >/dev/null 2>&1

# Redirect public UDP/53 to the unprivileged dnstt port 5300 (upstream-recommended).
# Kept as a script so the systemd unit can re-assert the rules on every start:
# ufw reloads and iptables-persistent restores can otherwise reorder or drop them.
cat > /usr/local/bin/dnstt-redirect.sh <<'REDIR'
#!/usr/bin/env bash
# Idempotent: check for an equivalent rule first, insert only if absent.
set -uo pipefail
IFACE="${1:-eth0}"
add_r() {
    local bin="$1" tbl="$2" chain="$3"; shift 3
    "$bin" -t "$tbl" -C "$chain" "$@" 2>/dev/null || "$bin" -t "$tbl" -I "$chain" "$@"
}
add_r iptables  filter INPUT      -p udp --dport 5300 -j ACCEPT
add_r iptables  nat    PREROUTING -i "$IFACE" -p udp --dport 53 -j REDIRECT --to-ports 5300
add_r ip6tables filter INPUT      -p udp --dport 5300 -j ACCEPT
add_r ip6tables nat    PREROUTING -i "$IFACE" -p udp --dport 53 -j REDIRECT --to-ports 5300
exit 0
REDIR
chmod +x /usr/local/bin/dnstt-redirect.sh

# Find the default-route device by name so point-to-point routes ("default dev eth0")
# are handled too; a fixed field number would read the wrong column there.
IFACE=$(ip -4 route ls | awk '/^default/ {for (i=1;i<=NF;i++) if ($i=="dev") {print $(i+1); exit}}')
[[ -z "$IFACE" ]] && IFACE=eth0
log "dnstt: redirecting UDP/53 -> 5300 on interface $IFACE"
/usr/local/bin/dnstt-redirect.sh "$IFACE" || die "dnstt UDP/53 -> 5300 redirection failed."
# Persist the interface choice for the service's ExecStartPre.
# (systemd has no command substitution in Exec* lines, so pass it via a var.)
echo "IFACE=$IFACE" > /etc/dnstt/iface.env
netfilter-persistent save >/dev/null 2>&1 || true

cat > /etc/systemd/system/dnstt.service <<UNIT
[Unit]
Description=dnstt DNS tunnel server (Tor bridge transport)
After=network-online.target tor@default.service
Wants=network-online.target
StartLimitIntervalSec=0

[Service]
Type=simple
EnvironmentFile=-/etc/dnstt/iface.env
ExecStartPre=/usr/local/bin/dnstt-redirect.sh \$IFACE
ExecStart=/usr/local/bin/dnstt-server -udp :5300 -privkey-file /etc/dnstt/server.key $DNSZONE 127.0.0.1:9001
Restart=always
RestartSec=5
User=root

[Install]
WantedBy=multi-user.target
UNIT

systemctl daemon-reload
systemctl enable dnstt >/dev/null 2>&1
systemctl restart dnstt
sleep 3

if systemctl is-active --quiet dnstt; then
    log "dnstt service is running."
else
    log "WARNING: dnstt service is not active; check 'journalctl -u dnstt -n 50'."
fi

echo ""
echo "============================================================"
echo "  SETUP COMPLETE"
echo "============================================================"
echo ""
echo "obfs4 bridge:"
echo "$OFS4"
echo ""
if [[ "$WEBTUNNEL_OK" -eq 1 ]]; then
    echo "WebTunnel bridge:"
    echo "$WT"
else
    echo "WebTunnel bridge: NOT CONFIGURED (no TLS certificate for $DOMAIN)."
    echo "  Fix: point $DOMAIN at $PUBLIC_IP, ensure TCP/80 is reachable,"
    echo "  then re-run this script. See /var/log/certbot-bridge.log."
fi
echo ""
echo "------------------------------------------------------------"
echo "  DNS records to add at your registrar (required for dnstt)"
echo "------------------------------------------------------------"
echo "  A    $NSHOST        -> $PUBLIC_IP"
echo "  NS   $DNSZONE       -> $NSHOST"
echo ""
echo "  (AAAA $NSHOST -> your IPv6 if the server has one)"
echo "  Note: '$ZONELABEL' should be short, and '$NSHOST' must not sit under '$DNSZONE'."
echo ""
echo "------------------------------------------------------------"
echo "  dnstt bridge line (Orbot / mobile -> Custom Bridges)"
echo "------------------------------------------------------------"
echo "dnstt 192.0.2.4:1 $FINGERPRINT doh=https://dns.google/dns-query pubkey=$PUBKEY domain=$DNSZONE"
echo ""
echo "  If dns.google is blocked, swap doh= for another unblocked resolver,"
echo "  or use udp=<resolver-ip>:53 / dot=<resolver-host>:853."
echo ""
echo "------------------------------------------------------------"
echo "  dnstt bridge line (desktop Tor / Tor Browser torrc)"
echo "------------------------------------------------------------"
echo "UseBridges 1"
echo "Bridge 127.0.0.1:7000 $FINGERPRINT"
echo "ClientTransportPlugin dnstt exec /path/to/dnstt-client -doh https://dns.google/dns-query -pubkey-file server.pub $DNSZONE"
echo "SocksPort 127.0.0.1:9050   # Tor Browser uses 9150"
echo ""
echo "  On the client machine: copy server.pub from this server, then"
echo "    cd dnstt/dnstt-client && go build"
echo "  and start it with the ClientTransportPlugin line above."
echo ""
echo "  Server public key: $PUBKEY"
echo ""
echo "Status: https://metrics.torproject.org/rs.html#details/$FINGERPRINT"
EOF

chmod +x /tmp/final-bridge.sh
sudo bash /tmp/final-bridge.sh
