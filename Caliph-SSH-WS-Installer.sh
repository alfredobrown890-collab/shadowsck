#!/usr/bin/env bash
# Caliph SSH / SSH-over-WebSocket installer
# Ubuntu 24.04/26.04 or Debian 12/13; designed for fresh SSH-WebSocket ports.
# Does not configure an open HTTP CONNECT proxy or change the administrator's SSH port.
set -euo pipefail

[[ $EUID -eq 0 ]] || { echo 'Run as root: sudo bash Caliph-SSH-WS-Installer.sh' >&2; exit 1; }
[[ -r /etc/os-release ]] || { echo 'Cannot identify this Linux distribution.' >&2; exit 1; }
. /etc/os-release
case "${ID:-}:${VERSION_ID:-}" in
  ubuntu:24.04|ubuntu:26.04|debian:12|debian:13) ;;
  *) echo 'Supported systems: Ubuntu 24.04/26.04 or Debian 12/13.' >&2; exit 1 ;;
esac
command -v ss >/dev/null || { echo 'Install iproute2 first.' >&2; exit 1; }

for file in /etc/haproxy/caliph-ssh-ws.cfg /etc/ssh/sshd_config.caliph-vpn /etc/systemd/system/caliph-sshd-backend.service /usr/local/sbin/caliph-ssh-account; do
  [[ ! -e $file ]] || { echo "Existing Caliph SSH-WebSocket file found: $file. Refusing to overwrite." >&2; exit 1; }
done
for port in 80 8880 18088 2222; do
  if ss -H -ltn | awk -v suffix=":$port" '$4 ~ (suffix "$") {found=1} END {exit !found}'; then
    echo "TCP port $port is already in use. Refusing to replace an existing service." >&2
    exit 1
  fi
done
if getent group vpnusers >/dev/null; then
  echo 'Group vpnusers already exists. Refusing to reuse an existing account group.' >&2
  exit 1
fi
if grep -RqsE '^[[:space:]]*DenyGroups.*vpnusers' /etc/ssh/sshd_config /etc/ssh/sshd_config.d 2>/dev/null; then
  echo 'SSH already has a vpnusers restriction. Review it before installing.' >&2
  exit 1
fi

cat <<'NOTICE'
This adds SSH-over-WebSocket on TCP 80 and 8880.
VPN logins use a private SSH backend; public/admin SSH configuration is preserved.
WebSocket requests accept any HTTP Host header and return 101 after a valid upgrade.
This does not make third-party proxy servers forward traffic and does not create an open HTTP CONNECT proxy.
NOTICE
read -r -p 'Type INSTALL to continue: ' confirmation
[[ $confirmation == INSTALL ]] || { echo 'Cancelled.'; exit 1; }

export DEBIAN_FRONTEND=noninteractive
apt-get update
apt-get install -y ca-certificates haproxy openssh-server python3 iproute2
getent group vpnusers >/dev/null || groupadd --system vpnusers

install -d -m 0755 /etc/ssh
if [[ ! -s /etc/ssh/ssh_host_ed25519_key ]]; then
  ssh-keygen -q -t ed25519 -N '' -f /etc/ssh/ssh_host_ed25519_key
fi

cat > /etc/ssh/sshd_config.caliph-vpn <<'SSHD'
Port 2222
AddressFamily inet
ListenAddress 127.0.0.1
HostKey /etc/ssh/ssh_host_ed25519_key
PidFile /run/sshd-caliph-vpn.pid
UsePAM yes
PasswordAuthentication yes
KbdInteractiveAuthentication no
PermitRootLogin no
AllowGroups vpnusers
AllowTcpForwarding yes
AllowAgentForwarding no
X11Forwarding no
PermitTunnel no
GatewayPorts no
PermitTTY no
PrintMotd no
ClientAliveInterval 30
ClientAliveCountMax 3
Subsystem sftp internal-sftp
SSHD
/usr/sbin/sshd -t -f /etc/ssh/sshd_config.caliph-vpn

