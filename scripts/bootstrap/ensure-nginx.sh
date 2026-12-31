# ensure-nginx.sh  (run as root on the public gateway, via BOOTSTRAP_SSH_USER)
#
# Converges nginx to OWN ports 80/443 on this host and reverse-proxy Snikket
# (which runs on alternate ports). Steps, all idempotent:
#   1. install nginx + certbot tooling
#   2. remove the legacy wg DNAT of :80/:443 -> VPN peer (live iptables + strip
#      the PostUp/PostDown lines from the wg config) so nginx can bind them
#   3. write the Snikket vhost:
#        * :80  -> proxy to Snikket's HTTP tweak port (incl. /.well-known ACME,
#                  so Snikket's own cert manager can solve HTTP-01)
#        * :443 -> when Snikket's certs exist, terminate TLS with them and proxy
#                  to Snikket's HTTPS tweak port (verify-off upstream)
#   4. write the Olla gateway vhost when OLLA_DOMAIN is set
#   5. write the Fluxer vhost when FLUXER_DOMAIN is set (proxy mode on
#      127.0.0.1:FLUXER_PORT; the shared sitesCert wildcard covers the name)
#   6. reject unknown HTTPS hostnames (ssl_reject_handshake default)
#   7. reload nginx
#
# TLS model: Snikket's cert-manager is the single ACME owner for the Snikket
# hostnames; nginx reuses those certs (no certbot for these names), so the two
# ACME clients can never fight over HTTP-01. certbot owns the gateway name.
#
# Required env: (none — every platform is optional)
#   SNIKKET_DOMAIN (optional; Snikket vhost only when non-empty)
#   SNIKKET_TWEAK_HTTP_PORT (5080) SNIKKET_TWEAK_HTTPS_PORT (5443)
#   WG_IFACE (for DNAT strip)      DNAT_TARGETS (default 10.0.1.2)
#   SNIKKET_SERVER_CONTAINER (snikket)
#   OLLA_DOMAIN (optional)  OLLA_PORT (40114)
#   SITES_CERT (shared wildcard cert name; the Olla vhost falls back to it)
#   FLUXER_DOMAIN (optional; Fluxer vhost only when non-empty)
#   FLUXER_PORT (8080)  FLUXER_CERT (defaults to SITES_CERT)

# Session-cookie stripping map, shared with the app-rendered user-sites vhost.
# Canonical copy: scripts/nginx/session-cookie-map.conf. This script is piped
# over stdin by bootstrap.sh, so it embeds the text rather than reading the file.
mkdir -p /etc/nginx/conf.d
cat > /etc/nginx/conf.d/kunguru-session-cookie.conf <<'SESSION_MAP'
map $http_cookie $kunguru_cookie_1 {
    default $http_cookie;
    "~^(?<kunguru_pre>.*?)(?:;\s*)?kunguru_sid=[^;]*(?<kunguru_post>;.*)?$" "$kunguru_pre$kunguru_post";
}
map $kunguru_cookie_1 $kunguru_cookie {
    "~^;\s*(?<kunguru_rest>.*)$" $kunguru_rest;
    default $kunguru_cookie_1;
}
SESSION_MAP

http_port="${SNIKKET_TWEAK_HTTP_PORT:-5080}"
https_port="${SNIKKET_TWEAK_HTTPS_PORT:-5443}"
wg_iface="${WG_IFACE:-wg0}"
container="${SNIKKET_SERVER_CONTAINER:-snikket}"
olla_domain="${OLLA_DOMAIN:-}"
olla_port="${OLLA_PORT:-40114}"
wg_conf="/etc/wireguard/${wg_iface}.conf"

apt_ensure nginx certbot python3-certbot-nginx

# --- Default Debian vhost: ensure present & enabled ---
if [[ ! -e /etc/nginx/sites-enabled/default ]] && [[ -f /etc/nginx/sites-available/default ]]; then
  ln -s /etc/nginx/sites-available/default /etc/nginx/sites-enabled/default
  log "enabled default vhost"
fi
svc_ensure nginx

