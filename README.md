# shadowsck

`shadowsck` includes `Caliph-VPS-Installer.sh` for setting up the Caliph VPS services. The installer includes an account-management web panel and SSH-over-WebSocket service.

## VPS installation

Review the installer before running it. It supports fresh Ubuntu 24.04 or 26.04 servers and requires a DNS hostname that resolves to the VPS. Keep an existing administrator SSH session open and ensure you have provider-console access before installing.

# shadowsck

`shadowsck` includes `Caliph-VPS-Installer.sh` for setting up the Caliph VPS services. The installer includes an account-management web panel and SSH-over-WebSocket service.

## VPS installation

Review the installer before running it. It supports fresh Ubuntu 24.04 or 26.04 servers and requires a DNS hostname that resolves to the VPS. Keep an existing administrator SSH session open and ensure you have provider-console access before installing.

```bash
git clone https://github.com/alfredobrown890-collab/shadowsck.git
cd shadowsck
less Caliph-VPS-Installer.sh
sudo bash Caliph-VPS-Installer.sh

```
TO REMOVE

```bash
#!/usr/bin/env bash
set -Eeuo pipefail

if [[ $EUID -ne 0 ]]; then
    echo "Run this script as root: sudo bash uninstall-caliphvpn.sh"
    exit 1
fi

echo "=========================================="
echo "       CALIPHVPN COMPLETE UNINSTALL"
echo "=========================================="
echo
echo "This will remove:"
echo "Xray, HAProxy, Nginx, OpenVPN, Squid,"
echo "Stunnel, Certbot, badvpn and their configs."
echo
echo "SSH and Ubuntu networking will be preserved."
echo
read -r -p 'Type REMOVE to continue: ' CONFIRM

if [[ "$CONFIRM" != "REMOVE" ]]; then
    echo "Uninstallation cancelled."
    exit 0
fi

BACKUP="/root/caliphvpn-uninstall-backup-$(date +%Y%m%d-%H%M%S)"
mkdir -p "$BACKUP"

echo "[1/7] Backing up existing configurations..."

for path in \
    /etc/nginx \
    /etc/haproxy \
    /etc/xray \
    /etc/openvpn \
    /etc/squid \
    /etc/stunnel \
    /usr/local/etc/xray \
    /etc/systemd/system/xray.service \
    /etc/systemd/system/xray.service.d
do
    if [[ -e "$path" ]]; then
        cp -a --parents "$path" "$BACKUP/" 2>/dev/null || true
    fi
done

echo "[2/7] Stopping VPN and proxy services..."

SERVICES=(
    xray
    haproxy
    nginx
    openvpn
    openvpn-server@*
    openvpn-client@*
    squid
    stunnel4
)

for service in "${SERVICES[@]}"; do
    systemctl disable --now "$service" 2>/dev/null || true
done

echo "[3/7] Removing custom Xray systemd services..."

rm -f /etc/systemd/system/xray.service
rm -rf /etc/systemd/system/xray.service.d
rm -f /etc/systemd/system/badvpn*.service
rm -f /etc/systemd/system/udpgw*.service

systemctl daemon-reload
systemctl reset-failed || true

echo "[4/7] Removing installed packages..."

apt-get purge -y \
    certbot \
    python3-certbot \
    haproxy \
    nginx \
    nginx-common \
    libnginx-mod-stream \
    openvpn \
    squid \
    squid-common \
    squid-langpack \
    stunnel4 || true

echo "[5/7] Removing custom Xray and badvpn files..."

rm -f /usr/local/bin/xray
rm -f /usr/bin/xray
rm -rf /usr/local/etc/xray
rm -rf /usr/local/share/xray
rm -rf /var/log/xray

find /usr/local/bin /usr/bin -maxdepth 1 \
    \( -name 'badvpn*' -o -name '*udpgw*' \) \
    -type f -delete 2>/dev/null || true

echo "[6/7] Removing CaliphVPN configurations..."

rm -rf /etc/xray
rm -rf /etc/haproxy
rm -rf /etc/nginx
rm -rf /etc/openvpn
rm -rf /etc/squid
rm -rf /etc/stunnel

rm -f /etc/default/haproxy

rm -rf /var/log/haproxy
rm -rf /var/log/squid
rm -rf /var/cache/squid

echo "[7/7] Removing Xray user and installer repository..."

if id xray >/dev/null 2>&1; then
    userdel -r xray 2>/dev/null || userdel xray 2>/dev/null || true
fi

if getent group xray >/dev/null 2>&1; then
    groupdel xray 2>/dev/null || true
fi

rm -rf /home/ubuntu/shadowsck

systemctl daemon-reload
systemctl reset-failed || true

echo
echo "=========================================="
echo "       UNINSTALLATION COMPLETED"
echo "=========================================="
echo
echo "Configuration backup: $BACKUP"
echo
echo "Remaining matching services:"
systemctl list-units --type=service --all |
    grep -Ei 'xray|haproxy|nginx|openvpn|squid|stunnel|badvpn' || true

echo
echo "SSH was not intentionally removed."
echo "A VPS reboot is recommended."

### Create and manage accounts

After installation, visit the panel URL printed at completion (`https://YOUR_HOSTNAME/panel/`) and sign in with the panel credentials supplied during setup. Use the panel's account-management interface to create and revoke accounts. Account creation is already part of the installer-provisioned panel; the HAProxy helper below does not add a separate account database or bypass backend authentication.

## Optional HAProxy listener on loopback port 8080

The SSH-WebSocket bridge installed by the VPS script listens on port 18088. If you want Nginx to proxy to HAProxy instead, the optional helper installs HAProxy and configures a TCP pass-through listener bound only to `127.0.0.1:8080`, forwarding to that existing bridge:

```bash
less install-haproxy-ws.sh
sudo bash install-haproxy-ws.sh


It checks that the backend is listening and that port 8080 is free, validates its dedicated HAProxy configuration, and creates a separate systemd service. It does not replace the main HAProxy service or alter public listeners/firewall rules. Port 8080 is plaintext on loopback; do not expose it publicly.

For Nginx already terminating TLS on port 443, add a dedicated location to the existing HTTPS `server` block (choose a path that does not collide with your current locations):

```nginx
location /ssh-ws {
    proxy_pass http://127.0.0.1:8080;
    proxy_http_version 1.1;
    proxy_set_header Upgrade $http_upgrade;
    proxy_set_header Connection "upgrade";
    proxy_set_header Host $host;
    proxy_read_timeout 1h;
    proxy_buffering off;
}
```

Check the Nginx configuration with `sudo nginx -t`, then reload it using `sudo systemctl reload nginx`. The existing VPS installer configures Nginx itself; review its generated site before adding another location to avoid overlapping routes.

## Proxy behavior and security

This setup is an authenticated SSH-over-WebSocket path—not a general SOCKS or HTTP CONNECT proxy. HAProxy passes the client stream to the existing bridge; that bridge handles a valid WebSocket upgrade and SSH backend, which enforces its configured account authentication. It does not accept arbitrary proxy destinations or fabricate `101 Switching Protocols` / `200 OK` responses for invalid requests. Do not deploy an unauthenticated open proxy or misrepresent a response as successful when the requested service is unavailable.

TLS is terminated by Nginx on 443 in the example above. The loopback HAProxy connection to `127.0.0.1:8080` is unencrypted and should remain local. Use only on infrastructure you administer and keep the VPS, firewall, and account credentials secured.