cat > /etc/systemd/system/caliph-sshd-backend.service <<'UNIT'
[Unit]
Description=Caliph private SSH backend for SSH-over-WebSocket
After=network.target
[Service]
Type=simple
RuntimeDirectory=sshd-caliph-vpn
RuntimeDirectoryMode=0755
ExecStartPre=/usr/sbin/sshd -t -f /etc/ssh/sshd_config.caliph-vpn
ExecStart=/usr/sbin/sshd -D -e -f /etc/ssh/sshd_config.caliph-vpn
Restart=on-failure
RestartSec=2
NoNewPrivileges=true
PrivateTmp=true
ProtectHome=true
[Install]
WantedBy=multi-user.target
UNIT

install -d -m 0755 /usr/local/lib/caliph
cat > /usr/local/lib/caliph/ssh-ws-proxy.py <<'PY'
#!/usr/bin/python3
import asyncio, base64, hashlib, struct

BIND = '127.0.0.1'
PORT = 18088
SSH_HOST = '127.0.0.1'
SSH_PORT = 2222
GUID = '258EAFA5-E914-47DA-95CA-C5AB0DC85B11'
MAX_FRAME = 16 * 1024 * 1024

def frame(op, data=b''):
    n=len(data)
    if n<126: header=bytes((128|op,n))
    elif n<=65535: header=bytes((128|op,126))+struct.pack('!H',n)
    else: header=bytes((128|op,127))+struct.pack('!Q',n)
    return header+data

async def send_frame(writer, lock, op, data=b''):
    async with lock:
        writer.write(frame(op,data))
        await writer.drain()

async def copy_stream(reader, writer):
    while True:
        data=await reader.read(65536)
        if not data: return
        writer.write(data)
        await writer.drain()

async def ws_input(reader, ssh, client, lock):
    while True:
        a,b=await reader.readexactly(2)
        op,masked,size=a&15,bool(b&128),b&127
        if size==126: size=struct.unpack('!H',await reader.readexactly(2))[0]
        elif size==127: size=struct.unpack('!Q',await reader.readexactly(8))[0]
        if size>MAX_FRAME:
            await send_frame(client,lock,8,struct.pack('!H',1009)); return
        mask=await reader.readexactly(4) if masked else b''
        data=bytearray(await reader.readexactly(size))
        if masked:
            for i in range(size): data[i]^=mask[i&3]
        if op==8:
            await send_frame(client,lock,8,bytes(data[:125])); return
        if op==9: await send_frame(client,lock,10,bytes(data))
        elif op in (0,1,2):
            ssh.write(data); await ssh.drain()

async def ws_output(reader, client, lock):
    while True:
        data=await reader.read(65536)
        if not data: return
        await send_frame(client,lock,2,data)

async def close(writer):
    if writer and not writer.is_closing():
        writer.close()
        try: await writer.wait_closed()
        except (ConnectionError,OSError): pass

async def handle(reader, writer):
    ssh=None; tasks=[]
    try:
        try: raw=await asyncio.wait_for(reader.readuntil(b'\r\n\r\n'),10)
        except (asyncio.IncompleteReadError,asyncio.LimitOverrunError,asyncio.TimeoutError):
            writer.write(b'HTTP/1.1 400 Bad Request\r\nConnection: close\r\nContent-Length: 0\r\n\r\n')
            await writer.drain(); return
        lines=raw[:-4].decode('latin1').split('\r\n')
        req=lines[0].split()
        headers={}
        for line in lines[1:]:
            if ':' in line:
                key,value=line.split(':',1); headers[key.strip().lower()]=value.strip()
        connection={x.strip().lower() for x in headers.get('connection','').split(',')}
        if len(req)!=3 or req[0].upper()!='GET' or headers.get('upgrade','').lower()!='websocket' or 'upgrade' not in connection:
            writer.write(b'HTTP/1.1 400 Bad Request\r\nConnection: close\r\nContent-Length: 0\r\n\r\n')
            await writer.drain(); return
        try: ssh_reader,ssh=await asyncio.wait_for(asyncio.open_connection(SSH_HOST,SSH_PORT),5)
        except (OSError,asyncio.TimeoutError):
            writer.write(b'HTTP/1.1 502 Bad Gateway\r\nConnection: close\r\nContent-Length: 0\r\n\r\n')
            await writer.drain(); return
        key=headers.get('sec-websocket-key')
        if key:
            accept=base64.b64encode(hashlib.sha1((key+GUID).encode()).digest()).decode()
            reply='HTTP/1.1 101 Switching Protocols\r\nUpgrade: websocket\r\nConnection: Upgrade\r\nSec-WebSocket-Accept: '+accept+'\r\n\r\n'
        else:
            reply='HTTP/1.1 101 Switching Protocols\r\nUpgrade: websocket\r\nConnection: Upgrade\r\n\r\n'
        writer.write(reply.encode('ascii')); await writer.drain()
        if key:
            lock=asyncio.Lock()
            tasks=[asyncio.create_task(ws_input(reader,ssh,writer,lock)),asyncio.create_task(ws_output(ssh_reader,writer,lock))]
        else:
            tasks=[asyncio.create_task(copy_stream(reader,ssh)),asyncio.create_task(copy_stream(ssh_reader,writer))]
        _,pending=await asyncio.wait(tasks,return_when=asyncio.FIRST_COMPLETED)
        for task in pending: task.cancel()
        await asyncio.gather(*tasks,return_exceptions=True)
    except (ConnectionError,asyncio.IncompleteReadError,OSError,asyncio.CancelledError):
        pass
    finally:
        for task in tasks:
            if not task.done(): task.cancel()
        if tasks: await asyncio.gather(*tasks,return_exceptions=True)
        await close(ssh); await close(writer)