# ---------------------------------------------------------------------------
# Remove legacy DNAT of public :80/:443 into the VPN peer LAN.
# ---------------------------------------------------------------------------
log "removing legacy DNAT of :80/:443 (so nginx can own them)"
wan_ifaces=()
default_dev="$(ip route show default 2>/dev/null | awk '/default/{print $5; exit}')"
[[ -n "${default_dev}" ]] && wan_ifaces+=("${default_dev}")
for d in eth0 ens3 enp1s0; do [[ " ${wan_ifaces[*]} " != *" $d "* ]] && wan_ifaces+=("$d"); done
for dport in 80 443; do
  for target in ${DNAT_TARGETS:-10.0.1.2}; do
    for dev in "${wan_ifaces[@]}"; do
      rule=(-t nat -C PREROUTING -i "$dev" -p tcp --dport "$dport" -j DNAT --to-destination "${target}:${dport}")
      if iptables "${rule[@]}" 2>/dev/null; then
        iptables -t nat -D PREROUTING -i "$dev" -p tcp --dport "$dport" -j DNAT --to-destination "${target}:${dport}"
        log "deleted live DNAT rule: -i $dev dport $dport -> $target:$dport"
      fi
    done
  done
done

# Strip the same DNAT commands from the wg config so they don't return on boot.
if [[ -f "$wg_conf" ]] && grep -q 'PREROUTING.*dport \(80\|443\)' "$wg_conf"; then
  if ! cmd_exists python3; then apt_ensure python3; fi
  cp -a "$wg_conf" "${wg_conf}.bootstrap.bak"
  python3 - "$wg_conf" <<'PYEOF'
import re, sys
path = sys.argv[1]
text = open(path).read()
dnat = re.compile(
    r'iptables\s+-t\s+nat\s+-[AD]\s+PREROUTING\s+'
    r'(-i\s+\S+\s+)?.*?--dport\s+(80|443)\b.*?--to-destination\s+\S+'
)
def strip(line):
    parts = line.split(';')
    keep = [p for p in parts if not dnat.search(p.strip())]
    out = ';'.join(keep)
    out = re.sub(r'\s{2,}', ' ', out).strip().rstrip(';').strip()
    return out
lines = []
for line in text.splitlines():
    m = re.match(r'^(Post(?:Up|Down))\s*=\s*(.*)$', line)
    if m:
        val = strip(m.group(2))
        if val:
            lines.append(f"{m.group(1)} = {val}")
        continue
    lines.append(line)
open(path, 'w').write('\n'.join(lines) + '\n')
PYEOF
  chmod 0600 "$wg_conf"
  log "stripped DNAT from ${wg_conf} (backup: ${wg_conf}.bootstrap.bak)"
fi

# ---------------------------------------------------------------------------
# Snikket vhost (optional; only when SNIKKET_DOMAIN is set)
# ---------------------------------------------------------------------------
has_cert=0
if [[ -n "${SNIKKET_DOMAIN:-}" ]]; then
# Snikket cert-manager certs live in the snikket data volume on the host.
cert_dir=""
if cmd_exists docker && docker inspect "$container" >/dev/null 2>&1; then
  data_dir="$(docker inspect -f '{{range .Mounts}}{{if eq .Destination "/snikket"}}{{.Source}}{{end}}{{end}}' "$container" 2>/dev/null)"
  [[ -n "$data_dir" ]] && cert_dir="${data_dir}/letsencrypt/live/${SNIKKET_DOMAIN}"
fi

site="snikket-${SNIKKET_DOMAIN%%.*}"
vhost="/etc/nginx/sites-available/${site}"
tmp="$(mktemp)"
[[ -n "$cert_dir" && -f "$cert_dir/fullchain.pem" && -f "$cert_dir/privkey.pem" ]] && has_cert=1

{
  cat <<EOF
# Snikket ($SNIKKET_DOMAIN) behind nginx -- managed by kunguru bootstrap.
# Plain HTTP: proxy to Snikket's tweak port (acme-challenge included) so the
# Snikket cert manager can obtain/renew certificates.
server {
    listen 80;
    listen [::]:80;
    server_name ${SNIKKET_DOMAIN} groups.${SNIKKET_DOMAIN} share.${SNIKKET_DOMAIN};

    location / {
        proxy_pass http://127.0.0.1:${http_port}/;
        proxy_set_header Host              \$host;
        proxy_set_header X-Forwarded-For   \$proxy_add_x_forwarded_for;
        proxy_set_header X-Forwarded-Proto http;
        proxy_set_header Cookie            \$kunguru_cookie;
        client_max_body_size 104857616;
        proxy_set_header Connection \$http_connection;
        proxy_set_header Upgrade \$http_upgrade;
        proxy_read_timeout 900s;
    }
}
EOF
  if (( has_cert )); then
    cat <<EOF

# HTTPS: terminate TLS using Snikket's own certificates, then proxy to its
# HTTPS tweak port (upstream identity checked via SNI, cert verify off).
server {
    listen 443 ssl;
    listen [::]:443 ssl;
    server_name ${SNIKKET_DOMAIN} groups.${SNIKKET_DOMAIN} share.${SNIKKET_DOMAIN};

    ssl_certificate     ${cert_dir}/fullchain.pem;
    ssl_certificate_key ${cert_dir}/privkey.pem;
    ssl_protocols TLSv1.2 TLSv1.3;

    location / {
        proxy_pass https://127.0.0.1:${https_port}/;
        proxy_set_header Host              \$host;
        proxy_set_header X-Forwarded-For   \$proxy_add_x_forwarded_for;
        proxy_set_header X-Forwarded-Proto https;
        proxy_set_header Cookie            \$kunguru_cookie;
        proxy_ssl_server_name on;
        proxy_ssl_verify off;
        proxy_ssl_name \$host;
        client_max_body_size 104857616;
        proxy_set_header Connection \$http_connection;
        proxy_set_header Upgrade \$http_upgrade;
        proxy_read_timeout 900s;
    }
}
EOF
  fi
} >"$tmp"

