#!/usr/bin/env bash
# Add a loopback-only HAProxy listener for Nginx to proxy WebSocket upgrades to.
set -euo pipefail

[[ $EUID -eq 0 ]] || { echo 'Run as root: sudo bash configure-haproxy-8080.sh' >&2; exit 1; }
config=/etc/haproxy/caliph-ssh-ws.cfg
service=caliph-haproxy-sshws.service
marker='# BEGIN CALIPH LOCAL 8080 WEBSOCKET FRONTEND'

[[ -f $config ]] || { echo "HAProxy config not found: $config. Install Caliph SSH-WebSocket first." >&2; exit 1; }
if grep -Fq "$marker" "$config"; then
  echo 'The local HAProxy 8080 frontend is already configured.'
  exit 0
fi
if ss -H -ltn | awk '$4 ~ /:8080$/ {found=1} END {exit !found}'; then
  echo 'TCP port 8080 is already in use; refusing to change the existing service.' >&2
  exit 1
fi

backup="${config}.bak.$(date -u +%Y%m%dT%H%M%SZ)"
cp -a "$config" "$backup"
cat >> "$config" <<'HAPROXY'

# BEGIN CALIPH LOCAL 8080 WEBSOCKET FRONTEND
# Nginx may proxy authorized WebSocket upgrades to this loopback-only listener.
frontend caliph_ws_8080_local
    bind 127.0.0.1:8080
    default_backend caliph_ws
# END CALIPH LOCAL 8080 WEBSOCKET FRONTEND
HAPROXY

if ! haproxy -c -f "$config"; then
  cp -a "$backup" "$config"
  echo "Invalid HAProxy config; restored backup from $backup" >&2
  exit 1
fi
if ! systemctl restart "$service"; then
  cp -a "$backup" "$config"
  systemctl restart "$service" || true
  echo "Could not restart HAProxy; restored backup from $backup" >&2
  exit 1
fi

echo 'Configured HAProxy on 127.0.0.1:8080 for the existing SSH WebSocket backend.'
echo "Backup: $backup"
echo 'Port 8080 is loopback-only and was not opened in the firewall.'