async def main():
    server=await asyncio.start_server(handle,BIND,PORT,limit=16385)
    print(f'SSH WebSocket bridge on {BIND}:{PORT}; SSH backend {SSH_HOST}:{SSH_PORT}',flush=True)
    async with server: await server.serve_forever()

if __name__=='__main__': asyncio.run(main())
PY
chmod 0755 /usr/local/lib/caliph/ssh-ws-proxy.py

cat > /etc/systemd/system/caliph-ssh-ws.service <<'UNIT'
[Unit]
Description=Caliph SSH-over-WebSocket bridge
After=network.target caliph-sshd-backend.service
Requires=caliph-sshd-backend.service
[Service]
Type=simple
User=nobody
Group=nogroup
ExecStart=/usr/bin/python3 /usr/local/lib/caliph/ssh-ws-proxy.py
Restart=on-failure
RestartSec=2
NoNewPrivileges=true
PrivateTmp=true
ProtectHome=true
ProtectSystem=strict
User=nobody
Group=nogroup
[Install]
WantedBy=multi-user.target
UNIT

cat > /etc/haproxy/caliph-ssh-ws.cfg <<'HAPROXY'
global
    log /dev/log local0
    user haproxy
    group haproxy
    maxconn 4096
defaults
    log global
    mode tcp
    option dontlognull
    timeout connect 5s
    timeout client 1h
    timeout server 1h
frontend caliph_ws_80
    bind 0.0.0.0:80
    tcp-request inspect-delay 3s
    acl raw_ssh req.payload(0,4) -m str SSH-
    acl http_request req.proto_http
    tcp-request content accept if raw_ssh or http_request
    use_backend caliph_ssh if raw_ssh
    default_backend caliph_ws
frontend caliph_ws_8880
    bind 0.0.0.0:8880
    tcp-request inspect-delay 3s
    acl raw_ssh req.payload(0,4) -m str SSH-
    acl http_request req.proto_http
    tcp-request content accept if raw_ssh or http_request
    use_backend caliph_ssh if raw_ssh
    default_backend caliph_ws
backend caliph_ssh
    server ssh_backend 127.0.0.1:2222
backend caliph_ws
    server ws_backend 127.0.0.1:18088
HAPROXY

install -d -m 0755 /etc/ssh/sshd_config.d
cat > /etc/ssh/sshd_config.d/99-caliph-vpn-deny.conf <<'SSHMAIN'
DenyGroups vpnusers
SSHMAIN
/usr/sbin/sshd -t
if systemctl is-active --quiet ssh.service; then systemctl reload ssh.service; fi

