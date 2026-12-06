#!/usr/bin/env bash
set -euo pipefail

# CaliphVPN fresh-server installer. It refuses to overwrite an existing install.
[[ $EUID -eq 0 ]] || { echo 'Run as root: sudo bash Caliph-VPS-Installer.sh' >&2; exit 1; }
[[ -r /etc/os-release ]] || { echo 'Cannot identify this Linux distribution.' >&2; exit 1; }
. /etc/os-release
[[ ${ID:-} == ubuntu && ( ${VERSION_ID:-} == 24.04 || ${VERSION_ID:-} == 26.04 ) ]] || {
  echo 'This installer supports fresh Ubuntu 24.04 or 26.04 servers.' >&2; exit 1;
}
command -v apt-get >/dev/null || { echo 'apt-get is required.' >&2; exit 1; }
command -v ss >/dev/null || { echo 'iproute2 is required to check listening ports.' >&2; exit 1; }

if [[ -e /etc/xray/config.json || -e /opt/caliph-panel || -e /etc/systemd/system/xray.service || -e /etc/systemd/system/caliph-panel.service || -e /etc/systemd/system/caliph-account-manager.service ]]; then
  echo 'An Xray or Caliph panel installation already exists. Refusing to overwrite it.' >&2
  exit 1
fi
if [[ -e /etc/squid/squid.conf ]]; then
  echo 'Squid configuration already exists. Refusing to overwrite an existing proxy.' >&2
  exit 1
fi
if [[ -e /etc/stunnel/stunnel.conf ]]; then
  echo 'Stunnel configuration already exists. Refusing to overwrite it.' >&2
  exit 1
fi
if [[ ${CALIPH_RESUME_PACKAGE_DEFAULTS:-0} == 1 && ( ! -L /etc/nginx/sites-enabled/default || -e /etc/nginx/sites-enabled/caliph-vpn ) ]]; then
  echo 'Package-default resume mode did not find the expected interrupted-install state.' >&2
  exit 1
fi
if getent passwd caliph-panel >/dev/null || getent group caliph-panel >/dev/null; then
  echo 'The Caliph service account already exists. Refusing to reuse it.' >&2
  exit 1