changed=0
if [[ -f "$vhost" ]] && cmp -s "$vhost" "$tmp"; then
  log "nginx snikket vhost unchanged"
else
  install -m 0644 -o root -g root "$tmp" "$vhost"
  changed=1
  log "wrote nginx snikket vhost: ${vhost}"
fi
rm -f "$tmp"
[[ -e "/etc/nginx/sites-enabled/${site}" ]] || ln -s "$vhost" "/etc/nginx/sites-enabled/${site}"
# Retire the old certbot-managed vhost for the same names (it conflicts on
# server_name and would shadow this one). Only a symlink is removed; the file
# stays in sites-available.
for legacy_snikket in "${SNIKKET_DOMAIN}" "${SNIKKET_DOMAIN}.conf"; do
  [[ "$legacy_snikket" == "$site" ]] && continue
  if [[ -L "/etc/nginx/sites-enabled/${legacy_snikket}" ]]; then
    rm -f "/etc/nginx/sites-enabled/${legacy_snikket}"
    log "retired legacy nginx vhost symlink: ${legacy_snikket}"
  fi
done
else
  log "no SNIKKET_DOMAIN; skipping the Snikket vhost"
fi

# ---------------------------------------------------------------------------
# Olla LLM gateway vhost (optional; present only when OLLA_DOMAIN is set)
# ---------------------------------------------------------------------------
# Serves https://<OLLA_DOMAIN> -> the Olla service on 127.0.0.1:
#   * :80  -> ACME webroot (certbot certonly --webroot), then redirect to HTTPS
#   * :443 -> when a certbot cert exists for the name, terminate TLS with it and
#             proxy with streaming-safe settings (SSE / WebSocket). The legacy
#             OpenAI paths (`/v1/*`) map onto Olla's proxy mount, so every agent
#             keeps its existing HERMES_LLM_BASE_URL (https://<domain>/v1).
# certbot is the ACME owner here (Snikket names are never touched by it).
if [[ -n "${olla_domain}" ]]; then
  mkdir -p /var/www/certbot
  osite="olla-${olla_domain%%.*}"
  ovhost="/etc/nginx/sites-available/${osite}"
  # Cert: a per-name certbot cert when one exists, otherwise the shared
  # wildcard (sitesCert) -- but only when that cert actually covers this name
  # (its SANs include *.parent-of-olla_domain). Without a covering cert, stay
  # HTTP-only rather than emit a 443 block pointing at a missing/foreign cert
  # (which would fail `nginx -t` or serve a name mismatch).
  olla_cert=""
  if [[ -f "/etc/letsencrypt/live/${olla_domain}/fullchain.pem" && \
        -f "/etc/letsencrypt/live/${olla_domain}/privkey.pem" ]]; then
    olla_cert="${olla_domain}"
  elif [[ -n "${SITES_CERT:-}" && -f "/etc/letsencrypt/live/${SITES_CERT}/fullchain.pem" && \
          -f "/etc/letsencrypt/live/${SITES_CERT}/privkey.pem" ]]; then
    olla_parent="${olla_domain#*.}"
    if cmd_exists openssl && \
       openssl x509 -in "/etc/letsencrypt/live/${SITES_CERT}/fullchain.pem" -noout -text 2>/dev/null \
         | grep -q "DNS:\*\.${olla_parent}\b"; then
      olla_cert="${SITES_CERT}"
    else
      log "shared cert ${SITES_CERT} does not cover ${olla_domain} (no DNS:*.${olla_parent} SAN); staying HTTP-only"
    fi
  fi
  has_ocert=0
  [[ -n "$olla_cert" ]] && has_ocert=1
  tmp="$(mktemp)"
  {
    cat <<EOF
# Olla gateway (${olla_domain}) behind nginx -- managed by kunguru bootstrap.
# HTTP: ACME webroot, then redirect.
server {
    listen 80;
    listen [::]:80;
    server_name ${olla_domain};

    location /.well-known/acme-challenge/ {
        root /var/www/certbot;
    }

    location / {
        return 301 https://\$host\$request_uri;
    }
}
EOF
    if (( has_ocert )); then
      cat <<EOF

# HTTPS: terminate TLS with the certbot certificate; streaming-safe proxy.
server {
    listen 443 ssl;
    listen [::]:443 ssl;
    server_name ${olla_domain};

    ssl_certificate     /etc/letsencrypt/live/${olla_cert}/fullchain.pem;
    ssl_certificate_key /etc/letsencrypt/live/${olla_cert}/privkey.pem;
    ssl_protocols TLSv1.2 TLSv1.3;

    # Legacy OpenAI paths, which is what the agents and the app call.
    location /v1/ {
        rewrite ^/v1/(.*)\$ /olla/proxy/v1/\$1 break;
        proxy_pass http://127.0.0.1:${olla_port};
        proxy_http_version 1.1;
        proxy_set_header Host              \$host;
        # Overwrite, never append: an appended value lets a client prepend a
        # spoofed address, which the login rate limit would then key on.
        proxy_set_header X-Forwarded-For   \$remote_addr;
        proxy_set_header X-Forwarded-Proto https;
        proxy_set_header Cookie            \$kunguru_cookie;
        proxy_buffering off;
        proxy_request_buffering off;
        proxy_read_timeout 1800s;
        proxy_send_timeout 1800s;
        client_max_body_size 64m;
    }

    # Olla's own paths (proxy, models, and the gated dashboard/usage views).
    location / {
        proxy_pass http://127.0.0.1:${olla_port};
        proxy_http_version 1.1;
        proxy_set_header Host              \$host;
        proxy_set_header X-Forwarded-For   \$remote_addr;
        proxy_set_header X-Forwarded-Proto https;
        proxy_set_header Cookie            \$kunguru_cookie;
        proxy_buffering off;
        proxy_request_buffering off;
        proxy_read_timeout 1800s;
        proxy_send_timeout 1800s;
        client_max_body_size 64m;
    }
}
EOF
    fi
  } >"$tmp"
  changed=0
  if [[ -f "$ovhost" ]] && cmp -s "$ovhost" "$tmp"; then
    log "nginx olla vhost unchanged"
  else
    install -m 0644 -o root -g root "$tmp" "$ovhost"
    changed=1
    log "wrote nginx olla vhost: ${ovhost}"
  fi
  rm -f "$tmp"
  [[ -e "/etc/nginx/sites-enabled/${osite}" ]] || ln -s "$ovhost" "/etc/nginx/sites-enabled/${osite}"
  # Retire the previous gateway's vhost symlink if an older bootstrap wrote one.
  legacy="bifrost-${olla_domain%%.*}"
  if [[ -e "/etc/nginx/sites-enabled/${legacy}" ]]; then
    rm -f "/etc/nginx/sites-enabled/${legacy}"
    log "retired legacy nginx vhost symlink: ${legacy}"
  fi