cat > /etc/systemd/system/caliph-ssh-connection-cap.service <<'UNIT'
[Unit]
Description=Delete an SSH account if its concurrent connection cap is exceeded
After=network.target caliph-sshd-backend.service
[Service]
Type=simple
ExecStart=/usr/bin/python3 /usr/local/sbin/caliph-ssh-connection-cap.py
Restart=always
RestartSec=1
NoNewPrivileges=true
PrivateTmp=true
[Install]
WantedBy=multi-user.target
UNIT

cat > /usr/local/sbin/caliph-ssh-connection-cap.py <<'PY'
#!/usr/bin/python3
import os, pwd, subprocess, time
LIMIT_FILE='/etc/ssh/caliph-connection-limits'
PROC='/proc'

def load_limits():
    result={}
    try:
        with open(LIMIT_FILE,encoding='ascii') as f:
            for line in f:
                fields=line.split()
                if len(fields)==2 and fields[1].isdigit():
                    try: result[fields[0]]=(pwd.getpwnam(fields[0]).pw_uid,int(fields[1]))
                    except KeyError: pass
    except FileNotFoundError: pass
    return result

def proc_info(pid):
    try:
        with open(f'{PROC}/{pid}/status',encoding='ascii') as f:
            uid=int(next(x for x in f if x.startswith('Uid:')).split()[1])
        with open(f'{PROC}/{pid}/cmdline','rb') as f:
            title=f.read().split(b'\0',1)[0].decode('utf-8','replace')
        return uid,title
    except (OSError,StopIteration,ValueError): return None

def enforce():
    configured=load_limits()
    if not configured: return
    uid_to_name={uid:name for name,(uid,cap) in configured.items()}
    sessions={name:set() for name in configured}
    for entry in os.scandir(PROC):
        if not entry.name.isdigit(): continue
        info=proc_info(entry.name)
        if not info: continue
        uid,title=info
        name=uid_to_name.get(uid)
        if name and (title.startswith(f'sshd-session: {name}@') or title.startswith(f'sshd: {name}@')):
            sessions[name].add(entry.name)
    for name,pids in sessions.items():
        cap=configured[name][1]
        if cap<1 or len(pids)<=cap: continue
        print(f'Connection cap exceeded for {name}; deleting account and sessions',flush=True)
        subprocess.run(['/usr/bin/pkill','-KILL','-u',name],check=False)
        subprocess.run(['/usr/sbin/userdel',name],check=False)
        try:
            with open(LIMIT_FILE,encoding='ascii') as f: lines=[line for line in f if line.split()[:1]!=[name]]
            tmp=LIMIT_FILE+'.tmp'
            with open(tmp,'w',encoding='ascii') as f: f.writelines(lines)
            os.chmod(tmp,0o600); os.replace(tmp,LIMIT_FILE)
        except OSError as e: print(f'Could not remove cap entry for {name}: {e}',flush=True)

if __name__=='__main__':
    while True:
        try: enforce()
        except Exception as e: print(f'Connection-cap scan failed: {e}',flush=True)
        time.sleep(0.25)
PY
chmod 0755 /usr/local/sbin/caliph-ssh-connection-cap.py
install -o root -g root -m 0600 /dev/null /etc/ssh/caliph-connection-limits

cat > /usr/local/sbin/caliph-ssh-account <<'ACCOUNT'
#!/usr/bin/env bash
set -euo pipefail
limits=/etc/ssh/caliph-connection-limits
valid_user(){ [[ ${1:-} =~ ^[a-z][a-z0-9._-]{2,31}$ && ! ${1:-} =~ ^(root|admin|daemon|nobody|ubuntu)$ ]]; }
show_usage(){ echo 'Usage: caliph-ssh-account create|delete|list'; }
case ${1:-} in
create)
  read -r -p 'Username: ' username
  username=${username,,}
  valid_user "$username" || { echo 'Use 3-32 lowercase letters, digits, dot, underscore, or hyphen; do not use a reserved name.' >&2; exit 2; }
  ! getent passwd "$username" >/dev/null || { echo 'That Linux account already exists.' >&2; exit 2; }
  read -r -s -p 'Password: ' password; printf '\n'
  read -r -s -p 'Confirm password: ' confirmation; printf '\n'
  [[ -n $password && $password == "$confirmation" && $(printf '%s' "$password" | wc -c) -le 255 && ! $password =~ [[:cntrl:]] ]] || { echo 'Passwords must match, be non-empty, and contain no control characters.' >&2; exit 2; }
  read -r -p 'Expiry in days (1-365): ' days
  [[ $days =~ ^[0-9]+$ ]] && (( days>=1 && days<=365 )) || { echo 'Expiry must be 1-365 days.' >&2; exit 2; }
  read -r -p 'Maximum simultaneous SSH connections (1-50; breach deletes account) [1]: ' cap
  cap=${cap:-1}
  [[ $cap =~ ^[0-9]+$ ]] && (( cap>=1 && cap<=50 )) || { echo 'Connection limit must be 1-50.' >&2; exit 2; }
  expiry=$(date -u -d "+$days days" +%F)
  useradd -M -g vpnusers -s /bin/sh "$username"
  if ! printf '%s:%s\n' "$username" "$password" | chpasswd; then userdel "$username"; exit 1; fi
  unset password confirmation
  chage -E "$expiry" "$username"
  printf '%s %s\n' "$username" "$cap" >> "$limits"
  chmod 0600 "$limits"
  cat <<DETAILS
