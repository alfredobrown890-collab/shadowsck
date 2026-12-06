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

The installer prompts for a hostname, certificate email, panel username and password, then requires you to type `INSTALL`. It installs the panel, SSH-WebSocket bridge, Nginx, and other listed VPN services. It refuses to overwrite an existing setup or occupied listener ports; read the script carefully before use.

### Create and manage accounts

After installation, visit the panel URL printed at completion (`https://YOUR_HOSTNAME/panel/`) and sign in with the panel credentials supplied during setup. Use the panel's account-management interface to create and revoke accounts. Account creation is already part of the installer-provisioned panel; the HAProxy helper below does not add a separate account database or bypass backend authentication.

## Optional HAProxy listener on loopback port 8080

The SSH-WebSocket bridge installed by the VPS script listens on port 18088. If you want Nginx to proxy to HAProxy instead, the optional helper installs HAProxy and configures a TCP pass-through listener bound only to `127.0.0.1:8080`, forwarding to that existing bridge:

```bash
less install-haproxy-ws.sh
sudo bash install-haproxy-ws.sh
```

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