fi

# ---------------------------------------------------------------------------
# Fluxer vhost (optional; present only when FLUXER_DOMAIN is set)
# ---------------------------------------------------------------------------
# Fluxer runs in proxy mode on 127.0.0.1:${fluxer_port} (plain HTTP); nginx
# terminates TLS with the shared wildcard cert and proxies everything,
# including the gateway WebSocket. Requirements from the Fluxer operator docs:
#   * pass WebSockets/paths/query strings unchanged
#   * overwrite X-Forwarded-For with the peer address (never append)
#   * accept bodies up to 512 MiB
#   * keep idle connections open for an hour
#   * add no Content-Security-Policy header (Fluxer sends its own)
fluxer_domain="${FLUXER_DOMAIN:-}"
fluxer_port="${FLUXER_PORT:-8080}"
fluxer_cert="${FLUXER_CERT:-${SITES_CERT:-}}"
if [[ -n "$fluxer_domain" ]]; then
  [[ -n "$fluxer_cert" ]] || fail "FLUXER_CERT (the shared TLS cert name, from the instance's sitesCert) is required for the Fluxer vhost"
  # The HTTPS block is only emitted when the shared cert exists (same rule as
  # the Olla vhost): a 443 server referencing a missing cert makes `nginx -t`
  # fail, which would leave a broken vhost enabled and block every reload.
  has_fcert=0
  if [[ -f "/etc/letsencrypt/live/${fluxer_cert}/fullchain.pem" && \
        -f "/etc/letsencrypt/live/${fluxer_cert}/privkey.pem" ]]; then
    has_fcert=1
  fi
  mkdir -p /var/www/certbot
  # WebSocket upgrade map (idempotent; shared file under conf.d).
  write_file /etc/nginx/conf.d/kunguru-fluxer-upgrade.conf <<'MAP'