Account created.
Username: $username
Password: (the password you entered)
Created: $(date -u +%F)
Expires: $expiry
Concurrent connections: $cap (exceeding the cap deletes the account)
SSH over WebSocket: <VPS_HOST>:80 or <VPS_HOST>:8880
Server/Host: <VPS_HOST>
Payload:
GET / HTTP/1.1[crlf]Host: <VPS_HOST>[crlf]Connection: Upgrade[crlf]Upgrade: websocket[crlf][crlf]
Direct SSH accounts are blocked on the public administrator port 22.
Replace <VPS_HOST> with a hostname or IP that routes to this VPS.
DETAILS
  ;;
delete)
  username=${2:-}
  valid_user "$username" || { show_usage >&2; exit 2; }
  id -nG "$username" | tr ' ' '\n' | grep -Fxq vpnusers || { echo 'Not a Caliph VPN SSH account.' >&2; exit 2; }
  pkill -KILL -u "$username" 2>/dev/null || true
  userdel "$username"
  awk -v user="$username" '$1 != user' "$limits" > "$limits.tmp"
  chmod 0600 "$limits.tmp"; mv "$limits.tmp" "$limits"
  echo "Deleted $username and its sessions."
  ;;
list)
  vpn_gid=$(getent group vpnusers | cut -d: -f3)
  getent passwd | awk -F: -v gid="$vpn_gid" '$4==gid {print $1}' | while read -r username; do
    [[ -n $username ]] || continue
    cap=$(awk -v user="$username" '$1==user {print $2}' "$limits")
    printf '%s | cap %s | ' "$username" "${cap:-unknown}"
    chage -l "$username" | awk -F': ' '/Account expires/ {print $2}'
  done
  ;;
*) show_usage; exit 2 ;;
esac
ACCOUNT
chmod 0755 /usr/local/sbin/caliph-ssh-account

cat > /etc/systemd/system/caliph-haproxy-sshws.service <<'UNIT'
[Unit]
Description=Caliph HAProxy listeners for SSH and SSH-over-WebSocket
After=network.target caliph-ssh-ws.service
Requires=caliph-ssh-ws.service
[Service]
Type=simple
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

haproxy -c -f /etc/haproxy/caliph-ssh-ws.cfg
systemctl daemon-reload
systemctl enable --now caliph-sshd-backend.service caliph-ssh-ws.service caliph-ssh-connection-cap.service caliph-haproxy-sshws.service

if command -v ufw >/dev/null && ufw status | grep -q 'Status: active'; then
  ufw allow 80/tcp
  ufw allow 8880/tcp
fi

systemctl --no-pager --full status caliph-sshd-backend.service caliph-ssh-ws.service caliph-haproxy-sshws.service caliph-ssh-connection-cap.service
echo
echo 'SSH-WebSocket install complete.'
echo 'TCP 80 and 8880 carry SSH-over-WebSocket; VPN accounts cannot log in through public port 22.'
echo 'Port 22 remains available only as already configured for administrator access.'
echo 'Use: caliph-ssh-account create | delete USER | list'
echo 'Allow TCP 80 and 8880 in the VPS provider firewall if required.'