fi
for enabled_site in /etc/nginx/sites-enabled/*; do
  [[ -e $enabled_site ]] || continue
  [[ $(basename "$enabled_site") == default ]] || { echo 'An unrelated Nginx site exists; refusing to replace it.' >&2; exit 1; }
done
for port in 80 81 222 443 777 1194 8080 8082 8880 18088 18089; do
  if [[ $port == 80 && ${CALIPH_RESUME_PACKAGE_DEFAULTS:-0} == 1 ]] && systemctl is-active --quiet nginx.service && [[ -L /etc/nginx/sites-enabled/default ]]; then continue; fi
  if ss -H -ltn | awk -v suffix=":$port" '$4 ~ (suffix "$") {found=1} END {exit !found}'; then
    echo "TCP port $port is already in use. This installer only runs on a fresh server." >&2
    exit 1
  fi
done
if ss -H -lun | awk '$4 ~ /:443$/ {found=1} END {exit !found}'; then
  echo 'UDP port 443 is already in use; refusing to replace it.' >&2
  exit 1
fi

valid_domain() {
  local domain=$1 label
  local -a labels
  [[ $domain =~ ^[a-zA-Z0-9]([a-zA-Z0-9.-]*[a-zA-Z0-9])?$ && ! $domain =~ ^[0-9.]+$ ]] || return 1
  (( ${#domain} <= 253 )) || return 1
  IFS='.' read -r -a labels <<< "${domain,,}"
  ((${#labels[@]} >= 2)) || return 1
  for label in "${labels[@]}"; do
    [[ ${#label} -le 63 && $label =~ ^[a-zA-Z0-9]([a-zA-Z0-9-]*[a-zA-Z0-9])?$ ]] || return 1
  done
}

cat <<'NOTICE'
This installs CaliphVPN services on a fresh Ubuntu VPS. It does not erase files,
remove packages or change SSH port 22. It disables IPv6 and leaves congestion control unchanged.
Before continuing, point a DNS A record for your chosen hostname to this VPS.
NOTICE
read -r -p 'VPN and panel hostname (example: vpn.example.com): ' vpn_domain
read -r -p 'Email for the TLS certificate: ' admin_email
read -r -p 'Panel login username: ' admin_username
read -r -s -p 'Panel password: ' admin_password; printf '\n'
read -r -s -p 'Confirm panel password: ' password_confirmation; printf '\n'
vpn_domain=${vpn_domain,,}
valid_domain "$vpn_domain" || { echo 'Enter a valid DNS hostname.' >&2; exit 2; }
[[ $admin_email == *@*.* ]] || { echo 'Enter a valid email address.' >&2; exit 2; }
[[ $admin_username =~ ^[A-Za-z0-9._-]{3,32}$ ]] || { echo 'Panel username must be 3-32 letters, numbers, dots, underscores, or hyphens.' >&2; exit 2; }
[[ -n $admin_password && $admin_password == "$password_confirmation" ]] || { echo 'Panel passwords are empty or do not match.' >&2; exit 2; }
password_bytes=$(printf '%s' "$admin_password" | wc -c)
(( password_bytes <= 4096 )) || { echo 'Panel password must be no more than 4096 bytes.' >&2; exit 2; }
unset password_confirmation
getent ahostsv4 "$vpn_domain" >/dev/null || { echo "DNS for $vpn_domain does not resolve yet." >&2; exit 1; }
read -r -p 'Type INSTALL to continue: ' confirmation
[[ $confirmation == INSTALL ]] || { echo 'Cancelled.'; exit 1; }

work_dir=$(mktemp -d /tmp/caliph-installer.XXXXXX)
trap 'rm -rf "$work_dir"' EXIT
payload_line=$(awk '$0 == "__CALIPH_PAYLOAD_BELOW__" {print NR + 1; exit}' "$0")
[[ -n $payload_line ]] || { echo 'Embedded installer files are missing.' >&2; exit 1; }
tail -n +"$payload_line" "$0" | base64 -d > "$work_dir/payload.tar.gz"
mkdir -p "$work_dir/payload"
tar -xzf "$work_dir/payload.tar.gz" -C "$work_dir/payload"

arch=$(dpkg --print-architecture)
[[ $arch == amd64 || $arch == arm64 ]] || { echo 'Only amd64 and arm64 VPS hosts are supported.' >&2; exit 1; }
export DEBIAN_FRONTEND=noninteractive
apt-get update
apt-get install -y ca-certificates curl gnupg git build-essential nginx certbot stunnel4 openssh-server squid openvpn haproxy libnginx-mod-stream apache2-utils python3 iproute2 ufw

install -d -m 0755 /etc/apt/keyrings
curl -fsSL https://deb.nodesource.com/gpgkey/nodesource-repo.gpg.key | gpg --dearmor --yes -o /etc/apt/keyrings/nodesource.gpg
chmod 0644 /etc/apt/keyrings/nodesource.gpg
printf 'deb [arch=%s signed-by=/etc/apt/keyrings/nodesource.gpg] https://deb.nodesource.com/node_22.x nodistro main\n' "$arch" > /etc/apt/sources.list.d/nodesource.list
apt-get update
apt-get install -y nodejs
cat > /etc/sysctl.d/99-caliph-vpn.conf <<'SYSCTL'
net.ipv6.conf.all.disable_ipv6=1
net.ipv6.conf.default.disable_ipv6=1
net.ipv4.ip_forward=1
SYSCTL
sysctl --system >/dev/null
node_major=$(node -p 'Number(process.versions.node.split(".")[0])')
(( node_major >= 18 )) || { echo 'Node.js 18 or newer is required.' >&2; exit 1; }

# Install Xray from the official XTLS installer, then point its service at /etc/xray/config.json.
curl -fsSL https://github.com/XTLS/Xray-install/raw/main/install-release.sh -o "$work_dir/install-xray.sh"
bash "$work_dir/install-xray.sh" install
install -d -m 0755 /etc/xray
cat > /etc/systemd/system/xray.service.d-setup.tmp <<'UNIT'
[Service]
User=root
Group=root
ExecStart=
ExecStart=/usr/local/bin/xray run -config /etc/xray/config.json
UNIT
install -d -m 0755 /etc/systemd/system/xray.service.d
mv /etc/systemd/system/xray.service.d-setup.tmp /etc/systemd/system/xray.service.d/override.conf

python3 - "$vpn_domain" <<'PY'
import json, sys

def ws(proto, port, path, settings):
    return {'listen':'127.0.0.1','port':port,'protocol':proto,'settings':settings,
            'streamSettings':{'network':'ws','wsSettings':{'path':path}}}
def grpc(proto, port, service, settings):
    return {'listen':'127.0.0.1','port':port,'protocol':proto,'settings':settings,
            'streamSettings':{'network':'grpc','grpcSettings':{'serviceName':service}}}
config={
 'log':{'loglevel':'warning'},
 'inbounds':[
  ws('vless',14016,'/vless',{'decryption':'none','clients':[]}),
  ws('vmess',23456,'/vmess',{'clients':[]}),
  ws('trojan',25432,'/trojan-ws',{'clients':[]}),
  ws('shadowsocks',30300,'/ss-ws',{'clients':[],'network':'tcp,udp','method':'chacha20-poly1305'}),
  grpc('vless',24456,'vless-grpc',{'decryption':'none','clients':[]}),
  grpc('vmess',31234,'vmess-grpc',{'clients':[]}),
  grpc('trojan',33456,'trojan-grpc',{'clients':[]}),
  grpc('shadowsocks',30310,'ss-grpc',{'clients':[],'network':'tcp','method':'chacha20-poly1305'}),
 ],
 'outbounds':[{'protocol':'freedom','settings':{}}]
}
with open('/etc/xray/config.json','w',encoding='utf-8') as handle:
    json.dump(config,handle,indent=2,ensure_ascii=False)
    handle.write('\n')
PY
chmod 0640 /etc/xray/config.json
chown root:root /etc/xray/config.json
/usr/local/bin/xray run -test -config /etc/xray/config.json
reality_key_output=$(/usr/local/bin/xray x25519)
reality_private_key=$(printf '%s\n' "$reality_key_output" | sed -n 's/^PrivateKey: //p')
reality_public_key=$(printf '%s\n' "$reality_key_output" | sed -n 's/^Password (PublicKey): //p')
[[ -n $reality_private_key && -n $reality_public_key ]] || { echo 'Could not create the Shadowsocks 2022 REALITY keypair.' >&2; exit 1; }
install -d -o root -g root -m 0755 /etc/xray
umask 077
printf '%s\n' "$reality_private_key" > /etc/xray/ss2022-reality.key
chmod 0600 /etc/xray/ss2022-reality.key
printf '%s\n' "$reality_public_key" > /etc/xray/ss2022-reality.pub
chmod 0644 /etc/xray/ss2022-reality.pub
unset reality_key_output reality_private_key reality_public_key

# Build the archived BadVPN UDP gateway and keep its listener on loopback only.
badvpn_dir="$work_dir/badvpn"
git clone --quiet --depth 1 https://github.com/ambrop72/badvpn.git "$badvpn_dir"
(cd "$work_dir" && SRCDIR="$badvpn_dir" CC=gcc CFLAGS='-O2' LDFLAGS='' ENDIAN=little bash "$badvpn_dir/compile-udpgw.sh")
install -m 0755 "$work_dir/udpgw" /usr/local/sbin/badvpn-udpgw

# Package the panel and its browser files.
groupadd --system caliph-panel
useradd --system --gid caliph-panel --home-dir /var/lib/caliph-panel --shell /usr/sbin/nologin caliph-panel
install -d -o root -g root -m 0755 /opt/caliph-panel
cp -a "$work_dir/payload/panel/." /opt/caliph-panel/
chown -R root:root /opt/caliph-panel
chmod -R go-w /opt/caliph-panel
install -d -o caliph-panel -g caliph-panel -m 0750 /var/lib/caliph-panel
npm ci --omit=dev --prefix /opt/caliph-panel

admin_password_b64=$(printf '%s' "$admin_password" | base64 -w0)
cat > /etc/caliph-panel.env <<ENV
ADMIN_USERNAME=$admin_username
ADMIN_PASSWORD_B64=$admin_password_b64
VPN_SERVER_HOST=$vpn_domain
VPN_CLIENT_HOST=cdn.disws.shop
PANEL_BIND_PORT=3000
DB_FILE=/var/lib/caliph-panel/accounts.sqlite
ACCOUNT_MANAGER_SOCKET=/run/caliph-panel/manager.sock
SESSION_SECRET=$(openssl rand -hex 48)
ENV
chmod 0600 /etc/caliph-panel.env
chown root:root /etc/caliph-panel.env
unset admin_password admin_password_b64

cat > /etc/systemd/system/caliph-account-manager.service <<'UNIT'
[Unit]
Description=CaliphVPN privileged account manager
After=network.target xray.service
Requires=xray.service
[Service]
Type=simple
User=root
Group=caliph-panel
RuntimeDirectory=caliph-panel
RuntimeDirectoryMode=0750
Environment=ACCOUNT_MANAGER_SOCKET=/run/caliph-panel/manager.sock
EnvironmentFile=/etc/caliph-panel.env
ExecStart=/usr/bin/node /opt/caliph-panel/caliph-account-manager.js
Restart=on-failure
RestartSec=2
NoNewPrivileges=true
PrivateTmp=true
[Install]
WantedBy=multi-user.target
UNIT
cat > /etc/systemd/system/caliph-panel.service <<'UNIT'
[Unit]
Description=CaliphVPN account web panel
After=network-online.target caliph-account-manager.service nginx.service
Wants=network-online.target
Requires=caliph-account-manager.service
[Service]
Type=simple
User=caliph-panel
Group=caliph-panel
WorkingDirectory=/opt/caliph-panel
EnvironmentFile=/etc/caliph-panel.env
ExecStart=/usr/bin/node /opt/caliph-panel/caliph-server.js
Restart=on-failure
RestartSec=2
NoNewPrivileges=true
PrivateTmp=true
ProtectHome=true
ProtectSystem=strict
ReadWritePaths=/var/lib/caliph-panel
[Install]
WantedBy=multi-user.target
UNIT
cat > /etc/systemd/system/caliph-ssh-ws.service <<'UNIT'
[Unit]
Description=CaliphVPN SSH WebSocket bridge
After=network.target ssh.service
[Service]
Type=simple
User=caliph-panel
Group=caliph-panel
Environment=SSH_WS_PROXY_PORT=18088
ExecStart=/usr/bin/node /opt/caliph-panel/ssh-ws-proxy.js
Restart=on-failure
RestartSec=2
NoNewPrivileges=true
PrivateTmp=true
ProtectHome=true
ProtectSystem=strict
[Install]
WantedBy=multi-user.target
UNIT

# HAProxy exposes the SSH WebSocket bridge only on loopback for Nginx to reach.
install -d -o root -g root -m 0755 /etc/haproxy
cat > /etc/haproxy/haproxy.cfg <<'HAPROXY'
global
    log /dev/log local0
    log /dev/log local1 notice
    daemon
    user haproxy
    group haproxy
    stats socket /run/haproxy/admin.sock mode 660 level admin

defaults
    log global
    mode tcp
    option tcplog
    timeout connect 10s
    timeout client 1h
    timeout server 1h

frontend caliph_ssh_ws_frontend
    bind 127.0.0.1:8080
    default_backend caliph_ssh_ws_backend

backend caliph_ssh_ws_backend
    server caliph_ssh_ws 127.0.0.1:18088 check
HAPROXY
chmod 0644 /etc/haproxy/haproxy.cfg
haproxy -c -f /etc/haproxy/haproxy.cfg
cat > /etc/systemd/system/caliph-openvpn-ws.service <<'UNIT'
[Unit]
Description=CaliphVPN OpenVPN WebSocket bridge
After=network.target openvpn-server@server.service
Requires=openvpn-server@server.service
[Service]
Type=simple
User=caliph-panel
Group=caliph-panel
Environment=OPENVPN_WS_PROXY_PORT=18089
ExecStart=/usr/bin/node /opt/caliph-panel/openvpn-ws-proxy.js
Restart=on-failure
RestartSec=2
NoNewPrivileges=true
PrivateTmp=true
ProtectHome=true
ProtectSystem=strict
[Install]
WantedBy=multi-user.target
UNIT

# Authenticate HTTP proxy users with the same unexpired Linux SSH accounts managed by the panel.
cat > /etc/pam.d/squid <<'PAM'
auth    required pam_unix.so
account required pam_unix.so
PAM
cp -a /etc/squid/squid.conf /etc/squid/squid.conf.caliph-package-default
cat > /etc/squid/squid.conf <<'SQUID'
http_port 0.0.0.0:8880
visible_hostname caliph-vps
forwarded_for delete
via off
auth_param basic program /usr/lib/squid/basic_pam_auth
auth_param basic realm CaliphVPN
acl authenticated proxy_auth REQUIRED
external_acl_type ssh_accounts %LOGIN /usr/lib/squid/ext_unix_group_acl -p -g vpnusers
acl managed_ssh_users external ssh_accounts
acl SSL_ports port 443
acl Safe_ports port 80 443 1024-65535
acl CONNECT method CONNECT
http_access deny !Safe_ports
http_access deny CONNECT !SSL_ports
http_access allow authenticated managed_ssh_users
http_access deny all
SQUID
squid -k parse
# Temporary HTTP site for Let's Encrypt validation.
install -d -m 0755 /var/www/caliph-acme /etc/nginx/sites-available /etc/nginx/sites-enabled
for enabled_site in /etc/nginx/sites-enabled/*; do
  [[ -e $enabled_site ]] || continue
  [[ $(basename "$enabled_site") == default ]] || { echo 'Unexpected Nginx site found; refusing to replace it.' >&2; exit 1; }
  rm -f "$enabled_site"
done
cat > /etc/nginx/sites-available/caliph-vpn <<'NGINX'
server {
    listen 80 default_server;
    server_name _;
    location ^~ /.well-known/acme-challenge/ { root /var/www/caliph-acme; }
    location / { return 404; }
}
NGINX
ln -sfn /etc/nginx/sites-available/caliph-vpn /etc/nginx/sites-enabled/caliph-vpn
nginx -t
systemctl enable --now nginx
systemctl reload nginx
certbot certonly --webroot --webroot-path /var/www/caliph-acme --non-interactive --agree-tos --email "$admin_email" -d "$vpn_domain" -d cdn.disws.shop

# OpenVPN uses a private server certificate and panel-managed username/password accounts.
install -d -m 0755 /etc/openvpn/server
install -o root -g nogroup -m 0640 /dev/null /etc/openvpn/caliph-users
openssl req -x509 -newkey rsa:3072 -nodes -keyout /etc/openvpn/server/server.key -out /etc/openvpn/server/server.crt -days 3650 -subj "/CN=$vpn_domain" -addext "subjectAltName=DNS:$vpn_domain" -addext "extendedKeyUsage=serverAuth" -addext "keyUsage=digitalSignature,keyEncipherment,keyCertSign" -addext "basicConstraints=critical,CA:TRUE"
chmod 0600 /etc/openvpn/server/server.key
cat > /etc/openvpn/server/server.conf <<OVPN
port 1194
proto tcp-server
dev tun
topology subnet
server 10.9.0.0 255.255.255.0
push "redirect-gateway def1"
push "dhcp-option DNS 1.1.1.1"
keepalive 10 120
persist-key
persist-tun
user nobody
group nogroup
script-security 2
auth-user-pass-verify /usr/local/libexec/caliph-openvpn-auth via-file
username-as-common-name
verify-client-cert none
ca /etc/openvpn/server/server.crt
cert /etc/openvpn/server/server.crt
key /etc/openvpn/server/server.key
tls-version-min 1.2
data-ciphers AES-256-GCM:AES-128-GCM:CHACHA20-POLY1305
auth SHA256
status /run/openvpn-server/status.log
verb 3
OVPN
cat > /usr/local/libexec/caliph-openvpn-auth <<'PY'
#!/usr/bin/python3
import hashlib, hmac, sys, time
try:
    with open(sys.argv[1], encoding='utf-8') as f:
        username, password = f.read().splitlines()[:2]
    with open('/etc/openvpn/caliph-users', encoding='utf-8') as f:
        records = [line.rstrip('\n').split(':', 3) for line in f if line.strip()]
    for name, salt, expected, expires in records:
        if name == username and time.time() * 1000 < int(expires):
            actual = hashlib.pbkdf2_hmac('sha256', password.encode(), bytes.fromhex(salt), 200000, 32).hex()
            raise SystemExit(0 if hmac.compare_digest(actual, expected) else 1)
except Exception:
    pass
raise SystemExit(1)
PY
chmod 0755 /usr/local/libexec/caliph-openvpn-auth
cat > /usr/local/sbin/caliph-openvpn-nat <<'NAT'
#!/bin/sh
set -eu
iface=$(/usr/sbin/ip -4 route get 1.1.1.1 | /usr/bin/awk '{for(i=1;i<=NF;i++)if($i=="dev"){print $(i+1);exit}}')
[ -n "$iface" ] || exit 1
/usr/sbin/iptables -t nat -C POSTROUTING -s 10.9.0.0/24 -o "$iface" -j MASQUERADE 2>/dev/null || /usr/sbin/iptables -t nat -A POSTROUTING -s 10.9.0.0/24 -o "$iface" -j MASQUERADE
/usr/sbin/iptables -C FORWARD -i tun0 -o "$iface" -s 10.9.0.0/24 -j ACCEPT 2>/dev/null || /usr/sbin/iptables -A FORWARD -i tun0 -o "$iface" -s 10.9.0.0/24 -j ACCEPT
/usr/sbin/iptables -C FORWARD -i "$iface" -o tun0 -d 10.9.0.0/24 -m conntrack --ctstate RELATED,ESTABLISHED -j ACCEPT 2>/dev/null || /usr/sbin/iptables -A FORWARD -i "$iface" -o tun0 -d 10.9.0.0/24 -m conntrack --ctstate RELATED,ESTABLISHED -j ACCEPT
if /usr/sbin/ufw status | /usr/bin/grep -q 'Status: active'; then /usr/sbin/ufw route allow in on tun0 out on "$iface" from 10.9.0.0/24; fi
NAT
chmod 0755 /usr/local/sbin/caliph-openvpn-nat
cat > /etc/systemd/system/caliph-openvpn-nat.service <<'UNIT'
[Unit]
Description=CaliphVPN OpenVPN forwarding and NAT
After=network-online.target
Wants=network-online.target
Before=openvpn-server@server.service
[Service]
Type=oneshot
ExecStart=/usr/local/sbin/caliph-openvpn-nat
RemainAfterExit=yes
[Install]
WantedBy=multi-user.target
UNIT
systemctl daemon-reload
systemctl enable --now caliph-openvpn-nat.service openvpn-server@server.service

cat > /etc/nginx/sites-available/caliph-vpn <<NGINX
server {
    listen 80 default_server;
    server_name _;
    location ^~ /.well-known/acme-challenge/ { root /var/www/caliph-acme; }
    location = /panel { return 301 https://$vpn_domain/panel/; }
    location ^~ /panel/ { return 301 https://$vpn_domain\$request_uri; }
    location ^~ /vless-grpc/ { grpc_pass grpc://127.0.0.1:24456; grpc_set_header Host \$host; }
    location ^~ /vmess-grpc/ { grpc_pass grpc://127.0.0.1:31234; grpc_set_header Host \$host; }
    location ^~ /trojan-grpc/ { grpc_pass grpc://127.0.0.1:33456; grpc_set_header Host \$host; }
    location ^~ /ss-grpc/ { grpc_pass grpc://127.0.0.1:30310; grpc_set_header Host \$host; }
    location ^~ /vless { proxy_pass http://127.0.0.1:14016; include /etc/nginx/proxy_params; proxy_http_version 1.1; proxy_set_header Upgrade \$http_upgrade; proxy_set_header Connection "upgrade"; proxy_buffering off; }
    location ^~ /vmess { proxy_pass http://127.0.0.1:23456; include /etc/nginx/proxy_params; proxy_http_version 1.1; proxy_set_header Upgrade \$http_upgrade; proxy_set_header Connection "upgrade"; proxy_buffering off; }
    location ^~ /trojan-ws { proxy_pass http://127.0.0.1:25432; include /etc/nginx/proxy_params; proxy_http_version 1.1; proxy_set_header Upgrade \$http_upgrade; proxy_set_header Connection "upgrade"; proxy_buffering off; }
    location ^~ /ss-ws { proxy_pass http://127.0.0.1:30300; include /etc/nginx/proxy_params; proxy_http_version 1.1; proxy_set_header Upgrade \$http_upgrade; proxy_set_header Connection "upgrade"; proxy_buffering off; }
    location ^~ /ss2022-ws/ { proxy_pass http://127.0.0.1:\$caliph_ss2022_ws_port; include /etc/nginx/proxy_params; proxy_http_version 1.1; proxy_set_header Upgrade \$http_upgrade; proxy_set_header Connection "upgrade"; proxy_buffering off; }
    location ^~ /ovpnws/ { proxy_pass http://127.0.0.1:18089; proxy_http_version 1.1; proxy_set_header Upgrade \$http_upgrade; proxy_set_header Connection "upgrade"; proxy_set_header Host \$host; proxy_read_timeout 1h; proxy_buffering off; }
    location /ssh-ws {
        proxy_pass http://127.0.0.1:8080;
        proxy_http_version 1.1;
        proxy_set_header Upgrade \$http_upgrade;
        proxy_set_header Connection "upgrade";
        proxy_set_header Host \$host;
        proxy_read_timeout 1h;
        proxy_buffering off;
    }
    location / {
        proxy_pass http://127.0.0.1:18088;
        proxy_http_version 1.1;
        proxy_set_header Host \$http_host;
        proxy_set_header Upgrade \$http_upgrade;
        proxy_set_header Connection "upgrade";
        proxy_read_timeout 1h;
        proxy_buffering off;
    }
}
server {
    listen 443 ssl http2 default_server;
    server_name _;
    ssl_certificate /etc/letsencrypt/live/$vpn_domain/fullchain.pem;
    ssl_certificate_key /etc/letsencrypt/live/$vpn_domain/privkey.pem;
    ssl_protocols TLSv1.2 TLSv1.3;
    location = /panel { return 301 https://$vpn_domain/panel/; }
    location ^~ /panel/ {
        proxy_pass http://127.0.0.1:3000;
        proxy_http_version 1.1;
        proxy_set_header Host \$host;
        proxy_set_header X-Real-IP \$remote_addr;
        proxy_set_header X-Forwarded-For \$proxy_add_x_forwarded_for;
        proxy_set_header X-Forwarded-Proto https;
    }
    location ^~ /vless-grpc/ { grpc_pass grpc://127.0.0.1:24456; grpc_set_header Host \$host; }
    location ^~ /vmess-grpc/ { grpc_pass grpc://127.0.0.1:31234; grpc_set_header Host \$host; }
    location ^~ /trojan-grpc/ { grpc_pass grpc://127.0.0.1:33456; grpc_set_header Host \$host; }
    location ^~ /ss-grpc/ { grpc_pass grpc://127.0.0.1:30310; grpc_set_header Host \$host; }
    location ^~ /vless { proxy_pass http://127.0.0.1:14016; include /etc/nginx/proxy_params; proxy_http_version 1.1; proxy_set_header Upgrade \$http_upgrade; proxy_set_header Connection "upgrade"; proxy_buffering off; }
    location ^~ /vmess { proxy_pass http://127.0.0.1:23456; include /etc/nginx/proxy_params; proxy_http_version 1.1; proxy_set_header Upgrade \$http_upgrade; proxy_set_header Connection "upgrade"; proxy_buffering off; }
    location ^~ /trojan-ws { proxy_pass http://127.0.0.1:25432; include /etc/nginx/proxy_params; proxy_http_version 1.1; proxy_set_header Upgrade \$http_upgrade; proxy_set_header Connection "upgrade"; proxy_buffering off; }
    location ^~ /ss-ws { proxy_pass http://127.0.0.1:30300; include /etc/nginx/proxy_params; proxy_http_version 1.1; proxy_set_header Upgrade \$http_upgrade; proxy_set_header Connection "upgrade"; proxy_buffering off; }
    location ^~ /ss2022-ws/ { proxy_pass http://127.0.0.1:\$caliph_ss2022_ws_port; include /etc/nginx/proxy_params; proxy_http_version 1.1; proxy_set_header Upgrade \$http_upgrade; proxy_set_header Connection "upgrade"; proxy_buffering off; }
    location ^~ /ovpnws/ { proxy_pass http://127.0.0.1:18089; proxy_http_version 1.1; proxy_set_header Upgrade \$http_upgrade; proxy_set_header Connection "upgrade"; proxy_set_header Host \$host; proxy_read_timeout 1h; proxy_buffering off; }
    location /ssh-ws {
        proxy_pass http://127.0.0.1:8080;
        proxy_http_version 1.1;
        proxy_set_header Upgrade \$http_upgrade;
        proxy_set_header Connection "upgrade";
        proxy_set_header Host \$host;
        proxy_read_timeout 1h;
        proxy_buffering off;
    }
    location / {
        proxy_pass http://127.0.0.1:18088;
        proxy_http_version 1.1;
        proxy_set_header Host \$http_host;
        proxy_set_header Upgrade \$http_upgrade;
        proxy_set_header Connection "upgrade";
        proxy_read_timeout 1h;
        proxy_buffering off;
    }
}
server {
    listen 81 default_server;
    server_name _;
    location / { default_type text/plain; return 200 "CaliphVPN Nginx is running\\n"; }
}
NGINX
install -d -o root -g root -m 0755 /etc/nginx/streams-enabled
python3 - <<'PY'
from pathlib import Path
conf=Path('/etc/nginx/nginx.conf')
text=conf.read_text()
if 'include /etc/nginx/modules-enabled/*.conf;' not in text and 'load_module /usr/lib/nginx/modules/ngx_stream_module.so;' not in text:
    if not Path('/usr/lib/nginx/modules/ngx_stream_module.so').exists():
        raise SystemExit('Nginx stream module is unavailable.')
    text='load_module /usr/lib/nginx/modules/ngx_stream_module.so;\n'+text
if 'include /etc/nginx/streams-enabled/*.conf;' not in text:
    text=text.rstrip()+"\n\nstream {\n    include /etc/nginx/streams-enabled/*.conf;\n}\n"
    conf.write_text(text)
Path('/etc/nginx/streams-enabled/caliph-ss2022.conf').write_text('''map $ssl_preread_server_name $caliph_ss2022_reality_backend {
    default 127.0.0.1:8081;
}

server {
    listen 0.0.0.0:8082;
    proxy_pass $caliph_ss2022_reality_backend;
    ssl_preread on;
    proxy_timeout 1h;
}
''')
PY
cat > /etc/nginx/conf.d/caliph-ss2022-map.conf <<'MAP'
map $uri $caliph_ss2022_ws_port {
    default 30399;
}
MAP
nginx -t
systemctl reload nginx

# Create the combined PEM expected by stunnel and keep it current after renewals.
install -d -m 0755 /etc/stunnel
cat /etc/letsencrypt/live/$vpn_domain/fullchain.pem /etc/letsencrypt/live/$vpn_domain/privkey.pem > /etc/stunnel/caliph-ssh.pem
chmod 0600 /etc/stunnel/caliph-ssh.pem
cat > /etc/stunnel/caliph-ssh.conf <<'STUNNEL'
foreground = yes
pid = /run/stunnel-caliph.pid
cert = /etc/stunnel/caliph-ssh.pem
[ssh-222]
accept = 0.0.0.0:222
connect = 127.0.0.1:22
[ssh-777]
accept = 0.0.0.0:777
connect = 127.0.0.1:22
STUNNEL
cat > /etc/systemd/system/caliph-stunnel.service <<'UNIT'
[Unit]
Description=CaliphVPN TLS-wrapped SSH ports
After=network.target ssh.service
[Service]
Type=simple
ExecStart=/usr/bin/stunnel4 /etc/stunnel/caliph-ssh.conf
Restart=on-failure
RestartSec=2
[Install]
WantedBy=multi-user.target
UNIT

cat > /etc/systemd/system/badvpn-udpgw@.service <<'UNIT'
[Unit]
Description=BadVPN UDP gateway on local port %i
After=network.target
[Service]
Type=simple
ExecStart=/usr/local/sbin/badvpn-udpgw --listen-addr 127.0.0.1:%i --max-clients 500
Restart=on-failure
RestartSec=2
[Install]
WantedBy=multi-user.target
UNIT

# Keep the game's native UDP/443 listener separate from Nginx TCP/443.
install -m 0755 "$work_dir/payload/sync-xray-gaming.py" /usr/local/sbin/sync-xray-gaming.py
cat > /etc/systemd/system/xray-gaming.service <<'UNIT'
[Unit]
Description=CaliphVPN Shadowsocks UDP gaming listener
After=network-online.target
Wants=network-online.target
[Service]
Type=simple
User=root
ExecStart=/usr/local/bin/xray run -config /etc/xray/xray-gaming.json
Restart=on-failure
RestartSec=2
LimitNOFILE=65535
NoNewPrivileges=true
[Install]
WantedBy=multi-user.target
UNIT
cat > /etc/systemd/system/xray-gaming-sync.service <<'UNIT'
[Unit]
Description=Sync Shadowsocks gaming listener accounts
[Service]
Type=oneshot
ExecStart=/usr/local/sbin/sync-xray-gaming.py
UNIT
cat > /etc/systemd/system/xray-gaming-sync.path <<'UNIT'
[Unit]
Description=Watch Xray account changes for gaming route
[Path]
PathChanged=/etc/xray/config.json
Unit=xray-gaming-sync.service
[Install]
WantedBy=multi-user.target
UNIT

# Renew TLS certificates and reload consumers.
install -d -m 0755 /etc/letsencrypt/renewal-hooks/deploy
cat > /etc/letsencrypt/renewal-hooks/deploy/50-caliph-vpn <<HOOK
#!/usr/bin/env bash
set -euo pipefail
[[ \${RENEWED_LINEAGE:-} == /etc/letsencrypt/live/$vpn_domain ]] || exit 0
tmp=\$(mktemp /etc/stunnel/caliph-ssh.pem.XXXXXX)
cat "\$RENEWED_LINEAGE/fullchain.pem" "\$RENEWED_LINEAGE/privkey.pem" > "\$tmp"
chmod 0600 "\$tmp"
mv "\$tmp" /etc/stunnel/caliph-ssh.pem
systemctl reload nginx
systemctl try-restart caliph-stunnel.service
HOOK
chmod 0755 /etc/letsencrypt/renewal-hooks/deploy/50-caliph-vpn

hy_arch=$(dpkg --print-architecture)
case "$hy_arch" in
  amd64) hy_asset='hysteria-linux-amd64'; hy_sha='8c7a68a906998b747a0db87586e364f995fbfddb95693ae6e2fdb68a6e920d3e' ;;
  arm64) hy_asset='hysteria-linux-arm64'; hy_sha='c8dc653c3ba0a28d29a26b8fa52d2086f27c0927afddce95c09965e7174e78b0' ;;
  *) echo "Hysteria 2 is unavailable for architecture $hy_arch." >&2; exit 1 ;;
esac
curl -fsSL "https://github.com/HyNetworks/hysteria/releases/download/app/v2.12.3/$hy_asset" -o "$work_dir/$hy_asset"
echo "$hy_sha  $work_dir/$hy_asset" | sha256sum -c -
install -o root -g root -m 0755 "$work_dir/$hy_asset" /usr/local/bin/hysteria
install -d -o root -g root -m 0700 /etc/hysteria
cat > /etc/hysteria/config.yaml <<HY2
listen: 0.0.0.0:80
tls:
  cert: /etc/letsencrypt/live/$vpn_domain/fullchain.pem
  key: /etc/letsencrypt/live/$vpn_domain/privkey.pem
  sniGuard: disable
auth:
  type: userpass
  userpass:
    __not_configured__: disabled-until-panel-adds-account
disableUDP: false
HY2
chmod 0600 /etc/hysteria/config.yaml
cat > /etc/systemd/system/hysteria-server.service <<'UNIT'
[Unit]
Description=Hysteria 2 UDP proxy service
After=network-online.target
Wants=network-online.target
[Service]
Type=simple
User=root
ExecStart=/usr/local/bin/hysteria server -c /etc/hysteria/config.yaml
Restart=on-failure
RestartSec=2
LimitNOFILE=65535
NoNewPrivileges=true
PrivateTmp=true
[Install]
WantedBy=multi-user.target
UNIT

systemctl daemon-reload
systemctl enable xray.service
systemctl restart xray.service
/usr/local/sbin/sync-xray-gaming.py
systemctl enable --now xray-gaming.service xray-gaming-sync.path
systemctl enable --now hysteria-server.service caliph-account-manager.service caliph-panel.service caliph-ssh-ws.service caliph-stunnel.service caliph-openvpn-ws.service squid.service haproxy.service
for port in 7100 7200 7300 7400 7500 7600 7700 7800 7900; do systemctl enable --now "badvpn-udpgw@$port.service"; done
systemctl start xray-gaming-sync.service

# Add host-firewall rules only if UFW is already active; never enable it automatically.
if command -v ufw >/dev/null && ufw status | grep -q 'Status: active'; then
  for rule in '22/tcp' '1194/tcp' '8082/tcp' '80/tcp' '80/udp' '81/tcp' '222/tcp' '443/tcp' '443/udp' '777/tcp' '8880/tcp'; do ufw allow "$rule"; done
fi

for service in nginx xray caliph-account-manager caliph-panel caliph-ssh-ws haproxy caliph-stunnel caliph-openvpn-ws squid xray-gaming caliph-openvpn-nat openvpn-server@server; do
  systemctl is-active --quiet "$service.service" || { systemctl --no-pager --full status "$service.service"; exit 1; }
done
nginx -t
/usr/local/bin/xray run -test -config /etc/xray/config.json
/usr/local/bin/xray run -test -config /etc/xray/xray-gaming.json

echo
printf 'CaliphVPN installation is ready.\n'
printf 'Panel: https://%s/panel/\n' "$vpn_domain"
printf 'Ports: TCP 22, 80, 81, 222, 443, 777, 8082, 8880; UDP 80 (Hysteria 2) and UDP 443 (Shadowsocks gaming).\n'
printf 'Allow those same ports in the VPS provider firewall. BadVPN gateways listen locally on 7100-7900.\n'
printf 'The panel is using the username and password you entered.\n'
exit 0
__CALIPH_PAYLOAD_BELOW__
H4sIAHDz72oAA+y955bjSLIwdn/3OXoHzHxzh+SlA73p5bTovffV07cbBEASJAiAAEiQrOYe/dID
SA+j/3qU70mUBpamilXTM7uSpma3CZMZmRkRGS4jE4Hgf/zpfyRJJhIJAv6Cv8tffBOKhRORRCIU
i5MEKB4lw/9BxP78rv3Hf+wUlZJBV/4onMvB/b/kLxCUKIHl/1QueJj+kXgiHgb0D5HRROJv+v8V
f4GgchRo/0Gmjv4FteGERUA6/uA2AD7i8fhd+kdDkRiifygWjYZikP6RUDTyH8Qfpskjf/8/p///
+Cm4U+TgjBOCrLAnpKO6FIXIB24jibJKrBRRMK5FxbhSdjNJFmlWMZ+o7Eaaczz74UO/Pezli0SG
cAVZlQ5CvgrSojDnFgEIzPWhnG1evLbzHi6jceqSECVWcGNwPoIVaJEBBTKunTr3J10eglKIJSUw
PJv+QIC/DcUJACysH+BFinHjl54PnDATdwID3gnsQXW7OdBXYi7KBLoAlWDNwIJV3S69qOLyEZ+/
eBBY+x83R3VwWYAAVaRFHvQkA0ajLClG1BSRXiuuq4qgJ4Siym5bbYA0lwdXjZARknR5fERLFGB/
QSt6lzkFPcMDlClOYYn+UQFAigcOAAH/KirACdG3GifG7KwPLljVhKIBTAmiCsYM7gIuzwea51hB
VQBG9CK4TwqrQmhw9M9nD36mF9URArqmP9C7JO5UFoCx+CEg7wT3ZxdiKQXyFCeBui5UEF4AoPAn
FED/ub74rnBl+1MBvTIDecf6CJqS1J3MfgVwpJ35cMnSa3TtCSgqA94FFIkHmMGkA711KTLtQoMH
dEadSJsNXuMzL+54BpVmWJWVAT+yhLpkiVGnT1Q7+yhBMYwMBom4Z1joEDzAPytAtnXhJvGDr5wE
kIKa+4z+DXACwx7cqDcewkuEvuAO6uwGCn9+duG6rrQFBCAK8UmaiEYj8MZgubST324g0SJmmng2
qZg2yAeACayqifIawtoxkut8/vKB5RUdP/aeffmApy+4Bp0UFwgi+OXZPYu6olEyxIHrDKCaMyht
wrD3zgWwYRYAY7aPaC6zLCNuIHvYOw86dv6AZj/LGPOb2W0kxY275SMgcgU1E4ZCQoFMQik0x2VK
FBgOxLbrdyBRVPmIh2aJFiiIHhAsOivhRwGZBaIFzVu9T2kH8ila5fa3pwScDQriNlrl4Sg5xY+L
wxu/f7vj4OR4aULYEGmXmQor7zmadX3xgO6BaYI6BrtIOoCBQeD20ldtXM0F0vOBPdCspBIlINVb
olqCVCvKsijj2hIFhP+c8SHJL8qUfASDNrRAYLOGkCS3JLNz7pCx99YPRqvs5ugxlvY+guHkjKUP
wFwSlcCcXm5Exg2bIMU4CTqEKQfeMIh88I1Lcz1AQZ10mgzkr1snG5CCUHrcFV68SFM8ohnqEpRh
OwERSmUVJMP8mP9cNhTcFWcvSzIsWGF3bPTDXQfD3Qk8J6zdZiOe29rAjQFgOQi43rxlZdnz2R8K
k2T6C8KszEo8RbMWRB8Bp4LnwwM8C8QfsJbQ+G9yoEMo/y8f/tXGzd9/r/4Z/h9gd05aAolEg5mu
+jeUQC1YGczQH9DGy/Z/OB6KxXT/LxELx8LA/o9FYuTf9v9f8efaATkCjFOOVl0foapXgKWoZGQW
6COZdbsEKIvmCrBPgcVw8Rg8Ac8lSl1evICPwBtaPkqqePEOP3R5jMaeFYnShD5wQs+XJZccz3zV
RZJVQUHmbQe2aogr4LkEsvl8e9gafG1mW9lysfe1387Xi4Pv311BIMwM9sa8bjA3hGQOGotzBPaO
62KUBBiTBWrDgrLATBQywf/+TPlPX+A/pD8V+Or/8hz2RULnX4JGDcPOUTICqxF9YFl/du03cFQ+
157Hv6osriigYhym3Rdz1PrEHBwl1gYlEAiYsB01w2Q4jGrPdwJQ+iIwf4FIB/LcR8kLxccJQPl4
njFoOWOSwCrxjIr4DOWahso16fKp3IYFCiYdh0zuA+qFE9OfXRInASvG8fPl7PnIzd1ygIVGg0dd
yqJG6Hf4BZh36k75KZMh9bfIvHCjN1Brff8u6+rs+/dvvzyDnp2JOQXMC+abJwAYduP2eD5ihUkY
JfXnZ2vYSB8NdYq54T+eZ9D8TxdEDEC1jl4DjnF5vn//DJwWESg6124G0L4DFxQDdB34ZSh2A80W
wKQzkTm6vgDznuZ3DKtg8I7RuKrCHrAeQwCXAVKKpVVgx+rEJGB54DvYuotZk9E7eqPzH69p5jI9
eI5x+T67/ELZ5YOFv/ieL+h3dmAM4j8D8P/rrxf40/2o4O+KN+ixhufaSwLEm+LoMnuQOPlYoIBx
BYa6Yw22YhCbWs8RYiHpf2rtNjMw/TilxAnQJvMyAOHMP6zyFzjM6ujCLREbILKJGQt9OuiezXfQ
oAJo/MgAQ0QdDvIIBvJqjRuPN2SOnAmoYrXf7oOhCgs4Vh6YLm7SFyLto6JUccPRY2QzQpvWB204
HzBJ2QywR6NRc5TAdoXiLgAuEJVgYc/HuQKMYPAIEQj8+p5llt7JCjS/VWAcnQ1CQissA+t4XQEk
nfzqRnLB+sheheY3ggHL4T48w06cURPIRrZewxfouczCrlgvUJ9sg9tJDMDKBAg4t86Kiuf5AwFp
k5XBU0Aa9Gu9/f7duAzwrLBQl7+FYyR5m9UBnx+OJo9DdxYS5wOBBzw7QhmGaN2kJCTC7LLtS2AD
nkqZ3z5Lvs9fvngMPMEBWYIPggNeuFuXjYQ4J6yBwGFQ37//ZAcbWFKKmwqo4BqM5fbspwLGY10G
/BT8b/dnINIp//zLc/LsN6+j4DrkT34xH0TAg2SKmjmfGNeh8NnzS5AzW9lxDGrhEfTRMgvdWw54
swE8fSBDA1aRFRbAQlOCVb5SqucfGfRGELXL+VNEhRg7LDyJYKwDTCTsFkLwGJ9r9pjBuPK60i6v
hRfYPCIEQicodtFQYQfkBg164RwEhIyrUQyDqkFAOjmAADJ0H2Ay85FdC3p+/RWQ4nPW/4RVLNSw
obgvFE4CHWtgVWHB8NRX8QodV02UGR2ZNxtEyvPXX22Cqk/N2aqgssBqcOOHoCbHeAwmMbvmDQLu
iJwznpsd+/49B1xfAHEuixvzlc81oxQ2HnV59LkFdGIkfGcU9lgf7Oc9RsHTDEXxdLYPSDtl6aaA
HCAMQ2on02wGyQuKMSWNZQj5sNIw2AK/yNT67ZbOfxiCqS3kT78LQF8AaQMmlRu4rWzmN0i431Xi
y3/9Dx0h8LHHE1iJnOCGoRlzhqP4pGOG68aXEUnKuC8eAC39xWyOA23pMh3MNGqBEB5A7qoy5tSl
26XbgAqirx82bBciRrgUiJKLZrBEMe0sxPtG5NR46vGASion7NiPOM4KOf2q0EfjiRHhylw++P79
+XxVKqCH7TI2ol7BRnKTyvx2+QLyNrY1Pz1zTBqLHx8FcVZl0qSP3QCbKm3N8XP6JgT+EsJj9fSZ
/enZmHdpk+uvATxvWHUpMmkXvaTA/8KkXxL5YyhCxly+B+pDzrboKUFKmkTzQBJiykDySc7Z9S2P
WKPA7gmoFHUGIJYock788iydzVD5N0uTYUayE+VKiAAGFGUViDrfzJP5zS45/PrNDIkRKIowOEO9
XmnXrEpsRNAqeHFXCCgETQmWRAdGDCEKNGtXv2Cqg8l67MjcHsjpOpD0jnY/XUoDmy+kTxwdQgDI
cZchIXS7Me1yXTZUAX3O6PPS7q6NOq2v/WJvBDy1SrsP/TSaEYARpWhKQFmKkgkTWGsNUWPlPJCR
SCpcogopB/enTOA55AslyfMvHventO6MfbEugc4gffHQ2Xjj+fR7wONFnhtw1+IRU5XYOn5HBsNw
FysTS1ACMh5aD7giSa+YbVQHUzvuNQVYPJnPLjBTiV92Mkf8gkXSVzyer5ryFa2mPQO8wiAfw86p
Ha8SETKSSn10ffnowKwNlqLwwE9mIeG+4s59RR27gK9X/DqjgAcNRN1lO6FwIkCC/0LpJJkMwQYv
iNkXOKcNphMCIKAIZizkc7TUAXj92RhyB4woE4Xuohe98xkciJ5HrOeKwGW+6Tz2yzOcJOfAL882
apy/+QBnyGqVyWAZZIYyg/7gwofEvWHLxz0+0DR05r8ZfKspQR3sN+SAWkNCIgE0f9eauUdcgxN0
P+6jHSZUABDmR0R1rHy/QWz//Msz7tr5ZwJdgiGdP34za1+VBlBAUYs4JlLMmhcKC1d/Bkow/c2p
9DTFQO03H15nSrtMwEDIAoBp3COfITrTzrUmQydZwhoBnvHUmo34HxHcZ5+iggFs+iYkfS0q7dJA
A5pivYCOVVpH1vnsuzUiHRWvD8uGs3/J2GRKgy0AJxD0Atzi7riM6WDVADyupedw9coHnG4VYEXT
AsAXlUVFnKsBWtyko9GIy3cAnAf0N2bBFjSv058Bq3wBozNke/pK2hszCJbFV18AZj1nOJltjOo6
u675ETwEk8zn0pnekB4Y4QSJsE1C0RH+qL9CJvdXiKVXRJFRwSbIgOZygtFDT0RoCZ+fL+WqLXIn
LDjhgEJ3ASboZBcgLgPwhYn3WzUxDRU/8KJnPHsBQq+O2hzAdR2MNsue9cJ/beBRIRsuL0o6R5Fj
gSxFNjkLV/cVpIPN8Xmu1LP5ytDEaWHH87bWbwJ0jv0aqvO9A7TZXYBJJb+khAXLZGxdB76LiZrv
3y/7Ad46EeNbsAIrA95ksF+hIEuBmx+N5V00nLCOVPzMaNWsCqBiTwRFlxyFgHFg66gHh4AsC06l
VIga+Hvh+3h85vpYxnpqD9LoQWGeNTyjvLjZcCocCpq92FRx9MbzfDOug1fhzOHgCE8adipgj/WI
erzPqoKKQGMcXSyAJfkRhnlvL2F+xkuYxgqmtYBprV9CC1qVj883+30RVMI9sCHs4yUWUJwLgLIT
4NkeV7OY12QZz0d7gQs+dLKOfawo1wRNXhQAVWHoG7+9WMIESGBhehAM38LitsXz89Wo70LQF0HR
GqgdAjAWgBXEep6dSDQw8iL5MQf/Ido/QqQ3j+mSgODeLqkyGThDPbDpzYVEegYFaDPcCbNLiBeo
j+F5bKbZC41cMMYrLd1lI6PNH8xIOh/IgA/sTuYvz2wAOuLUgj1/JGSR56H209c00sAWlM3X3zxn
XJU9f7AvZoCuq2wfhXEuFgcsPxg7kzdWB4CHygoq7DqyW0DXrUpfPLb1AKcZPFgCN7LBCbuDufJF
UDzUF0cC6xQrcogj9BnbkoAZosyqqGMwFAWjtQHDdvoJxt6Q1HfBmK353IyVzY4q20Centt66/kt
HIt9/x78/Lv8u/A7+cWMtpkF7oTP+pXLEODLqFrI4k6Cy3TG0oeJKbRydcE5qDSw/BHz+DG7OCtf
8hp8blRoQqm8sJcH9/AfzHxLJ8E+QiFzAY1eGqT9/MX3DdrEVnQF3hlDP/8ufLN3BdcFnIf6UXT5
MAUd7VnS7cYQGBbOCWf3dAa+WndoS6wARuh2Rux/wMIDBDzqtK6WHm6uIPgAACXz+cvHu+sIL04w
k4+x4X/JxUbQ9xYP43d3OVh//f372wP9l4i4Xjywove28dxzey/w6Qzj2/GhW1MUr2bw8n5ApgRG
3OTAsBU3cMYDqqjHgFxL9uDy+EAPlkZZabZm5mE0A83gHoTlC6NUCl8kjJa2w7G46wrQR0hF7J7Y
uA9Xh2347iHxi26Hp10ez9muLLAjIGIeNUx/fTaixi4tfbgcSNq1BNLWSEOIopoWREOE3Af85Xpx
rgJlh8xRYXMq+MTZHLjCunj7UXPGaIcIX00b2MLlsgughX3Zxd6lF5ZebI2AGjsFcBccqV0QW6kV
8Gnm+fzOeXnV43DUF4/eXifCizc4chiORf5A5NBc2wMO+GN4uL++Z+DAIU3vzNBrgBDILQgZM0QB
mmjPViytwgiuYjZnLD4hA8B4GPj6VRDVr9iA3IGufv2acTGcgvxiP2iO43FOjR+IBMXIHnM5F4ye
jZCMFSIATgevpJ9pVlbT9qhwZdofFHvV7Nd8sTf4/t3tdFsv9gwEaJhE/+nW0/Q39BD4ZgorIDET
5Lk9G/zl+YUY9Dk4B1YmUIOcEJDYzTePDyDodvfqxemrvYPx8evewafv7B2M64Dqet8Ap5V3lMyk
DXq4zj5qpy7Tz1A1pV0GCV0+4+qMJIjxHohIagOkNCu7fNZ12lqosc/t89mntzIsdHBw6vzxWmou
dXY00qaO1AaYBQ849jjF93XnxGjAj2NQdqPbytyQJP4IbP4tkpHgN0ChF3A5Spe+frjnyeV5dtoj
uKguZfRskfMVCKMLYScQS17bwfjgjUNu34WL8mkdIFF+xs1OOSUgLOKQgU7A2Glw6bEPmw8BUYRE
ppF05AB0A3vAyGMtSB8vvAROQda1Idg4vOtEh03MjihZBwkLmPL0CnDiro1p7+SXG8M1ZsM1IAjH
NI9dft7lew0WDgC67BbvBZDdFZCbzd6wrZF3BOta/tEFqLMDwUNB2Ukwkm3LH8M9RRlk0BmYG9ni
SB5ZeZI20x0MkQ3A/HJosBZb7WJr4PKYrqZux6G5BSxlNaAzC3rgfqZ4XtQqFD+HMwZ72z4689sz
DIHBVLiMC0h+uGpd1LPO3GYCQUAE6ABMTbl8B1ADlvZmDhDj1xYyfOn5LRYK/1eIDEc9dACGwWXx
6NYx0WO3OxamTokiwVPyAi69wAg2boQVAGXccAUKosTIlrMlLSDwH3UpAWuBGu4LGfUsrvVogg13
d0viYD1KbUxbLj6oigPruqzCWtBGFtxL3MPFzXy+azfUnsfqupXfdzORD1q5aKYvPocvbAk7QAK1
AmfuhlMUvK/JGX6ydZ706SvYCOZFOpq9nBiPkwgPf+8H+Df8u8j/13n1h6T9m38v5//HouFE1Nz/
H4qj/b/x0N/7f/+SP2f+v5mAz4hA8uyBv42tNbeZh/5iTr/vB+0cMBoDqhFuuLTK6A9gAIHlN3aw
+B68UMB7qL4v6/j1F6AIXGVpcBtOvS4EX/l5+A6Um6FxWYXw/Qo2D7Q3BbP2bC9ZmErqV7ZA4LIR
awxA0WR06G7QbZgOc2nl5xtVoIf1PJg3Jcmgpe2MLojtNTvZVrHxNVdtFb522tCVgokWHh8zw/sm
YMIy6JHI71lHtULua6naKIKGAkGorYNmIAGPCw7LkdrsSH3G0D13c52ZmZHijXBnlP/IzAKSTC02
lNu1EoHxRPFfN2gLIzHONmCToAB7YGn3t3yvmB0UiUE21ygS1RLRag+I4qTaH/TN+IAb+NnV1qBY
LvaITq/azPamBHDXiOxw0K62AIAmwLUP+kDEoDgZIBCtYaPhM4PbF493ACB85MP+M762IkkXxbHF
xFy/MLxms3PGG6JQLGWHjQFB+oatandYRLFFn2WIwwyPD1B72/CkQlhfOWEuWmEflG0GyECL/G4j
ZH7DvwEIBCW4ChywkwxUurIN4MrqmDTTx7KFApFvN4bNFgGKoxEgkpuhmM8YqI9h5zB3H8ynLzA4
8/mzayd93cwkGK3WBwjMk89AjmjCreeAeUHvwYTZU7z91RfPGwYK99NnfkO76vVB4t5Zo/z22ih/
ecZVzuDKGtP5m43pXC8wHdKdX428EZjajKluYzwf2vzgZAYPRCq0mg1nsm1zETNo9CwwVln3z/1i
o5gfEBhGqdduXjRJjCvFXhFlbFue6VfocX41HHnXz3gzv+dTAIHBvHSrZc/zzf7cCOlGwvZILE5f
3sm8S5/LuPOAqkB4DYh2j+gVO41svgh5v30DaRhHHmKUbQyLffcn3ydIY+RC3RuU7+YADBcG7dUx
B+DYJlZoVltfO9l+f9zuFb7m4tFP9pzsl4vaMrWt0evJES9UxTtfPuhZxGahfrHfr7ahhAccBkT0
T9cQhgCBrWyzCNcU7ENy2vBNbK1jxBK8uOAEwswdtmkiCKECA+9YkcFlgCVOe8AUxrILlnBbAXcc
i3A7mwcifwEDnno0PxT2IIlq39+mwPUqI+AC17Qe2e92vYfNivlc7GfTN/EBDXSE67DAR8eON+xB
B5CSAwrGres44FjDgKflbik27zYvCgKLYLpxwtmP2FUIdB6c32jjt8uIh6oZQJUBTmNyQ+dPuXRt
jZ1OelyLgDlPDAH9OSC6fVCHk56Pyk0XW0HeL40Hgz1g5ZbDauDLY1QxvXLYWeCUG8+RP+vysRBp
PEvJRsdh4gVCJ/CJz2Zh0+u+LHvHC1dRBgecEnJAXDv4Wd8lCJB8iQ68VI4zLbHxItuXJc1eIb/b
vpkLpUOjeJrJJzekLMf4HKoX6X6fkW5uaXwkh01tgiUwMiiqLcL9Xkb3ENlWgTCshAyJblc7ngNi
F/TbtnT1m/UUGM0aqAlkDNByuSkYARD2FM87tkDCoKJz7MbcecYBpLQt+OgzxpW2I+18Cc8Id74A
8yJQagG+gXlr4U5f/gPGxz0s2xSd68fizLHClr6lYK7wYMSO76PBEXJ+ExIe4Dgzov2DMXE1TrjF
Adml5kDNfVNAzn/SBa7pU3jSxmuLVp+cfGOWMEbwyYHPtMW1tq6gZTSojmbG/ksERVfFM7TRCW/8
cewaMGe0VdKx1e/mVgM9TmvtSp1ZoVprL6tq7i5E2HEq5vxSFGEukmBGbGEh29rqnX3jeDXxzvq8
Efc398FG/uf/9n9GwgS9pGTAdKys6AdOUbKKj7uhCB45p0bDV/tv8Ug937/ji/s7cYuv7MDVEyOc
hDdIBRP8TfwbC6W3UQ8MTYqDO+t/zOos8vgzyMgEGgp0El+CXrq+fzeudwJyAMwsUQKlu+q5I4aP
jQ1VJxaNjYECQKDwjxD457cQCgI5cZcDVNE4BtDDQB9FaEuRZ4km8I90E3/GqhrLCkQI0RCDwfoO
d+nsA55TVXecMuYeIttD6OrjDmIkYl663t1QhOVBF/S8qFbV3M9yxSbGAG2tgKHa7v4Rc9z+Folf
Dh6m3YMGJMJw+kwkxCD3gvJAyQNcM4o12menMgZD8O0kiKu0jKcjvoPcogn258a9x44sXaqmb3gz
4egdb8ZnTvg0nhnOrePns43foRz8/v1SqBm8b/gt1gSQ7GkTCN8vZb69kvd2J+vNoLHxmthJhCoS
AAQBYd/HtVHBQNqVrDZXiV2uV5F0swVoWjlpMRxWC27PZYuXZtKnB71R4JF9vnOmhnWgARLZtyCG
knc44pHxWurKkIEdDloIegCVlZ0RwH9pzgOct4p6lfnw0eZM6eiZxMhUHvSdm6PUE/fVtmHwzgN3
4wpAVEgAFyrwH60dWml9h5ZDzttQBfoITyloS/BOcW93LFC9z2dTd+A1SR3J6G0AP8MjuKNHVF6x
b0DE9fSHL1U0ApY/Vg2hBDzgdwKJ2nHj3nt+ymSiv/7qlNX4zUviWt+CYxxI6MbV4SEj8KBCjyHB
7VD1Ub8IdtDoO7SAPnNxawYyfWgZuCqgvUxs2oFaxysP3gC8Y1035wQmuOKmfEtTSnJCv5IFfJNx
zBwgjmRqg4MLw16jDxxMetlBz9xwd1wa5V35OKNLLrjnywCFk14c6S4u+MhvhpLuWPq+ncxlvplm
TDoIZhI+PW7Yq+bFjSQKrGA/NcIDc2xvltBTOs//6y/Py3M6SQY/gUmJ+m9JGc/5f7wK/5uPni8y
Oj3S33Ro33Dez410Xz3j6xvOtrqBKUgdC1VvTBC6ibbzGSjpjLnTWY8Kf/pEObS1VcAMEMMiDsVt
lbEHi2Exm1b/9Em3dnbSb+T37xDAb6QHYCkwM8ytzHMgEEDvPz3vJIimnXQmYJPfzmkgYXzwNa74
6Rn+wiLw117o/BHCVIGOUNCSy/OOkdLPto4gaojSGZQ/6/Pm8zNPzVg+7bJl6QHSEv/3/4VOD4VZ
cMjoSwNGO/tuFMbb/o3d6KAajJ8Ep9lmw6h5mVo1N/OqLICG6SXB5GS93reCsRphdoYQBf4YIPRR
WHYapxAKtWcZHzHbmXAIfdlLQb4Nw6CoOSgMQUH8BL7BYzsvhTuc6yIW8Ei0O8/fAAAZI2vns7HX
2eD1pSF9zpkLTaED9PiEzMuzx6cpGbReBUF5Mr99+4Sa1pRfjV2ZmV+ewatPLvCPKw2cYwFIrl/R
it3NmWlI1POvaCHzZhkJpd/ocH+FHpDL+wIoYF7g3ck2vAC70nC6TY6CiVYi1ADWcb+AkFB8w598
h0A7RDGtXRBymnB5lzDXDnIDOlD2dwEUDwK7H77S24cFLIgoGEoEfxcMjxOWtBCKoBmyAGgk1jIz
qRnoHHyLQo3p34VycUAEicpg0AmGAqHPtMzPv/wuGB0zWzdeWCHZNDGUFjLFsMYr/TZNaOwMZ5kY
b/CvyzaTQHP6qS86VpJJa9IBbKThPXwH5SdMwoWGDUNY9R4bOlxBh26wPfvNVC5WdwpgvtAqKqV3
B4a3rc6Ew/pzW52+uhNgTN9RKQxQmUgknHXDUPkjGqfhWfuYG/yaTEkSi7a9uMCMdHKW6aNcMJeR
9n/FW4BrDHmB+wVj05ALYacNyYKTxeB2puXZyW6G8EzbIOPqjT7EJ+I2EfRIUxxM59BrtxB/iXTg
VgIzBHAdOp00jTrMwbMxZJkDXQbaj2Os3Q2g8x9NUFDuQ56FwpEIwM4YwuubRRVbTYiPUCgVNYeP
dDJ8At8Y0BDoC2hfnMSwhUt02/umofTymUWGHYW3r2de274OVw3ti1+g87im03q45Vy9dLqCuaX9
5oEOrzsj3y7159XxCxb/6CLPJu5Ai8hUA4PT7S3wMvhJ4ncLYMrvwzDSjW/+M5IDkgf8C1v9z0jh
ZSEPykGBeK8cxgcy4oSzjVde6DvotyWOrrsNzcTbvf5L+2scdWGIUDJpSq1vYI4iiyaILBPif/7v
/4d1YdTTJwmsR7hhmMk8vgLwx9kDJ8L5g4Or8QKKycuAezNu1DufBFOJoPpGqUM+ZU9bS3p05nmf
doG+SYrtUCAfME6A8YDEjnEKjcdnOwcJXLoAERT6mHYBNSC6cBPIAkYWAErZwfZH2mYduGA8Cj1Y
QqWtu3aw+xroOx2QjDwb25uFLNHmO9B5w7/Cg9O1NRo9YAWX1z41Lw09z61JaVmeEGlu16gJncNx
3zFL4Fny6KANZPu7gjq2fRdVdOZMkrgwTnG9XXrR6+Sd4NFA9QaMpV8/Hv2XS2KjVbJLFTRqFPv9
y57rTIdqoLmCaWjNcniaihv0ES+8weaBbabHQmBKGKTnJb+bLTln451GkqSzDYSWRxtx4OnVwWDr
FCLtV335E57xkUEV/Ppj3WwFXIhMy5sTfXm3e18+OkmhR8suaTFAj+8QA9fRB6ArjEt64DJ+zaTJ
JXqsFpxEuA/cpIMNtk6LO8BvIf/Fzt/Bv97g2whgIdw6YNGheK+U86sK+CUdeZtUf7pe/M9wCbCm
prykUq5o/OepvUe6c4srbuPJzgNvm4Bm117qCDZVobL0QmvV2SW45IdMyItSSNfqp3ggNWot2Vqg
8yiIUFNEARiQ6HMkDh8cn/r6GQh5P1RsWNrrAty1AKO1x8tR9TtrnIS1PcU+MPwBFNthPS9GE+97
97ArGQQMaVLYMR9KwH3Wg6BpHS5S9VALveUwwbN1JAzstbVl8fIUqRAJDBn7+VGXJ0ehUBywHOCv
ywejRLCvZ6sBMG4jggeZKW3gAUahHLj49OwMtKJUWhyLso4MGkBojvOzrCOmED3BP+bRUtBwujpe
yxVEswTYOSzwq2XwGLnlRrgF9RywCByFx7BXxEX62fgETNr2ARjjALL0Z4SXLz7zey/pz+jwLhdq
C3Paq4dwYSSBqpDOX66O1kKD9212h/SzflATDmceANLzogCwIIPZeEyH4uhRBzr0YNYA1gCWHsQs
/OgNmhHQSXyWdzyLuolMvznH8gyyBTFm4TdyzNEMnCMBjrWNfxydtHEsnFGfLFLhGfYKsWChvgMf
ughCzWMQkNFEBMMkWdpsVe/hpz+ZRV47wu0RHtNXXFj4SSu0PRzFbSHp9fPbrDG5PiVJOMXPHx9n
SAgMcdiLcxXvbD07GfdxRrX1/opfYfjlw20RDf2sB8U0FnwX0to4S+6PSWrk7f0ocf1gBOLFSAEO
BtyS/H+6tPbp48o8Lut0OWl21CAKpJ3eW2k34zkanrn6+CmroM7lKatvOQUTdMoIOQVMns68hadv
6lfozes0vqFMr2X1e45BtFSkxSU+2/Iy1OzAeGZt6txEsIEiIFrgIaaEHlLTMQGenC2l9nwLP7qy
Mg7NfKPCesUmeSPKXhHZf9CYuJbWN2N69yT3H1XAHw3s64o48w5FbKcSFLNOapvnnaOFuxtqBAWT
kGF/c+Q/xmD78ZPwBzCTAxk43KUzGBzctRVxYSng5dMr/jHQeZdn0Jy8nJI21QjlIHZ1HFrRqQ//
kHpCvj2OfPjAVM98+wWx21nnom8WS1wERz7ZQw5gpuj1vpkaiRY3G2i73JMA/zaz/FUq/cGZDTAC
d0AY/I6140WI13iJTD2MOZuU1RPpremwh19wfUG6osOUwHsrvGshFMd2zWPvwRzBVjs6LNDeM/6R
nvF/uGdWSM5Yab7XIyMs93KXjFS3t2ijW5LD7IHDdNQDDyjgwCkEtac4Hi2RwaPPURTYR6Agpw/l
reoxN3PzKLInjf7DjzNkwP9NGfCQ+f4DTTw0K5w2vnH5fn8QDAhj70zBzHXCOrORZylhJ5n5fzh7
8OYuP0eG5M2c/5sZ/f/IXKb0G2n8l2do6W17rhMMKI3i1OvNC/qhLGanHJ9bgCsbOkT97CjPs31U
BTCqQfEPjgNuAnS0hHZ+UpnfHvyC2o2vollekv5lFI8+fGvLwa0Gb67V2mpaWxterm0uu9vqmtse
zucPlCTBDV5umDqHvx13APZxCB1ZArHvxlvd3ZCf4PEgfV3GdURg+x51F9ZjFdc3n6Pjit3PaG97
2hUJr2cueyl9d7z7GZFZPxbkq7FVE++cN3Jz729iBGY8TBbST0SBl0MB7akF4E5Ai+DntCiuOTb9
vFRVqS3wR6xcFHhwLaeCxnnqoOtCPUNtQx2yCzad/K84Cf8H0+LPRufRdzf0QyxcPvfWp6Cdbwor
IPcK71BHZ/Z9/apvVPe5sKNgnqcSWKob3uWxoUOHiJJ9EfbgmZ8c/SI0WF8P8CMss3LGPGnA/axx
AmDDppJO4VMNMSFC8CN6kOVlpqLrYTRinl1Q9NF4pNP0o7WhDQgzeHgQxLcP6h7ztCadVgG0XxOw
G1pxMbN5D/CzDaCOfoSpO0qGPDpj4ONrXH1uIaB9HSJhfNEmABjFOl4LaBC0jdDcCKRvJgUaCU77
R/eTGoux+LS8i/2k5k5VD54OkqhYRKYkLogKBNFOV5dPR7ZBe4gJIyk1AA/7ce71+SlzYz+wbZ+t
Pj69qpVYr4/2BdRVBVqUUY6PKcPhV//MQw4BAS/pA6nz0Zia5plDZ8yH90cNFI/J6hZIYy8p3vp5
AfPGbLFAmhPcnD64tiMvKn2bueA8/HAftCH4caDSh5SjQSi4NRTLQFNJmsh4aaPc1T5NS4nYzl+w
Tly4t3vuJyPr0NoCZzu+oVDs52374cxtpiYHxMiIkwNsZz+dzzpW7hDxJbRAs5ljPt7Cjq7LM+Y+
OMymHp+cubHxHu22N8/FeGRrqx19eL8Nys31mVm6Pnsurn3D/uV/xgZ+3cmyZ2ToH8BDiarWeZz6
rbm5wmftQXNusPDpp2zqFXBa8adP+q2RQmw+cCQLo2PEP3JMRg7wlKJCR0lWe6IG0P2wTaSfp3fL
JrJb1OYWGmu7iG10xjHl93LAbpoV1zVMW+KGKaGfg35p2ZjsG7YEmC4lfLbDSNPPt8ZnZONC7/Ph
sRrB1KHMKWkzFRh6MZSPY/QE7Osx4WRsmD43lHngat+bQsAHB1BQ4qCeq312HnjHMeaXbkXNMU9s
dvdNIQEY5ZMLn54Bz9e3V33BuNVrQe6HtfRvAYC2bVRC+2nBI2yA4u4+n88mcfAhfRAd/W6jOih+
zbdb/UEvC6b0V3xKjOtTlEyloyR5KYNer4iPdL9zmDty6VR4miPeq3pbqiH03hdrwTT8FO1tiW/I
sBuE+K/XqKBvCdgG9N0TxrfTfqJu6OfohX42ThOAx1LiT8G5zpcJlfYkdBusEHlpJsGCVkeXwNIl
ZnDjJqiK7H6XdeqRsSlbNynMe6w/HxY8Rr1P5hGXaeOAypuy6MZcBGL97GTjYacAz7YxB9IvDqwO
f7pmaLMToTTpQx+yu5vG+sNEmFn8JyeCHELt0oS6Vtc3pso1Y2OH92/OfoWzf1AA4e0C9f+DLPey
3Qz5Dek2nekMfvtzeM34Au9P19sDXuK/yw8v3OBDQ3A8+FmD6zYvbG184PBlwxzcuGR8zvhsP3yG
pu4suhoH8mPTRv9BG2ovl13hl2uVzGcX3pYFvwTP7uFGCPjJexh/JFRa8psvZXYjqizckoG2tui7
BFz4hAw/GJ98BH1FJ46x+GPyHDxDxyUBhx/oYT/+vKZxh5vBMP1wqy1cptC3gcJv0wPWQN8S8OMj
v/EDQaQpegmhg1IzIgIu/kFTv7l8NAWugvDyC+BjSHC3Cx6Iy+GD+YMHv3FqiW6uufRTh9yuPA46
+QucAlwbtO8LNqeqoKUNePGRgOXRWRs/O7fMoP0PP8PlaXgqEULm5bcUHvKyTG7T+0YA0vOM8S1r
8ytaKGpxfsnrdUwx9DGvv2KK/RFx/tPnV0/LuhMUvRH0vO7HpSq4iPrD7jgj/8hMdB5tok86Qzri
7MT0/S0rn17KgzHDOHh3MVqQ/P4d54B4fPpjz23oDsjvgXpnFdJ4/y6B/yAz2vywf2+edJD6NecR
raTo8QC7I3nbUL3tNdrw/z6Na2nwgF4bHpQpAKHM4mPH4Nc6UMAafwra4G68qIM/1eXymVDhKWoO
c+NVqDe+AfIybNM0eRX0pTa8D/cDkOVGVATFC80Q091G9KN/9II3wfri6NSbwE6Q2bkbc7t+6jlK
WLAv3qFG9RZ4ceH+ZjCYfoghqgaljyg4Pn0LAZ2/ef4+TvwH/RnnfxsKX1P8aMXpRx4B/vL536FQ
KBrB53+H4Peg4wQJfkPxv8///iv+nOd/Ow75JjLE7WO+jVUuuH53VQg+tIoIrHpVAh3+bbYFVQAo
YpMNRl30LfQMceN063an2IJ7R8f9r51eezJFZ1wT378ToSSZTJmNb6hDCWg6Fp3pAyCF4kBJwm9K
6D+gD+ay1hwWdIsSjJ75COOQTMJK3oTHZAIY+rYdTsEX5nGaxCejEpEmHCfK6k9B79ApsARKi8FJ
N/COmxNuCFtfQif+AcRdHDdM6MWsZhHEz+QhSRLfCaOzttpfUANnI4fkAnKGIA9z8HcPOkzdod1R
BMN4+5n8QsB6thYdr0PwNeix/SH+xukQKJhQPFe098FHhO09fKkbIfI9/Uhc9yPHLWBX4lHQFXAN
Lu098phdstJE9X4AugNl6P6MgWE8QwSfPzg+lALahTzv/FYKXIuFHynxAZjAURIU1kNkfkMDNh7g
3sElXmRufbS/gh4SbAlOE90jhaes7vDhBy4fYcHHDqcPDdlsw9xmpk8+UDKg53kBF4Kl/ebpCcjP
RDmyuA6nWBuUM4RuKl+ACOj90HnaeXQSAexwwmXCdyF6/PrrPVC0edTDTWjGB0x84MWGktz6AXxw
nOhK9809lntjIsljzC7gNRnHCgDMGdeObHm9UzuZ/2S0CKxmwHMe2CvjNU64JH6CAywXBy747ieI
ZPhrQ5wxvzBpEDFdxtkXBKA10QJGdAka0fAUN/thFzQvKiw62k2G7jBmZvOj1YBHTToBG4+VIIlu
r7WHXB5U11huh730Eq5wLFnMlrIxfzEVivqjiULWn4rls/58LJsjC/lkLBcyaxpL8uaOww/miDT8
zS9zTCEyRPQ1DhiO0GLr6MlYChoEAgaavj64w/H6xpEfjvd9wLQmgv1ZNPo04QKvdEyAMnbEmYiC
hy5kiNvHPSPlk7brHh+BT6hAJzicTXE9QxKBZeBcB4xrSNRPDrmMZ2DaKcZIEwaiLYRgfB3cwCaw
xVtigeWBU4KyNeAr0Osbz8ELW14ZAJcT1aUbawEwOOD2GKwH+R436LHxD2F1Ai09mEV/0ruipxCw
jAHHwCKGbihS+6jNeQ0L6HNYZ1xz34OuAi8kfBjQrAnzaYD/67Y1YOqKUJi0QOlALnQLHDtS/DCl
hiDN0nZwtCiZx14DaQ+KmQreIKRfVwK2WYt5HJsFScsiuCymS2r45Iz+hZQzMjE85qS1H4UEzRhk
lyhuA83aEgay3AabGd36LQO8RCA7fzJI6STKnJOR7WRUA/LKiXh8pKa9ROiiBNakkCkRrF+BhiXn
ziIbSlkjlnHr4H5FatiD5CBplIUcrvc6Q9gKJub2EuJ8riDFEjaeQu4z6mUydtvHeHuJlH8YULyA
aA7mxq3ofTCrwZivyS+4qscqb8CydclmPjl6lnhDz5LXPdO3bHKMfqbnZR/tdspVN2Fztqq/Ebol
4zBxPUajNuEAJkYKKD1UyPpimstzA2O6oW01cxNNSRNN1xT8zWlyv6M7kEkgw9nZAzPgG5AfvUY+
hGFHuLKbUeijubiSz1751qijt0b9Qhd04/KiH3fEIZKjD3RNB2p20KaV7tW2ar2MURjNdaPEI4Fh
D9DS/qhf/uNCVhrPAVJCHuPdZ/TsC/HfGYRpfEv8JxH9cgtvhtABsyp5m0eAhHbl9dPvkOhzOfpv
A5ACo7glskOkXWabuYwf73UEuBtWoTtFoKKx3Ycv7slLFv3JpgsguuEt7qPRM4d0cLRtdPMWdoAK
c3wO0rLY0dhdNn2ElA9s1/FxCMJtego3OdlzqaaQHjMNE+urEdjBxMDuGRI3iBPGzhQkjBOq/s0J
vX/2QYdCYNBGgHMnmOsQurFhDhFWuQkA8ZT5YXSdqexGrX1U9HInrPVh2WbZhWNovAFOGCwPfMMr
vOnjszXhHKLDWrgs6hzM84XxdmFp6C1BIthM1BuUtDuV9ugsMoZNzNlCszcOhMOn6jmCtNAUR7Ec
YIin4Q0ECob0d5j23/rPiP9KFL2mFqwfGOZrtIDyA9t4Mf4bioSiMRLFf0PRSISMwfhvJBEK/x3/
/Sv+oA74GS7P/ZwmflY0QH0/w+5xHg9cz//ZBwvAjWTAe4FlQtBTxk8hr8BluZH5NoKeG4fDggco
rRQ+0/kLPsNq52fz6oEOoEI3O4HeMCyQUAwr0JytAfTG+GQjrPTf4UA0EDFrwbeObzaiMqFQIGSH
DaGjb2Hit3EAImF/qe8PQW+jgXAoEL7x1vZZSVQwEYg5m7j4RiVuKxBKBkL2UnjjD3oJ3gAIhq1g
IgLIfJhX4cQBDLrDSr9lQkmzygdbRVQCfnIRbnkL4niKHYYT85FA0sK8/sEXBr6CUVB4dpLMLoBi
kI8BQdqslIAoLwyYQb9x5UdwAuriZMGCaeULuJMJccKSioXC/s40qy4HVHgTHtUPu32/ECl08sHy
0Tv0Ku1sqJHdDZKb9aa322veVjbfp9hJsettVehRKSG3W3x8S1OHUWS4Yzcapa29CW+/1tAymUd4
Z8NtWD/6vgvs0D/DAOWRqJ0eArsQVY5SRRkWIANxwF1vJQkBqj1CFGjT++c8BRhWuEuakI1fHiaN
HTIkkP3ej2A+QKb8KNtVtDG72cWHzEEplEqToHcxYqfbelZkIoXIcLRJhVYV7Sgsdm0tu592loek
0OKbXm9r26Pr8fzhIA2p+WqzrDJ1rsLNtgtApvsYwWFJ/+o+o8begQ0TKsCEee1HsF7HQrYuUVO+
IiTVaH80a1fyR+8s5q3XF/tedC8rheR+tpdnXLcmKYl5vTBYr9YF+RhfcaQ8rK3y5Po0a7GdhnY6
bJPcURKjoS07ztqZdb4T4EffQJufTWay2AoUgOwKe7Tg1OVuZmNW8G4n8/bR4yJw31YQrTqIshIE
5qwIhJlZ6+x7uRmJUmUW4PuldjRNC+jlUGNvbQOaojsebsp9sRkMFhFR94xsTehXX15gJ0tR3OIm
p+p4mJt0oJCZ9Es/gvQ6L42ClWNwkhqpiXkkN+vUilwyx4xKzdyxwnlXrYk8XY8jyx11nI2C6y5Z
ry3IabyzLjZngvfEDryct8/Vn4KV5rZWrlbVaOOpsG11X55Rl9rw5rS60I8Po8IBHCLE8cCvw30d
MUVt2ZaOE65dbAT5+qlySmXHoY0yLrVOZTp48jZObC4SXAmlmnTYedVl+Ljdn5T+mFJC+9RqoaS8
B25SowuxbDJfO2TL4QG1WHbtk2xJKVUBWIU836dlTlJtZgx6/4K1waHpqej6+0LJAxU/23E84+cw
dN0UgEL7dQVgA31P2r2DKDpQSA79Esm6B8gghbdBNbhZ7nftVXDINvhRPBaPlwvBxU7UeJlcVg55
vkqOU5tEczxdN0IlctkQvWSWPSipSr+TV3uh/qRLDgqRZrMuT56oFZCMjylmaHP6dzLnV0U/3JBr
WYQP4JG/g8EosqjejEEe4o73o9qvYy00JhN0M7Xoxwt0Q2Llp3mpv/LOxg2V6pT77cp42eHKp8lm
P6rNeg2mnAwrlWBdSBbVcWi0HY+ysWi2Pg8vY+tYbiZUZ1opsow/aM7gaAViutgla3LCkgVdNcxk
MuCwc2B0GsZa/PjwElQoAsTYQ/gWmaMfZXvLd1k3TAZSb8e8BRiSwLrzY4CvE6NU7Ve7h1FslwpN
U4v9rrSNAJ7OBreDbaMmRLLLHl3cH8XTcVkbLGPtXKmk7pPhRJapDBO92ZFWo7I3R4WCqZRYokLT
yHFXUphHiQHj48isjAQufAZ9W7/f0H//hJwVczgkQI4ssFaK2zCHG2Twi0sfBseJdHhh50uIZT+K
SxmWLul0PDjQp70fCmr0HrBHIOzgEFHww0x2ZYnJ9k+o5BwQthhyPAA8KEfbMqX5IfH0ajGngwZx
4OcUvdugdtL+didInA1Hb/eHgPHtAAi4S+fIQBI68d+/wyW4EBzMI0a6OcNusXkskHiPPYpAQgZH
F34E5QElWaGP1U6uG831y/x+lQvF17H6IlsLJ/JVpTINhmu5Tb7XY8Vo8piSu5EmNTyNJ5H6iM9R
0WGieZyQ4QozWpH1RD4ypnKR1S5R6v5tif44S/QRGWHzcKA5EbmYlCzLJmJRI1YQCEUeYVFd7tzi
UKckephDIUTIoPDXj2C8zp/B1jwxOJ4Gh3g/cuzV2rN2dpRIxeJykpbD3vYqmc3HGDWp9TuRXDcr
spNYsiVWjvlhspM8ldetSV9dDfpcfH5qx0uklGPo6ay4sPPnIzP/dXTRwEzzQ9PID7fHHP1Lloc7
cu5qMvIdCLzTBkDpnTd+1M7rSO5LIaC1ayS3L6z7pxVN1ZhDcSe0YsHJfq2UamGlmSvNt/EDKR+X
3VEwPAvWtRIbDtFNaVNRO+0+t0rWU6mg1p+Lxd2gPdvsmg+aaIAVLIWCeNch9Y10CDQ6k4PD7xHg
0YfJCBOuXqBc9J2Ug2BNYsEbRJ/o6/TxHpVUKjFMxYGnXz8Eszkpl98us6ni7lCjuuNCd5EIp2KV
6DInLfeR6tOCnIm5+k6bSmp0OpHizadYdvPUFYZB9dgc8D2J6rOrxWP0uc/YkBSk0yJZsCrwWWCe
j8LRNoL+IWrd0CS2Sg9oCH61pOTZI9Rfippw3/oMvYfyCCSkOrpAYbIHKL6qkbPtiTrym5o6ElqL
04Dtt5VkoUPtpdl0UZSDM3LaSAbD5XbkUCsuq0Jps6w3h0Kx1l097Tb1RH1SLi2Hx2SqIyu1MU+t
c6OXw2SGNclY+/XuYAIYme/BxDV8iJbrp34E/wGrfM8+DVq7skZG6QOf5cazExc/DbLA21+yS2o8
G6gLfldbRoPFVKywbWqDzZKK1J9aISo7zibpUnVZOTWfhvsGu19rsd527VX7D0othZqzfstPigEp
G/qzIroXZv49qRR7N0UgYBspkCmNIL5OA2Gw2s7pXKnISXVmkt9Hp4XuOD/f0I2n+iYZ4hmgc7Oi
NNgf5VJ5NKN78U5wlM0ysXKi5SXVgZzsbrkhqZYophAv1aMttaa1s29Tz4/hEB4kdpefE+/Rxggk
whu88CMor2PsuOZiE6G+mydiJB8jd+UBz6vxdb3amEaFbohtVbuUKk6KueNTjBkvhPp2Jmw3AzlX
jOWirQQvN2v1bviojpvcoB0WyX28qAW1PwtjfoVbCBT8aPsLnJd4J+4s4BYWzUeIAxOv47M1YaZ0
hGnI0YSUW0vDfEWt97VquztpjIQk81TcHbWZmG/XpkFRyZJaqd/g+5QmR+qt5HZSKx4n8XiJbrcG
lWSxyo92dfJ4LGVflJSGV307/Bt/R4gCQQRIQL9+BOP1kc/yiSIvMzWqJnRm2Y43VBTV6X77pMwi
LM3HNC6em4P/1wZDuiVqUpzeK9KCXE1OQm9QL6w2wWIiyyxKuRGb7YyaLbpeVirN7IMrXooVPHid
lxgWnvmG1zf1jQt30BcPvCdkfAM+QubVUz+C/zpqqXEkdnxqxnOzYFSs8U8C3ayEG3nxSa1NBr1D
sR9K7IuRpdjjRG0YXo8rVK1eWvdzBaHQ89KbVM2b6i4nm17xWJ3vSWnFpdhV/kHVsuE2HG3HEwyh
vWsN90aV95pQCjAAITHk5U55iOCs5GcPQJ3cs6PhGuh7CG3CRQQ27/wI3uuEbbQrh2qb6kyZCl/r
qfnuvFAdPalzLbibN5NeebSKR1O9auVEb4L7stbtTUpqvN3ZVktjZROeFJtyq1pUx714VJmGGsV6
IbzPvklfRR+eMtI91IXfOUckjDOJ8YcfmwWLhFCJd+LMscCJNXGRzZYluSzl1VF1U1tKnXVQFvMn
ZhaZV5fxUFAJCh1l3ouLwrGprfPZXrDN5yPHXJ7ki/39UOwWs4pSld+oqh7xva2Q5Z2o8bvQhWAi
jKErP4LzOtLCSq1cG1CTapXqhbQoV+u3xBa5FJrTRFmig0KyEN328zUNGD6l8WSeoHfZhVCsHHKS
xlIjusPu82E+UpdW0/wh0jpK3e6Cqr05YPHjQpUMq7K06ue5GX2XH98TDbLBRUg27/zhxyJDOXUV
zrXb7WREjIyPlViKTTYXE+VQ7I5oSl4P21JxKu9mOXIna0IrRB67kXgUdDp3HIZCwhO/HU+fNmSM
C4rzBCdGNydumVO7b0D0Q6xpZATd5Mw4DFS/HXMIJkQauvBjMK8jbJfbRtnFuDKgB2okQiXCe6lf
Jk+RitDZVfl4azulB3K9uAhTJ7F45MNLaUyetvzhqGzDUj1V4QvVyrFypNbslJoK/azGJGfiW6Zz
6EbY5hGFhMd5gBrpEZTv4Nfn/eignReM1nfg3QYYYt92i4zVB0hQr7aCQqGW6/boiUY2G6PlUzHF
dSubcjy5zY6quUUqv90Mp6tNt7pccKvUMNYs7eXtetiIlWbq8Xh62rXZtkqeGLbHRofTBK16HzTZ
XgvkOELGr0TlFqJkBOPCfzS8c5+SLOtHm41eCMi8nYoGUEBB4/LR3KVxU9ukGsveUPSOh1Sv5d33
dsXBtpxMVRdP0nLUb62Z0oKdxZV+sBhty4VqK6FGk/ksq/UrEzqeT/LsvJCs1+dybD+Nh2Zyl0cT
6AUUoK8E4vnw42wBEypEgnH9qFXQJYVUpcdFN/HarlwdhdgSv9nXcomn4uiwS0WqcvPINZUyUPvA
VW2OT73FIT4ub3fHeXfxNJpFQvtleTER5ptOqzXZHIT2upeT/4SIPLQKxbm1En2bhaLviJs4ICMU
2u79CObraBTFYpmOVzrh+GGyDba85Xy5PSBr9XyjUJa34Vl3+CR3E4ujXOOesq1aMDktDA4DqZub
lJuCdzyrdietkXQcHzebRH06qua7wrH9YExXFGhWn76Prc0DccCwc0AUKO6A1FDvG1vvkazX4CFW
rx4+KmXZiNCbL+bDp6jcKjfCkfBiuJiQ8W7reGRPZLTOrEpyydsY9MT2ZCO3F6V6YRHN5RllNU4W
hUE8xW6ZaXnTk2oa1xlNW3Ie+INv5NCH5JtNyN7LoH3H5DagYhzia5RF+8DkfprHKuH6QQ0fVoP9
rLbvhJ/GjWI1f8jGV95ldtM8VfmjdIwe6NwitK+PhEMyNT6S5Vnfu57HaC0/KpVOTL60DE/6+VJr
2OjHaeWNJv+DqBNnK2gyUqq4uY/A91imF7AxGu1PkL54wEKtjOmc2Iq3OJ7dqv0jUw+XtpVZP9gQ
C0xY2spCt9I41k65VXTdloLrY7g5brbiqeihPV/Xk8G+MFTG4UIlUZwfRzyonlc2oacH00ZuKfA/
S00rNCWxfvhlhBekwttzIm1wEQ3MOyQHHsiMbHH9nfQUbbO7sibHk3y5yh43wbVSfWrWRGZYbvfz
T8FSXxgcaJldz/ZbecEMD3yt3ZS4FVV/Gq2yNXksl5VgvHZMtpu74yr1mr5WqXuRwVAg+R7RCADC
0YMfP4LwQPCqCozFQ2JDaSMqQpIUH84JxWKUa+3F0LY4ODTkTjUokrFG4hRfiIl5XgvV4sXuZlaP
lja1cLafWC9GpWC9+DTezXNzJs836c4bxd8jniV7kCigOVV2I/GUei8iGH4f7zhhQww6nyBr5wEe
mkznu3pzv4q2I7F5UGpPGu2ZwFR7+2PXG/TGs8t2Yelt18erVD8VTSWlSkUIVpvKqeJdqOQ8l++B
KT1fh576UuwQyXLzjVAN79+CzAcxqW8tuZ2vGA6/D4UQKEYdiqJiQA945gytRL2RLS+N+EO41RPi
88UkPGTDwUW5R3VYSmNnC5pvksVeP78tSFmvqJVCc6ajrWrDQbY2bg52WeqwKsy9y9OMDEbZ+n7/
oNyz9qTAVK+IMxRyuTfiwoUAJZxJiCgD7iKl7vYyKUx1izlzIW9m512U0BelYO2EsyM3ll8whPgf
zO+zexQ4gc/52iHMcZOORDtdwsE3F5uOgK1G8UswyXgTeReJSHPARksTW47MgVuZhY6ObVh5wQKL
UEGZ1nqxq97hg3cM8l/kS76ae4gIb6AG9j7ifKsuYSIxmCtgRujDQNlU9kJwv6sffkfNHIZjF9gL
6Y0CGJ+T9Zy9u7nmbH+Po+2oVykncLSJ14+/TGTgJu5EjsKqKJQB2VWcXwdOYRF0ciZrEcjR/CsZ
mCrHK35ExGs/AcorSj7aqPYOUyV0M6/zZnzJmJLwKENa5HkWnQPt6K4zAuUsiJZGDJn7sHR2bu27
JagT79qIdA3eJrKth/7EY1uTElwryXWahVO7WekMpzyfKypdZjzKxeedQrOz1VY5qiQv5GhtIQe9
4nq1P2WP3mGFn04bwZFCtpW23Fxr/XinVliX+JomHobCmzwAW1j6D69b3cD9FWyJZeXCfUPa2rYJ
+gYExiN7MK53ad5xT1LvcfCcwG3U1p/4MeDXaU3SCtVcl7fePcU9DTb9ZrO8BvZem5pN96FUeDQ7
qqWjRO+rZDPbkiVvlAsmjsV1jVRm2eLySHdXgkrVy6fpfDWfdI+jWSL38AryhfILP6T8EjeV3z/v
ar9rNQKwox8oZ0ob8nEVcCGC/3klg3cc44eF9MZDwHZ4hyhL/ptKshvbae65e29n60vggK8vHyHH
7xG+flK9SqSRGM1DM04bP4VTVLbHjaaNQ4JrloXikE8dIpH5LBdcRVa9ZGgXbIcbs23dm9uE8oV+
q1AfqbXgdKVNE4MhE+uv2Ua38bLjd2H83AvnvD0aYQeMUGLdoqDOA3EIKhvtHTs0E5lRzIzJ5sqF
3WCSbw7UtsAO89lpJbg4iNPe4Imv1pgSOe2Md+Utl1Wq8rIlCFtmUla06TrOlHcrdhPVkuSwVlo+
GGq8b6H+UUP0D1pzV8aMQwL9mA0jD8woUdYomWHvp0m8Z/HahAoZxrj2k48tYM92vTI5l3Jqr9If
5NvZPhtfFsKxpFrczUpirzGLPrWy8dahOaq0tPCiTWsVMaUdqRl/ap7a2dgpdcimGqF6a7UOttR4
c5Cipm9aJnwwfGA4E/cyVN8x1SBEiDL4i7JQH5hcp1p40502Q0m5WGrvGHYULfeXg3K1m+jNTtmE
eJoNU9XgJCdtEuvtonnUFpsj39QmlcNTbbMeidO1QKWYsDSajCYdZjropNhV8i3L0I+iS/GjQ8Uo
4YUTG94lt22AIfJst4/K62O8ndXEfnWeKB1Xzeo+Fd15ZzGZWbJPxdWpF4+UB0eArdh2Gc1x3vB0
oTXydDU475Se1o1Yp88d2mr8qVXfeDVvZS4FczSnvRKou9xX8OPCxw7IECH2+0dDx4lJpXWoJLaT
1KEc21S1w3q52wzEQ7BZ7bXo9qIgH8ZKUw1LWTkcGVekeFPu8a1EKdcvSXlJ9oqjNllKRKPccNFL
hoVac14O9+8cEPAnJdNf7gX4cSscDsgAw477R1c6UvP+qk+JgBN61VFV8h76Nb4Y5+fasthPNFpq
ncrnqtSmoqzksECFclw2V+uI5Ka9Wp2S5Vph2KPkTb5T3lLcaBHbzFezVPLRFL837am4ufb29iX7
6xUTfTOYI0BzZ7eNrQhEtpFbcaMXF5kB9ggPBRyU42Ym8lbjlwVEDZ9oc6WPN9D6M2lsB/AOxfyv
2FpiR9uPWzg1oeqz4E3JKMqgP8+tRKCakqnavlqvsvOtlhiG83l2ptCJ6JqbximNK4uLuir2y7PF
aloMloNePqWUIs1xqdOiU1VabOej7cK8XpkfShuJfNQsdCbp3GbnG/z6TlPskWUsTF4/PGLTr59B
dde6eI+evAEfUu36qZ98TGv2j5VjZBDah1vDiRBOtZUxc9jU4z2tUvDu16vIPskKyWw79xTSct3g
Mp/txmbZ7qBAhtfj6DilDqVgpLuM15JyqrgXVO6Y37TbL2tNfXb/uDRLCBBiAfw8mmD5NKz3lvHg
elgSs9wgqw6mnadaZKmltNbh4M1Vc21uJfDlVEeQa0qe7q+UkHY8FuL7mkRN1YVwKsj1aa+/nUfa
7XhvTqUiB6X37tX9v06COOXnPXvl7SSwwQWUsN0hW+WRoyroQovRauEaJS43s4iyiLY3daqZ03b5
aFKZClysMtTChb2STzZW5UGjnlp62VloEu8dd+0KG10OyGEjP44nOXGzXA3F+nDLd95oAf+LCIL1
1b1ly7fvkcMgMRnABVqkfGAn3CA8nM1nuWIpEtY4VppUlSY/GKe8TGGaj2vNZVAN7qfZqLprN+vb
8SkoRPZyqFXqH7rcseM9rcObiSI2s0EumNiO4o36Tg2poQfjeH/xBl3zZLtbSE++y5zEICHS0YU/
+ZgB2V1IHKUpkf4mQmb3ySK1jCurZv7pSVvxuZ23GE/KSyk/zinLaYifkamK2tBWsfKem5DtY7cq
eHf8sE+Cu+yhFRMiauPpdAq9KZ02eVsdvpfxi3tKqFBL4REqOFbr7vH/2+0ZG1xID+sOzYQHbJpo
adZjshPvrM9sxGh2WNr1yXGL65ySrUVJ9crJwXLRGm94edVdqaFu4qmX8p4GPM2Gk7HUIVrvT2St
qlDsYFsQ692N2klKjc2DVv39oLP90Jx/Xh2ac73ydn3wysvRKlXk0Af15py5dki+bz9q8t8y7uw4
Vea2ReY4Z+ZRdrPgAm6zbvwY3Ovcto80J8JTlt4LR209GBafxE01S6s8m+hNJizLtHuRkKbxiRF/
FCftaJdLUfK+zwqt7lhgQwO6py3zjVBFa1TDoVlxy0irZFB+UO7CVQbZthYBvwABBS/xD+LtZ0te
rJ6+QAnzKJF7NuDbJ70OE5IAXyFL8IHJztDH7bKwn4Ty0Tg/eaJH27xU95bUZq87YqrNVjxYmMdW
Svgk7obKtpyoxpXSgVOreW+iPq2HU3Vm0m5UmF3q1IgqJUEcdYUt9fcpin/JKYo2kfjjzCcDKGQl
/fJRE2od3JepSTQ45anI+HRs5veDbnsyZauV/bZdV4VtjtmdBhXpJHWfTlllXW8un8J1b1HIcf1m
6lTui9US25Qm9QMVZabsU7W7ZbWXT1HkBO6FsNjbj84F8NDAuUePzK2NgsfdYhTencYxrtnrc0/Z
Y0HtMl7hoA6FFdtQSYoGpn0qua435P2uNzrmkqSq9IrtYuK4L48WFL98ivdak/ymWFkP67n6gX3Z
geQkmBoTeOEs1tR7JIgBFY7fuPYjWA8sFtarwTiZOIiH/kCsJMqrVqg0788a4pD0ztQBR6+Ubn/c
5ZfB5dNx3UrWpU1znthNtc440vNSa4CAoBZKPvGTfiU3nXDTYaf91mzx0COy9zoG9uOcwAvYAI8X
Tx51BoPViTrTiutYZdA5FrVjfRJfltfTyaGZEmareDTn5fhRTcgHe/EcKVVi5egoMiOl0ayRKORW
UXW9zGUladYd8vN4KT7hU43KLvQn5N5vWIajUG7eveVa8l3OhA0uRKJ15ycfcyuYrXfL8t0Uta5I
dJsPLoaj3uAwqrbX2VpI60W62f0s2lNGq35SHImlVaE8oOOJlFabboabtTAsxSpas9FezGJtLxWp
H+ZjSnqrN/3IetKtfLwfl/t9BR0h8+LZo3ngC6q1z/YTg6dkKhGUR9QTKTTV7PHQOnJBiZmtZllt
KJW6UitBlrfCaN7mJhI7HDbrvdzmNKH63WSBGQDdQG6UeFgGUn9ZjG/unHH3p26rt7Ibf9xylQ4T
4RddPbpExdF8tsK2tq1NPHkqqcITyXpDjfBxWGX2p5ZI7erD6DiXjYz2leC+U+LYUmI77/Ha8Gno
LWRTndSsM6n2U+SOP4hDMV8JR5RR+E9YJ4aHs9/F2HsOIYAAIbrgoe+hx44dOJAjIalIVa+2q4Xa
8X5iIcyo7iLZOSyjrVZllqj3q61NcVznOsVor96W+D23Eryt9Wa62fQWnXhyQyfIVbg4YwelniIr
GtVlHVJxxglOPOnD/pnmOahu3+oRPCRDIQaY2V3kxt4TEdaBGghmZn4M6IH1jM4wuhslmCm/V8e1
g6YdKgWys+OWoxZXTAyO2Vk31h8fCvlcajOc7tsLWey2tWm32653asl8dVb0hoqDEd8W66FhPiwM
I4vpm1L138CQ5tcC7m2oj7x9W6IF10AeuvFjcA8E1gtT76yziZ0Gg5J3KuXl7DAl1MnhopqfdgZk
Vx2EWk/j0j6qeL2D1ppejKgBuYh7o73wrhptrrqr01Gp5EKnw27ciJHLE8VOuLd8QQGxksE37whe
PIh85+kqtwgQeZ8N5QCNaWB7gE68fICNT+RxXPVGSwVZ1th+8mmjRourWIWpbdbHUMzbCLPx8UKI
eLl6bD4+zeKDyHzZKm3D3iY76M3IeJSOj+VoK6jtycKpO1i1TpVW+S0GwL/w3JgN8F423As7vsPv
8IsMoIgi+BJFGB7wkMLHY7aX3ObWrch0t2RrlDCUxvnYMDKbxUSlcNRauWTvVBjxBa1QmYl0trZn
t9tVaJf09keFxGo9HkSPe6WSl8bb7XibPczIU/6vTcPYrBlOlvw0Tyn38zBIx3HKDyPWARqi1/EA
ZVA9Yp7VG3Sv2Fyqu6ee1svOt51IrzT2DurR2jYrjXJquzpXR4vVLpuTsqp0WHbKVIGe72fL1r5A
5pJcISQO5aB6mERirRVNTeMtJfjyCV53d4y+bz892iS6UR7dQT+QpDjZiVeHtcJg194GY09JmlHW
p9puNde28/ZgLWtVbZWo9qp9SVjXhEG8f6xFO/mOUG4Ckz+fYpglxcfqo+pUzaqpBHcgYy8PWKAk
zo+/KYB2YvzQ4V8CB8i4fPQoasrFmTxdz+alRFNsUeIyzJXLyWhTmAfHT/McWWbKRaWZ1E6J4kE6
BBv8eB4bJtWUsK/VJ30pspVjVaU4q5NROldeinywrrWV8SuosX+b595RVW+fHBZYiA7zBh1U9cCk
8BZhyLLTUJreVfDE5JdPK0WYxEKL6ESulNrViTYX8qNOme+ug+vYgqPWdF3ZHfLtWa63ixf6m5Qo
acF2XOHHsxqzWHab0VnuTzBm4I2fmt2LZEUCqfeY2AZUiDr90o9BvY45mZ11g/wpwZHFtdg4DUd9
ud47ZeOpU3OtNaRUbF1vjsVmYb1ukmR/dziRhcSp2O1ovQ0fm3d3m3B0s0rMOvsNv2hkN7twLc9N
H0xrUdjNXv9yQgJQ+e3J/w8FgvS8GE5QJPB73xuMvCOE6oQN8O984MdgHzgrJZ7gGny0Fi5OiuXB
bM5W8vO5vCrMOXXfyLYW5JCfRLTScNgfHFLh+qRXYhfNynC06G+LXm2/zM646Hi7Ki9SNLAqB6Nw
UZqx7z5I4K9Tt86s9NsyNvqOEKcNLiSKdYc+E/RAmFMc8af1IlJsZZf5dfjE7BPVmsYEu8NC9BTu
HXqatKbL06Sk5Ed0fvrU2ka1qTAaZxuVpncmq7vaiu2MuWkpmOc3u4KczC9j3vWD08J2kI++5fYd
1v0j6fSO3T0/LjpqgcW4128ejYkmIomnaeTYEibHSKJUWXcPnZMaHT6Fh2OA0vzTuLEvPUXnuxi9
YwHyFhPyVO4IMj+Nz7TeIlpium02NR0mm+tNTQNqrXmc8ck3HpL7GPbo+5GS6LvwRrMIYzSLjsV5
AFd8i6otqt5wNzbsdXNrmi7WK4Nuu0NNmOFBeHoq8t3B05RslobZHVXcsqGit3XcL5hTkKoeW1z8
KdU8tWPMPlRJCrFksFxsSBHvg06oJlOShDrzyB4/2/aSe2s4b7caDKAAa8YlWs15wGLIc0e2fSgN
grWnYyu2IU+pznyiRfv5XA2Yj4tTqCDxpLZd8ctCsVzOdUJlQRmOig1SikeWYjk0p1eReeUoTLhU
a9qOCuN2w7t9Y+D4ES672kZ92+ZybKx+HH122AiJ9gd+DPaB7/MFs+VWs9SK0MlZm9+PUj2ZbTLy
PrFSNqXUpDovsHkmmfBWk73WIq4kkrll7dDcxVOtYrOS69dKhzrHjLhBkZF3Pa24Do6r9e3LZuiN
b37d3iMceg9bXQCHmLl45EeQX0dNsjkP07NR4hCiJ51htZEtlKsRbbecb8d7lWtkQxzNDwqzUu9p
veh1+2Rrq3SepKVApUbeynFQpJglu+tsVlStqcxO9e7/096XLjeOMwnO74rYd2C5e5rSWBd1Wy67
Rpct2dZhHbblmvq6KZKSaFEkTVKXXY7Yp9lXmP/zKPskiwTAU5JLdld37DdTiu4yDyCRSCTyQgI8
az1dzYN6xJAE3iK9amqMoqljyWBmPMIH/S+JMaatSLwp4W+h84LFWBOJ4efWRDMYbYTvDEmRFrxq
MSoPCScML4qaeszwiiUZ5JHJ8AZ6bn8ePLZfio/3MEySpx78PGvgTBNSyLf1bHumcSCtGAfFnGgI
yaf3H3UQdOwP/pEIfhVpi9u3BWmPDQ9nDQc2DujzmU7fBOoZgoOZb2OuKaPeS9Ex/QJtOljP4o3o
aAcu1lxVJSWKSKJatE/ZbdHAjXj3tm/moULviX3vZYT7DnrY5Uu/PVjlgsVz1L7B/vMeAauMqq4S
6/P1TV8YZK2jjnorFDu31rJ3dMZV8q0jw0rkJ1Z7oYrpo1uuPr63ZlfTyfzodtR4un7ghLPVQ63e
yqJ5pfabN7eZaa54s973Y3uevYyBjYuArWflny7zv8MI3Ds2+fcmqNE5st0Dfk8mCwAEBkB/oqn9
MlhuujnzQchednISN592zibX3UHmqpGcl26L/baMTKh4MTWbXs7kxrI765z16z0rsZo/HMZRD8Zq
eXEotuvVgTJ9MoT13fhxXq81hD2T0YJnLW7Z3eM5czC113csH3fZ8Fn/2SX7kvQRjPdHM0qq70HP
gaiWMt1cPFGX7p5KvNC3ls0i38iKuUG8PR6ozXJueFGuZ2fSYzHeGqvm9fC+Yd3c5itWssK1a+Nh
7dwazCZdrVofL6zc6j55vy8999zzZcpIcgsTHmSmQ/a3TyxvqOfvc5UNpCmRBnztQ2Pv25HqBYzG
3Hu7745UeZG7mjRvWol0rvY06KTq6llW7wt9s30t13oN7ppXMlxFOO/O789KssLxpdLteUaqtZvS
NDdc1K8a/OAinu/0OSm/5IoNsTa7uv4LjOnAqUE/LinTC5jQ0LndNz2zZozN1aFmPGrrsTqbnA0v
+Vo1KySPsheHtV7x+k5bVc+y4+Zc77Rms/OLjrZ+Gp2nBKG4kB7LJWNpxJPr1XWmdCPGz3tKhh+3
lt2/IITp+bDkdj3+nrURGyimHbmMJvdbDzHTN93WKLtuJozFsHN/vjLzrVmmfPuQNSVVaiwvU1pl
mFZuK7VEvz25FVbL1u0yc/g4TaaHq8d8zny649aisVwr9ZaenJ9z2kNf31PwvPK10T//7c+/61AF
Y/d24/esHxqwtGUI+64ZrlPD8/Hj5UPquiSuroZXU22maJPpwizmx2JR7l8r3dKFWpqM1MNSezVO
D4VsUsz3hNItl1nyi8oIearlsSAI04lwv1gv19eDdmvPCIb/uxu28ewdI5xzSo7DeN3XCGw/MGQ9
+mBqahTJ+pmkWl4e+L5xTjyFQCrKKwO48Rnh7ZbVe8yAAGwYWv+TKIa7xwbyedxU5bIxSFUyt6JZ
7dSeatX0eXJQvnvUzjNnvVpfLpfT3frQyN4JV/elQSKz5o+qlw8DaXrUyqxaxeXD+eMhdyGel4rd
3PVRV9D2nKYbX2FOBUdLHf8O378R6WrExk5vcAejjqftsS7ePCf3EbH+c5O2DWbmXVrKAxcNpOcu
mtlPRxl6qqslcpeCOJtdDs8XY765uu5eGLnh+U33ZprpHlUfubNDXR92tFzicCDxldV0mamI+Wa7
eXheyQ4f1MEseTNvz8t3M30+WMzKdz8/f/u3bCEI7IDZlUn1dhHhBUzZyr7d9+Mkg3stdZlPdiu5
jryWE1Wuet3WHq6eclNd0tXudf2ovm4Pa7Uxd3d3Jy2GGfGinrP0dTNZrKzOhWvkOuQWwrpTmyaE
4fJRuDbkvvX69xudtcftYcP8Ow66JyCBBPgiiqHs0flc/LJiDvNXD5p2ry/5x/P1XGllK9fK1ByX
VUGY1M6nh+Z9fZDulhZ9TWiUqme1TN/gRvW0eHN4sVASy6zwsJgLfF1OJ/R5R/ZLxg0F4y68olcU
3b8s9GO+9lkr7ug9HEc+aGWSL1kBiD3808awsRpWJGlSXOkt6/biThH63Uw1L99Nstez5mFp2rnj
zoudbmrZ4e+q1fFTWShxiXHvmn9qpZOW3qyv+fyqvm6u8iNF4VpnbeNPn+q1z3flN8yLv/BM2red
OMv5TaIZPas0YETZH7/j3ngg2R5HvG5u83yPjbzXVj7Mc/tmRb1n0cHNitprYSF7pjzNh72r+/PU
RZKPN2/KRUWqTh6eHjPaalxb8+X+0XpwtxCuzIV2w9cuHuNmZnVXz8bv7tpZ6ynXOVoVW1ZN7bbi
1p11lrrt9JTX11wCx+LuWDB+T/aPFzKe2O5tlIDcJ2m803u8lpTsONMd5K7G2XtDaszM1pMq1M76
OXWidm6nl+PbeaM3zzSbiUonoxlzYdp47Cx4odg8EjPLbLGjdkp3ytFqUimPRw1p74Den5uR3zl7
z3dS8fuyAfbk8cDW6h93cokfNB5j74N9TzOpZq4qd7lbQ89nLmUlM5zcL9LZh/xDSxpql4+Zi8Zs
0EiNb87F81p+daa3b+/6DbNpKK1K2Zhqq0ZVasrxu/v6ct5ZDNJ3zeWgcaG/vgcvEDTclSbxDmvc
AxgI4rnd9xNL2VVWvMw+XYh67+ksbV5LzcFqaS1KT6NsdZw+txD+3aN0rbXozcW+tL5M3t4V+fpo
Vhmba1MZGJ2SdFZXTDmTLg7Ms/P+fDJbGD/mS/QbWVfYq0oF9vJ7+6y4/vQrcdvojNf3KLWU+Km3
5J88YePvC/NuI8mPOwFrA3qQ8RSS7r3X6RGzBzWeGMpxrd/vPAiZOyVX52/leOvi4mI+m2sXZ9cX
o0pl3UpnDyelW3PE3zSymV6p9piUtPvS5Ek5qgqTVUt+0KfDTjnfvSld9xN/4oMte3HfPyMbEEb+
i7gAAQ8yAXq0Lw/clB/KzdG4YQ7XKasnaomkOnywGnFpafDZh3ZtpvcmkjrtDSZ5/fxoLtzHuXa+
q6Xn6bPzkjSNlx701o1ZKTe0q2Jcnpcu62d3nTd9ok+bOwfpbB4F+OpX+QInLpJAXmYfNnr7kRH/
P7CRKxN3sdI7XLEtDQTZiT7GLLWHp3bb7sZri9p1b6DWZPNKO2oIj6Va62KaPJvWkLGq6AtFXBuq
NEvz0rWenvByary2JuZynNUTnNbVekombwi6fFZ8OEsOjWRxmvwnYKn9FN4/DePhpBZBUwX+R6sw
D2TMap77fcWW0D2zim2rM1EeFtmj+mVi0ru5vz5sjapHqtSW44Z1MVtm+g816WZ9Y2jVx4u7Nmee
PVmX/TX32D9cLZ5S87g5Glxc8Ufp3DCnFpvJn4HMvyeQ6c2X2sZX6T/DV2PJw1Qwn9P7cdTQWOT0
zO24lniYXV8Y3H2lMrqstLrS7e34sHWzRtrvqBjPLAbn7ceLrL6S+drVOq+urLOHUjGnNfgEJw2L
R+PRhJs3ymePrfndavHzdJ0fyFF7BeoQkvQTKO6e14N/ZDe/i+FLz/GJbr/gCx7D+gpfu9GsXQly
79DPFCjwNL3EyXF76OHKorrOZG5SlVJuPlU72mFabp33MiMkCJVOfnmtTW7EqSqP79sNvYGAX15c
306W8qBULF9UU30lqffUYk+eTEoDtTO5v66dl+TOX/A9+431u1355e+IWvhAYxp6H+x7ePZk2rnL
97nbh4szMX9lVi6S6+v48vZ2xWt61SyW+tzdaNrIFw8fEof5zEXxXNctLisY3O1knL2sD4dpbdrP
Nh6VbKn1cDif6/Hl5b6hqW3fYNmPG7etYe9izHeI2034lL6Bp3ufZTgu5VU+kRtJws3NtFXPdsy0
lOtlm63eVM5UZ1fwcZJ5z8wO56mqqHbXgmrdXKQNKT8d3xcPl6uj+lyqJwccNxwNx0vraV5NXL4l
B2nvU+GchN5dweO3Lz0RkIiA5AIHkfdYemoNtZ6Yn80ak/tKs31z2H+4Fi6P1pdF3rqbJ/mLQ4Nb
puUZ17LEdCM9UpKT5ULU7vqr+qB21qvdXsZT69QZb5TaucQitVjOzpXWak8PXphoS3XHcvuOZG2f
Kb470Rpo4MmtBFrscz6Hr9r2oXlP5NMFS4eH5k0k94t4zh+kx6EgFUvjZeN+Vb1Qp8laZZCsKGr/
/vBIqwpD7vKpdzMa1GQt0a9mxfMcp2YTYr6SrKcfmwtFujWMO4SNbuUW99IZd6U27vcM8Q1JlmR6
YwFpS/5qYPEm8P0MWwt6SryelLGZ0wID/Z5szX0SLgIngv44Z8ULGIbfc7uvq6JlzG77sjodxyv1
6+aslk7dJOJzybgy9KcbSZz2J3nrvLngpTt9pM+XD5eSqnS1VTzZipd6yn3fqkqHF+c5MzOYVJ+y
iXxbKdY6b9kOt19aYGAnwq6d4e+YPx7AQELPLd4dvsccaghqU77hlHxnIA3yVmlc1eeaWC5zs6u+
OOw2D8uD0lVuemFeNOtqq53vP1Qq1aU4zTaW2cRCvLoyjEyzdnk/aRRbXaOTbN7Pr/fdJRfQv//I
vMOL/7d96O98T3LX0U3c23P5KFAgO7mKEkB7HNow7VwaR2a/t6rW8g1xNC9327kb+eli/dRpNh4e
khdJUUteGKnL9SxzlL+4EatTc/7Uvi6ryln7Nj1dH10fysXDGX9UOp8lsnfXpXV+z+V2/2F1gZPp
GHp6jn2iEPnuXPJdgeF95oXnE3c/Tt3bQNHA2Jf7qvzLdm2WvrnKiJW7y6cE159XxXy+Mjq8fFqr
vDbpXh2NSpPEUfbytrjqXt5fV+rJecm4ebQWnUbaWBp1o9O5NMWrZuMqrqg8f9MNZpvsHphACvtf
nNfq5M/+uFR5AhKoji/2TY/XH9bJ4WDSNeej5a1yuWwLh0pKaObgfDPlMjt/SgzEi2pLua4MleyD
Fh8obTk9G+b5cX96U86XznI3+eb8SVq3m4+dqVlMTZ6sN5mm+1IsmOX44+LEftBAQd+DfWPD1XYl
88jN79Znqwu9bFypZYFTa+pjatzis5X7kiYU63I92eO75WLupnzB9S8qDX5cfqpP75pmfzCqcCJ/
GY9f9arX+ZVcHxo1S3h9/df/Kd4fZxp44FJy0Lt9DQO9cd9b1Kc9TjzsnZ0vKq1HTWwJyipxfTud
juVsT9T4/LicH43Oi8XHpyP9qd27vy2uh0OzVtOqlfiT1bCmi/iNNugN1t1JX81zkzfuk0/v5fDQ
rxXvWjp/OzcBQEQ0+LPv+Yul5vnw9mokJqR+mx9Opnf9m1niIT+fLzrVdW+S0RYdPi6utWW89Fgc
3l+sy4eZUf+w/nTdepoVL58Gj4NOsd7VOhPx2khJ9ft4++7xjdsr9pmDzq76Hzf3CEhEL3Kx71xT
0l09XumYkmYcLa+y1cVN8rA3v1azKbExbT/cx0396G46nvSqw5ujS6Xd5VZ98z41z8Xr1630cmUJ
Z6X0cKxftztCJ3VdXkhPbcE94/kD/P/y4V/+m/5icZ2HxA66YzkGMY0f3UYikchmswz8Rb/g3wSX
SHEMl0lmk8kEl01mmQSXzKVz/8IkfjQi235z5PwZCJU/CyfYuX+SH0zfA5UnOZHmUhOmSNstZryK
mAHiWnjubbdIDnRDXhAFbBlzCT+yz/GlhYuCoM1Vi0EGFSOtdNlYMy5oBnMeM9IMvLe/C40zN+0m
A3l1skC29R7A+QAYN0i2w9m/+DFpxpVikGRp4EA2iCnGXxojtnBeRqNL3hImnkIfqJTbEI6+D7O4
xbbajgdDwVjr1oMdKkg7oYKDoWRZyJU2H2EfVYoEGjgSh7Px0yxJXZA3WVTV3nrv/VL5P9KxpKuG
DrZ+gR6OqMq4YDc/WY7DWG4+7YHz6Z2Df+TtT+/9dxZ4P3++nyP/50NFFuJ/SRtIHuZyuZ3yH98g
+Z/jMuk0l0kg+c/l0tl/YTJ/CTaB3/9w+W+Pv2lOokszis+mQBLxh7bxuv7nUslUEo9/KpnhuFQO
jX8qnUr/1P9/x4+dm0hbWoYsWOzxhw84GM5gPaYxJ4whPc5lQwqxoAYL5DEbPqbFwJbfKAQP3SKq
ZG2UQM+ggA1EM6EIi2w+HKXgWLsurI+jN835bCgZIcSZAlJiMaQlY91u7ffb7u/tTutu8Hu71ekx
374xXD6RzzsNz/jVmYHMmhIEcRAULsv8G8Mlkmn6B7Vvf+OOGUHBkKbDYmkEWSVrRePFMNbqBJjI
WzyCUcLh0ZhskouQU/KzXYkp2IXgGCC7AGDHQpcZRkH0IOfMwZ08YkIAO6Ygu8OaMJ8YLpkNU3OC
FHObxRC/JFb5BPONsZH11P6KG3hhJAWN6AZk5NetRui3CzqvKJoQSmMY9tsvia8M1PO06HvNwWuE
sfdhbIncM6lfVy0uW6p6cYgwSS+Gr6HBJd6DR24Tj5I8BlSyaYQKukaXXozCDkrof0Oy5oZq40Hy
IkJfCDBCZyDwi822xHZE7QK/xwRDQkZYFz8LhYDdJdOKMHZyRpg5OcUdth8Q7GoIeCidIER3XiHD
MgQtwRShFqqmhti5PjYQLmyEceELiozs6AjustMGwW8qrenEQyVj9GjDL6wpCdGlNDSRqS1ZUVSI
/Xrs1JHNW2nYxa9Q3S7OIQgFQMQoHpSnY5Z2pS0lo8ybUgihcIJmsgOfxePx22+7QMF5RBKZgtug
xUwdmcshNoJezHg9FFrwypzQEl/FENRZKByOyaqgzJHn4RLJmWu0yTaP5gBCjYXnFvJCngNvVGnJ
9DtXDopzQ8E4xRG9WRjiQjyOOJNXQFwhfOAEOvCajhE7C9iZeH5x6GjwyzaZ+Q1wN06YjzAaiA4e
AtvTP/QxUBoV+/iFtAtKmf3qds+DcjgM6NnYkm98MB+B+ufVHgvvPnoasyc94RfMYWyt12vHkSvA
IAZkmprFnEE66X8Y/6GWnWEpoBqaKcFD+J+ls5JMFTJx0D/xOEM7wAzRwIkMEs+0KZOBTUHI/WOg
OaZPecdhYOT3qeAYouYYHuiG65K11BgB3ZF4hXH50oZLicJ0EUM7b6OXiM7ga8IJcrI6l1ADhjYf
T7CDicW8yMDQMUNJ0ZYxOgb+EXCIRea5SdjDonPcJU7oGeuugld1RbDSKjDJJPNCiaVgpDWgywkz
4pHoO/aOhSlZTa0iKfw6BE40rYRa3fHGUVoYZodfhsJOCA76QpoKe8aINEYRAEj2Q2iE7t8MhY89
MD5S3OhLAOfhHFr0xUEUksxCLJ3MIJ8cUeQiFYRHpa3bCRdTXBTLRw+TcgmO6S5lNNGQIGHasCNL
0BQTuJIyVYFx5E6QiWmJIBsT3EAY2foAd4c0jUVqAClYSwmhImEvBfFDUsCmjGcQQXLjTGw24nQ2
8Bo/3nxN23wFgKeEDYOQ3jew2+csYW5eECQdZD2x7CiL13hzEmLNCc+xYVwXyXyk/6QQSLFDhk1m
8tXiWTETrR5x6Wg6VylGjzLlYrScKZYSlXI+U+KcmqI8RoiEWBAM2TSh/NuHmCgS1PT2sXZe7xh0
571fWBRx79H8Ra8oJVAZL5d8+EFSAGQAWVvHk9DDcsh09Jp3RJEX/NZQwoGxKUdekSLbZciHoAgp
adYkRIxJ1DVTU215skuabJElO4SGLQKoVsTQbXvc22vHPIAC1BRw5x7xBaiCCRiKSTRiDSTPYzNZ
DXkacExOLplwQVEgARMV+o79B+S2RZiEU9oLTtD0tW3NI6MRFXP8BHsgo9SW3BBixLvIu45FsNhW
oeoTzC++YaOeEHZvTEf8LyeyIjEhm81stOADstimsIfSPyj4AG9EVbsaMrX9hEcGo6aK3hJcoAQx
yIEpMazfkKGeGPmLzHhzilkmRMH9hq35MLZYEnZZ4HCK9QnjKZgbeUtoo5GJ7dOkV4rb9U5OvC6U
/TZIlE82lEM0aAFVybg4ONUgy8vhF1I17Ja3YXlQ8nhhPsxyb8Asv4kZoeZSFqWrrTh63Z0NNKE5
T9VThjpEPk857FfNWDigiXGErFFciLE0jVF4Yyyx4S0Uo76628xWMuUdMm2O4Knfc38HOsAkwHBe
9iAM+AbipzeJDzC8BDfnQ94wkGQllSLeytt6nd7W61dQsG2SgCW3XRxiOboHahSog6BHK+2q7dZ6
naKwjhMC4suqKK3AYT+ml58CstJ+jojChe13X/Czr8w/TjClyS3zr0z66za62UIHzar8dh5BEpot
YwFLNZbf7PMAOEK92CayuYRXZjs+xfEuRDgk0JxCO4qAovHcJwP3iSCLfvToAiC3a6DamPmkg69t
G81t1EEqjO2rdBMKGn7XwcJ9Zz36CCsfx1jdauVv4eRwUE1hPeYYJgALYioACP4SYN/xPryDkyQx
GRgYP1TbWCb4eTvNcajT4F/OVed8cGpoBG3xzcqYn4hjS5jJa8p6eyNM5uqUdsczuwJxJfsNMuqh
/FfUjSC9aL+2+AG7rPydDsFzwGgLWBi0pQ1vaGMEvTEp2IEvqSHgnwg2gR2qwT4tRYop2jiEKeby
Fl5dYEhNMPKRMQPGNw4BI9O7ADcAEHXnf/1cgPxbfoH1P4FXZH0SE8wfuQL0nfUfLpVKkfWfXI7j
srD+l8olsz/Xf/6OX8HQNOsZOdqaETWFiTSTCoo8nljH0aisTgu/cKkkRNaj0dkc6YnCL9lkjsvl
0b0iq1LhFzEvJaQkugUHWrUKvySEXCJ7hB7ovC4ZhV9Go9Ex5FuYE3SdGuVG2Zd/ex5qq6gpPyER
UBhqBuxQQ09e4DTd5xky5mS1kDge8sJ0bEBMsrDgjRCBET7GmNInCMHw8QhpvQKX1VdxLpbOMOYa
CZdZdC5HorwOOxzJg8hBVxprEtOvH0RMXoWECEMevcTMiaQoqNFVFNms1qTAIYdRXx1TLDKLCXyA
QjuGU+4B22QavRRlU0cedWFsyOIx/ON8GCKKsJvPVLOA3FEEM5RMIWCRWG5khBn6KJ2DR1wshZ4d
j3kdg3yJDSHnOIqnYiS21IypqfOC9LxBBEzV8DGhWoHTVwyStbLIkLcwJvbLqMGL8twscHmEso1/
KoluMPUnvKgtCwnkkyAYKUQ+hg51gvdh40XhFy6RktIJOgbI4bQkhxgjRVodwz9RUTZoDIZQ4/gB
TTF5tIaNNhbwCDCKZBwjgkQnEvBaIZNNABGktTQ0tOUzDCnwh1QA7I4VmjyDKAJ9iHFpaYaHPbok
1XMZG6dfMmJezPt7wDhwaRlEi6yY8JeZcJ5WBYWf6SE8dunFMpJGIxQ+Btra+HKxRN7mERg/BkFT
JFGyWxCTUlJE3AW6zKQsHbU0vQCEPvahcezpLOYEZ/CZSdKDUzLvsiVukUkmAsVT7uTx1OOgFLLN
Z3BQmTCNxHiSkxWFZ8978LIh6RIyWZIRysGJCId4lzAvoOwQIkEI4bb1vB0gqu4thfy3IXC9Fy/y
LIAdag/I5x35bGaTgB7IsqrPrQDkbc9MCT4Q8UxFQCLxr5sT7JfhkZATjgKT68gztzgojBkWiyS6
b8wrx8iMCUqwl+HcsjT1mTaZ2NLEhhgg0jbsm4l+PLJBPHwTJoEmzNwwUV1dg5xa/4BQhDx8iwnr
Ixktg8yFsYqEqTIqSKr4EnucyxKmLggAr+yw0GRDfGogtH0UsHuyjeBiQhCdbuWhV5iZJ7IoSqrD
HKqmSh/lGcw1XrWQFAEr2ZnrqVQmlXmJIQPW5MfSs0foYFm+BRU0bUEk0M/BPfsEHOkuovbMtMVY
ULrhyRgdStZSklQySZLOJEF6DpFthoXyS8zCOwch2/lZQyb1SEESGasbD+WTqPILLrjJnjCjFF43
pYJ9gYUqKZfF8sGaRCzx2ZJWVhTjXlCkkeWyCgh/zGC2FibYbVUrCENLRvYhBYSQQ9CDshq3hMca
uKSA/EvJEHiEWFCIJ3JIiHupj+2L8IslMuaMRzp5y7vYkBfRGNojIqtYJg8V5FwEJ413YqbtTno0
mZQapSXeFsVcLptNp4/9faHNxVBzQH4xQu9xHqsk+hTjKCcdSTkb3BGXzqWQ+Ed6UJJ169knIF1b
IuEQfj9Fngz0YXQ0Go54pxlG30ozUbKQr0ulC2ap7Y35xEfCrgdrsZo6dmhOiO0hVCowiUizAXbH
4gOv2funE8wO0GveaYVtCJzMS6swEB15JmZeCpt5GWYuR2eaquG5FumeNdB1tCON5wpvRMrY/+TN
iFPi2J5deK4VeHW9RDJROsZyE7OkVNANMhOxDVPgXnDI/9kmSpayUJBDRKQ4LEftH6XTqdTQMznh
oZQSMgL3QkWiuUmAjE4NJ4wc/OMUtqVsYJJ5sQJB8u94J2HItWLzCcRb4Wdq3e7UwrbmTviNXMr8
HhvQIzU3zGGPCeKQCwstv6HxiimwTa+4su6Fdo/RDaSpnrGTENSpth3v51LHGrLR8tt8kV8UDXh0
IUvLyC9kXQ/jELG1RcQjoSM+rWCjuUsHeSx4V6s7VjeU9iJlywkf+i64YweGpw6ZGlvQeHn58AHv
4kCGOI96SEkJC2Q5EDkRJMIhwyqxWMKaFeKfMExXm3Uwbm+RSmkPQ8K4b3poPn8DC0Ew921/I5V6
8aJbKMDgioam+z0PXDaf95VlYugtGjRdFqYeTf0ma9ELjpqB77H9Em83+0jTqAPIHsUeqO0MIa/z
2G8PbBVUO4SaT0Ngh/stw+nrVNruFEiEd8hd2sWRpllBQ+p1q2mLmWUbUj6YjGvX0bn+8iFmmlFN
98va93o3biiAKE7MMS78U+yloCljheCpMJGEafgVNnTYLsiVXqDEQfkC+75PwJr6+mfdkiBr+hrT
iWAm1Chw8Sjnis0tat2v+H2QHApsQvyeCW2bAYG5uaHWsrZac0d4t1r5uYNlr9/2+C8cAf7j2vhO
/DeZSLjx3wyO/6a5BPcz/vt3/D59FDUBhA0DY3764RP8YRReHZ8cSOoBPEAWz+kHhvk0Qx4BI0zg
DHjr5GBujaL5g1PyFFJhTw7AksKH2jFUrJ8c4Il7Ikqwn4/M4oisyhbSt1ET8Zp0wh1g2JZsKdIp
bP6ztwy2gS0/xcmLT0hXTeHrvycHprVWJGTuSaiZiSGNTg4oB7tLF4B1nKD9CexFhCQvwwIob5oI
AJiKpFVTshOh8BuPcYg6ptuPafjw4LRS7952mThTLJdb/WaPaReb1atPcf3004Q7LWMDEu9fpAat
iVNRsdkK+aeywXgSnol7ZcYQopynLYgiHpyWJ5pmSpA2S0ExMEIRBlbjeZXupKTZs+CnMJpB25FR
q8iUxaf38Bi87oGO45EHp/5Fud5Vl0GOC/Nf/0mSdMkiXT6fT8Cjli6p0Kdeuc1w3FEankGNODPu
tMt2xS457oZJJpPoTS6Xw+3GKX230dqxkPFIoPeivGBkEVHAMcq3jkGx0qg3YQSq3S4hffK0izQK
UpuIlMnTTyTI5wCC2wMbihvjQrCx8j7tm/Dl6Jn0Catdyshz+vAAO0Zw1iK4ed7ndEeLiDpJ4FBw
bdQO6proA6fThwd4GL33fvDC3ID4WNR9v9kMsfjdLtP7T3HoGxDM7ToOhDl9p3eGhibdAZp5aJqe
klFClA+MAXF18BjY1UnQDVWhDpDNUR6nCL0EUNsGjU6YSr1TLfdanYE9ct7ZQoYPY0N7afcF2cgO
HjjAaBOSFDsg1EClPOQgKJ3SFAiXKzx+ngPT64A6jFH0zLxPxDOgw4kP/Tz9REwQshUBSRVzQiZW
HFLY3SzTT3FSLlgePky80BHu9gSDeVVu7yq+AEP34PSmgf7sLKOQMld4amwvYxnaA49a7eG/u0oR
bw0SbEFauDd7lE8mkklfHQaeQO/KEx79l0zsAjKBhTpD5lH1Gr1kcMV+xUOWOBmKwLzDQ2uqchTf
bTBtt1nHSQYbEx1VsXkJbO3ghNRGowPG1JG+wJYtEiCQd3vAIGtTkCaagjjs5GCtzY2YqIGKiUkr
HuoebENvsk5G5/oODPs63T+hilhLQr8bQ930iyUdHtkIqzjX7gAWFk8OuAPIm0N/sfWBkLYkHT/1
odrCROSVnfihQVN3YFhBr/bAESD81VhOtF1kbMOWQfRah+wSvLCBmAvwJOmkflRRuTotshXbDMU2
lfXhStk1lditBb6jVBB0kmKDoOA2nLvkTphULhPFsKP3tsjS36aEPAgkM5ngHFClpauQgh2t4lg4
MnQsX1skRG4WHUEN2wcsOM4M76F6Ra9RK4pK5KB6s6U50XLU93fI4NwTHUfOEaZKTnckBPLWN6ow
NgV7EwnsnxGkUtvbrvDeoZt2lxFgAWQkwzlQTLdWjCYzWQYxGjLLNAYZxsiR0GYMiBoZ2WAgLySR
4cdILJhg//GWF0CM8bMquP08/kY9TeSGRukeQzgMGYQggywyTVXW2KizSWGbVdA9Gkd0emcvDNDe
MTwSqVEFtQGWIP6i7/vUebN6a9vARJGnTssbli1SwSlbnQd1OrZVX1fpbSjijD/jrY1z2V6vXYYi
Hu7BCNg2AWUGSp0osaYpn9gWEO3EgVPXY8o6phLFwA0So+L4Bv3B7scny4BLe2Iib2aC73tgU9g3
dA45913Mt85tkSwFkPs4AIzbwMG3wdjaJhSgaxGPJ04Rca07jDSOc0IVT9zTIaXvGWEWmJzIJxmu
6Vvsjr2TbdCcqbRuu63yJbXcUy4mFK6dsPsqN3lYgZzA/HZ+sDmBiFZ7uniCyciMQtYvw5u26ee0
BoKItzbsv7khH3hnQb9T32XoAJiD04tuq/lds2YrZp5W8IsNFPHTgy1APUzrxtAci5dsX2Z4UYQj
Y6hAx2ITp0vBp0Lpu3fYTEHNQXxI1wsNmGe0WUsxo/DmTzWoY1ozqrZE3DTi5wrykS0NS1iQqhBH
x+6tiwwmYAQksTBhBORxC7xhrJlKs4td+jHsPICq3t2lxAOOMXW8bIMccWYpIxsJVb4zeAh0z3Te
ktGctNN0GT+3ICVqwEkMsqIwTnoyTqpHuEVB7tt7X2PMhnmNeqxBkr9kmEynWryq9wa4S7BbCLDJ
Qy7+iAFTlSGmKqiccqWJvX0Z8pDhHAhb09XbiPNxLMH08QQJJ3gsbhM+ECMhv1UKmCR2MBgNg29A
YdvW0qlkDysuOtRWB6dMEQoA1ebqAlL0EG443uBVvgh7MnvoABOxoCPyOVOALKv4JRt9BoLekHyT
wbOkcGCrB/yM2hD7WBgbUknT1xtiCGI1BPWAaiJSl7rhtsz2aJ1PcRi000/k2CvGNIRg3OvB/Lw4
QcyQ5bhELmpI4L0DuQ+A6UHWxUlddEE1BAn4/Uy0/h/92x7//7EHAL0e/09mk6lMIP6fymQzP+P/
f8eP7CcrtusnLOUEXpfjvIh8VOcgnl9PiCGhGSenoibM4fC+2ONcMtZd+jxkF3DO38EhSLChTn4N
sZ5MC/doINwafuuGG9231DrH7+m1+xJsMPzGE83D+7V5c60K7k5Z1JXQ3FAi1NI5eX4Juyek2Aeu
nPBLHmnrkWQJE1z6mZ5PUniGDeWwjhEFg50tsJBRDioIAYuDkGcjsVgsRKHbx5p8+4aaeYE39AXd
x+OcJEQbdA58AUihcAwfIxIKhU9OQwgA3ZET+ugU06ZhsDeWTBUiueQcGxzU/faN7ZADNZgRshsk
McbSE2Xwvi8oCAfXOFSRTIEepfJMi9AN2Pjh589wEIsh4ZBMKP7lt0+nB+zX+DgCKz+AG/sbosRv
/Ew/ZiPsJ7hWLLg8hcsxvjyAy8e5BjcH7AG6+SV1dMy+fAEYX8NhDzL4YAE/NnAWS8V9jA+FgbUi
iuWXr5FnqNWFhaACC4vE8xkbgfACfWROkM3DvnibQY+WofCzw5UxrNGvZNOKIdsmxBIXmYU0OLDi
3LeGNEMGoqcAxMBCQdAdwqEhz9IL5jQP91I/Ew65QUYsZayTP3599i7X2DGiF4hZ+V8RSwy/oOEV
VABTz1vKibyEX/4AHtg+XZGRFWK/AGNEbexEGt77ihBE06nKI16ERbeTU/jXJoPDlt427ap9Qwk/
09kPNZ22ySytKvjUzxDLszibfkqo3ISIEYu9NpY8BrxMybLTouzA4wlL3+NVvx0IUAh2lV3kjWkL
Xf2DFPYOB+tEOXEJ9hiLJwhFILIMJUQYCVMl/EIHl7qnLBxCpEpGrde4OvkCQsHbrB0++/zlmWSM
sPYyERvBPF7YVvrla+HL13BkAxgJT/UNGUkaVAAfjQTpFDA3CXi4i5GsegIeP8CX377ha+StIhHz
1VP3D689THqFDFuS/Xn66zPIDBds+OVTnL7yVsMtoFqQsOmtQ+YxqoNf2JYyrUTsZMyLcHlysFlx
mxm9xYJenP4Rjj1oshpibQGIGei12ewphcxjTVHqqqWBgAg9D6UJv5A1A8mTGXINJmwE5+UVWJK1
wr7g48ACGodIB5j6lrH2niP0bMdoXqj4B92E1O4hG7ff2Jtuga/cZx7Gsh/iYaM3J6f+Ax3AJ5Hs
kk7u8me2Qq/YgiNe7UJUZvzOW+FPJ87b8GeWRKZQFbaIQ5OsfxM6DMoVsIPTHB6mkxM2sB7EfmY9
sR/ssbKFYB1n+QeVrg26vWqnXmQC5ZAq6ENGOTkfzD2oA6uNP0i0TQxwrV3fnvte3h2iCjjbnMad
RVuk2pWI5BKBNFANF/0UhzbQ/wS+QwUo4bwRdxDYLfPJ1Hk38wAyy1HjePT8p6C9HJzS54ABquMi
4J17NGP4IDi9yHM6wSxtPAbH9VebG2Oy+ELf2azifeuwT6LAYTw2+aqq4m3UBZvB2Bd3Zr6CCfFP
g5icdvBjB4L7dguX/PEafI/E3Gik36kzceDhkTx2mvqjwLIvm+3RZdrvtAa6YqMZvyoJNvTFO0mQ
yRScMhEWL/nCX4X8JUu33vPgvMiGX8cQbMwNDM/5GSw++AISGL2tkBiS7G6zi0Sib9tYiSwC7Zp+
iDK47oYEB46GAPcf9jFajjBHFi6d3AwcCYUmAazOnTY1N9VmjQwGFwSWVC/EosY2cvgZpCqN3wRs
MFzAziR9cY94xMbime1quOkkIKedd2A+VhcIzBXe1S4ZIdacD2eyxUaIapDgJZHS+BIpcPy3QkKR
RIy5DZA9/n4EnWMLvQoFexIt/JVmfPpHFb7njJgCBDgghoQ4H3LQtE/8COoeXICNPJMTBJFh0ur2
kKLTxHUB2CJGPiQpj9bklAbnUDun+0iuSZYti4mVvZ32u7sXpL/j5gFfE5M16OzRVO0vmNOg2FcY
FNckR4S3TawzWVKoSraPpJVE03574rZBrA2svswJ++3btje2ODj2Q+uq8lZArrSyB9nJUUA0cM0S
IpcdsyTy0YYa9taDlcs3VAM6xSRidCP3QZVj9qrriV0Oin1hvYkJSM748wDoA2fJHckf2z2QxZNT
wI09lMX90HK641/I3qNT9nht6ZkNK9A9uwYYaZ6x2Zyu8P1yJBMiG0yD2trCSIjNfui03y6TWGyQ
gHSmEu7//u//wwbCCN+b/CNn3pNYge0aujae/zl42vVui7rZ4S0yBxVDuO82YN8sR0abImQbxW2r
eAet7LwHaq3BykowJ5L6afTcT9YVV7bnTroW8zrwXolJ7Po/o1UgPBWw7LfwoiIL0y0sRMhP9OUJ
4ScLTr0C30YzyQmL+CXrxI3Ifdg9PcoZS/SWvHQ8bTLnwrYnsWt84+zh1oqeYS/2yrXt4/5s24yF
AAzH8EQCk4OojX32ED1CLYgssTzC7vmioY/YljNmoT+IZeFkzf76HKiLnf/Pf4TD/kO19u8wadzt
cKV6Ve1V2e/hDBagg/FSVpF8jUEqDGgrEs8gDW+0BxXRc81WOq6/83qDxL4O+31Dbyxktxu6iQQB
hop46runae2Kf70F3WDc7M/j7Kn2VyIOdnVg3oCN4C7tVojg2Vpva0M/XOgQOsJs/L3T6veq3ZMv
CKIdiaI+gLsQftWNw8rxf/0n5Hbb8SkWlrxZ/O0bu6I/gTxQfImX7ndVQIXzCU9ZfzmcV74F5tjQ
BSj51TYPu13wlP45OuVdlMcl80mnLNJaimytfX276xQHv58XG/XmudPBXb3zIb27nwg2nM4HnEcV
Zh2ZSnNF2XgOqx3Y6YDnc0Nuk5CjefIFwQgEvLZzOzIIYVL425JFYOUgPKLZPavtQe1+hWYB9Hcz
Kci2iRwAZBUdAYCp3dBEXtlqxngWYbaKElncLjKCJMLmkzc2C3Ym8lW9nr1rvGxk0SA8iaewAYeU
Q5D81e1smDdX9GddgLlN0hNPPOeRe8cltAF4I+qM7izyVQ54fnJKLwhiv/320b7HPBs41989r3+M
Wdk57dcZSJJk5fSTxYtt1GiTLJffyhNNFpzTBX1C0g+Q5H5s9au/x4A+mUpO4/Wu/mxFx7XZSE9O
dvTMtehls4sDPydBJtsSTvXXOvleKMkTMQoA9yxMouEneddbUPUv9bJkWfOLJ/HtK5khDgx6RMvJ
R8Dv2ze7b9Q0Ddn3377hAuHffqNUQn1FMNjw9/nAPpzYCQ64iW+sp1cCGZBd5LcbxFzw2TMDyPcm
KA9H8FGkYXd9xcfbVMhSr4kUfQmT488LuH+fN4V5wSbBZ58SK3i0ND6Wkvis7goA7Q9Gj1zDyo0/
vZDE3chbZwXl1PfUWcSh6YeBdRParGOY262SLPFPSZ/MhUWbwIz5DrU/s9g/63fqbIF1UqLcEEkw
qezV8MCOtj6eUGZxuS/sQxsnnAbwxoPF7sxBZR3VKzhFRvJ4bmAznt293OpXT855ZFtb9yyUsIXA
dN1c/tivPTfX8/VIC56MZElshBTUZFOvh32JBC6J2rzBz0DueZbw+52rrsQbwoS+fCbKqfCqLowg
HVeD8/R3qLwIVmV1yh/2rPuOmgtDKkDAbtndxWfqQPuMF4/D+B1zhbWPxA99ZxqEvSYJlhsn9Pjs
oDyjs3gfZcX24VMN2Dzs1G37yGMA7WsC+Trvt4Y+s4ebAx88rp+aBa/ZEbYJQdaf3fVeZDy4K83f
txzoudF2+69rfNr8Z3sxnGU36m0lq12PRTKgqQFtIX/Wn6ZrTdAjPGJ2fGnTa3vVFnmDGUK8RO83
PfY2o0HW2owRDO8B8hva1LVU3NPHYdBPNrngmLyBz06EWFI9gv+EvdXfyntwj5iOwA7Ogq3E3BJy
jBFhHQGHJ5Lcby5tWUX6a63KTYnxSrh6i+GJurUxersh7BKBCMqXbSI64pfIkW0y110dcFMGf3Wz
A7dgg9PDX0HG2ydyqvUrgVPIntv0BnG1kB8SsVpej8ACNF8qB2FalV/IYx51BwGW9aHGG/STIj00
vqFXmWMvvvuu+QTiB3VAhky/Aos3N9i3Lsc+f4e5y9pcERlVs/AJAjGWRIv8OU0/NED9xcnx+fpK
lHofEgdDfQgkBkifB7oJhGGJWWv15JmExgVnWe4ovWYjsD2Vnnbuzf96letoUBeXdVhtL37dzFLy
ZSRSUGQb/N4su2WdF6oHFmhI2DqY8uhPiPzAMNuyJjczqQCY2yD94DRw3URSsQg+OcWCmJ/DEwtv
5RA/kyXjAohlbwrs88vPI+B//n7+fv5+/v7S3/8DwYPPQQDsAQA=