map $http_upgrade $fluxer_connection_upgrade {
    default upgrade;
    ''      close;
}
MAP
  fsite="fluxer-${fluxer_domain%%.*}"
  fvhost="/etc/nginx/sites-available/${fsite}"
  tmp="$(mktemp)"
  {
    cat <<EOF
# Fluxer (${fluxer_domain}) behind nginx -- managed by kunguru bootstrap.
# Fluxer runs in proxy mode on 127.0.0.1:${fluxer_port}; nginx terminates TLS.
server {
    listen 80;
    listen [::]:80;
    server_name ${fluxer_domain};

    location /.well-known/acme-challenge/ { root /var/www/certbot; }
    location / { return 301 https://\$host\$request_uri; }
}
EOF
    if (( has_fcert )); then
      cat <<EOF

server {
    listen 443 ssl;
    listen [::]:443 ssl;
    server_name ${fluxer_domain};

    ssl_certificate     /etc/letsencrypt/live/${fluxer_cert}/fullchain.pem;
    ssl_certificate_key /etc/letsencrypt/live/${fluxer_cert}/privkey.pem;
    ssl_protocols TLSv1.2 TLSv1.3;

    location / {
        proxy_pass http://127.0.0.1:${fluxer_port};
        proxy_http_version 1.1;
        proxy_set_header Host              \$host;
        proxy_set_header Upgrade           \$http_upgrade;
        proxy_set_header Connection        \$fluxer_connection_upgrade;
        proxy_set_header X-Forwarded-For   \$remote_addr;
        proxy_set_header X-Forwarded-Proto https;
        client_max_body_size 512m;
        proxy_read_timeout 3600s;
        proxy_send_timeout 3600s;
        proxy_request_buffering off;
        proxy_buffering off;
    }
}
EOF
    fi
  } >"$tmp"
  if [[ -f "$fvhost" ]] && cmp -s "$fvhost" "$tmp"; then
    log "nginx fluxer vhost unchanged"
  else
    install -m 0644 -o root -g root "$tmp" "$fvhost"
    log "wrote nginx fluxer vhost: ${fvhost}"
  fi
  rm -f "$tmp"
  [[ -e "/etc/nginx/sites-enabled/${fsite}" ]] || ln -s "$fvhost" "/etc/nginx/sites-enabled/${fsite}"
  if (( has_fcert )); then
    log "nginx fluxer vhost: HTTPS enabled (${fluxer_cert})"
  else
    log "nginx fluxer vhost: HTTP only (no cert /etc/letsencrypt/live/${fluxer_cert}/); rerun once it exists"
  fi
else
  log "no FLUXER_DOMAIN; skipping the Fluxer vhost"
  rm -f /etc/nginx/conf.d/kunguru-fluxer-upgrade.conf
fi

# ---------------------------------------------------------------------------
# Unknown-HTTPS-host rejection (avoids exposing Snikket certs to random SNI).
# ---------------------------------------------------------------------------
reject_site="/etc/nginx/sites-available/kunguru-reject-https"
tmp="$(mktemp)"
cat >"$tmp" <<'EOF'
# Reject HTTPS connections for hostnames nginx does not know.
server {
    listen 443 ssl default_server;
    listen [::]:443 ssl default_server;
    ssl_reject_handshake on;
}
EOF
if [[ -f "$reject_site" ]] && cmp -s "$reject_site" "$tmp"; then
  log "nginx reject-https vhost unchanged"
else
  install -m 0644 -o root -g root "$tmp" "$reject_site"
  log "wrote nginx reject-https vhost"
fi
rm -f "$tmp"
[[ -e "/etc/nginx/sites-enabled/kunguru-reject-https" ]] || \
  ln -s "$reject_site" "/etc/nginx/sites-enabled/kunguru-reject-https"

# ---------------------------------------------------------------------------
nginx -t
systemctl reload nginx
log "nginx reloaded"

if [[ -z "${SNIKKET_DOMAIN:-}" ]]; then
  log "ensure-nginx complete (no Snikket)"
elif (( has_cert )); then
  log "ensure-nginx complete: HTTPS enabled for ${SNIKKET_DOMAIN} (+groups./share.)"
else
  log "ensure-nginx complete: HTTP only (waiting on Snikket certs at ${cert_dir:-<unknown>}); rerun once they exist"
fi
