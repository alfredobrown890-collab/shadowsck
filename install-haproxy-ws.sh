#!/usr/bin/env bash
# Install an isolated HAProxy TCP bridge on loopback for the existing Caliph SSH-WebSocket service.
set -euo pipefail

[[ $EUID -eq 0 ]] || { echo 'Run as root: sudo bash install-haproxy-ws.sh' >&2; exit 1; }
command -v ss >/dev/null || { echo 'Install iproute2 first.' >&2; exit 1; }

backend_port=18088
frontend_port=8080
config=/etc/haproxy/caliph-ssh-ws.cfg
unit=/etc/systemd/system/caliph-haproxy-ws.service

if [[ -f $config && -f $unit ]] && systemctl is-active --quiet caliph-haproxy-ws.service; then
  echo 'The Caliph HAProxy WebSocket listener is already installed and active.'
  exit 0
fi
[[ ! -e $config && ! -e $unit ]] || {
  echo 'A Caliph HAProxy config or unit already exists. Review it before changing anything.' >&2
  exit 1
}
if ! ss -H -ltn | awk -v suffix=":$backend_port" '$4 ~ (suffix "$ ") || $4 ~ (suffix "$" ) {found=1} END {exit !found}'; then
  echo "No TCP listener found on port $backend_port. Install and start the Caliph SSH-WebSocket service first." >&2
  exit 1
fi
if ss -H -ltn | awk -v suffix=":$frontend_port" '$4 ~ (suffix "$ ") || $4 ~ (suffix "$" ) {found=1} END {exit !found}'; then
  echo "TCP port $frontend_port is already in use. Refusing to replace the existing service." >&2
  exit 1
fi

export DEBIAN_FRONTEND=noninteractive
apt-get update
apt-get install -y haproxy
install -d -o root -g root -m 0755 /etc/haproxy

cat > "$config" <<'HAPROXY'
global
    log /dev/log local0
    user haproxy
    group haproxy
    maxconn 1024

defaults
    log global
    mode tcp
    option dontlognull
    timeout connect 5s
    timeout client 1h
    timeout server 1h

frontend caliph_ssh_ws_loopback
    bind 127.0.0.1:8080
    default_backend caliph_ssh_ws_backend

backend caliph_ssh_ws_backend
    server ssh_ws 127.0.0.1:18088 check
HAPROXY
chmod 0644 "$config"

cat > "$unit" <<'UNIT'
[Unit]
Description=Caliph loopback HAProxy bridge for SSH over WebSocket
After=network.target caliph-ssh-ws.service
Requires=caliph-ssh-ws.service

[Service]
Type=simple
ExecStartPre=/usr/sbin/haproxy -c -f /etc/haproxy/caliph-ssh-ws.cfg
ExecStart=/usr/sbin/haproxy -db -f /etc/haproxy/caliph-ssh-ws.cfg
Restart=on-failure
RestartSec=2
NoNewPrivileges=true
PrivateTmp=true
ProtectHome=true
ProtectSystem=strict

[Install]
WantedBy=multi-user.target
UNIT
chmod 0644 "$unit"

if ! haproxy -c -f "$config"; then
  rm -f "$config" "$unit"
  echo 'HAProxy config validation failed; removed the files created by this helper.' >&2
  exit 1
fi
systemctl daemon-reload
if ! systemctl enable --now caliph-haproxy-ws.service; then
  systemctl disable --now caliph-haproxy-ws.service >/dev/null 2>&1 || true
  rm -f "$config" "$unit"
  systemctl daemon-reload
  echo 'Could not start the loopback HAProxy service; removed the files created by this helper.' >&2
  exit 1
fi

echo 'HAProxy is listening on 127.0.0.1:8080 and forwarding to the existing SSH-WebSocket bridge.'
echo 'The listener is loopback-only; do not expose port 8080 through a firewall or public bind.'
echo 'WebSocket upgrade handling and SSH authentication remain with the existing backend.'
echo 'No SOCKS/CONNECT proxy or fabricated HTTP response has been configured.'
