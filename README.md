# shadowsck

`shadowsck` currently provides a Caliph SSH-over-WebSocket installer for a dedicated VPS. It does **not** provide a general-purpose SOCKS proxy or listener on port 8080 by default.

## VPS installation

The installer supports Ubuntu 24.04/26.04 and Debian 12/13. It installs a private SSH backend and a WebSocket bridge, with HAProxy listeners on TCP ports **80** and **8880**. The bridge is restricted to the private SSH backend; it is not an open HTTP CONNECT or arbitrary-destination proxy.

> **Important:** The installer requires TCP port 80 to be free and binds it directly. It does not configure Nginx, port 443, or port 8080. If Nginx or another service already uses port 80, do not stop or replace it to run this installer. Configure and review a deliberate reverse-proxy design separately before deployment.

1. Start with a supported, updated VPS and keep an existing administrator SSH session open. Confirm you have provider-console access in case of a configuration problem.
2. Review `Caliph-SSH-WS-Installer.sh` before running it. The installer checks for port conflicts and existing Caliph files, asks for the literal confirmation `INSTALL`, and refuses unsupported distributions.
3. Run the installer as root from a local checkout:

   ```bash
   git clone https://github.com/alfredobrown890-collab/shadowsck.git
   cd shadowsck
   less Caliph-SSH-WS-Installer.sh
   sudo bash Caliph-SSH-WS-Installer.sh
   ```

4. If the VPS provider has a network firewall, allow inbound TCP 80 and 8880. The installer adds UFW rules for those ports only when UFW is active. Keep your existing administrator SSH access available; the installer does not change the administrator SSH port.
5. Create a dedicated, time-limited account using the installed account manager:

   ```bash
   sudo caliph-ssh-account create
   sudo caliph-ssh-account list
   ```

   Remove an account when it is no longer needed:

   ```bash
   sudo caliph-ssh-account delete USERNAME
   ```

   Accounts are restricted to the `vpnusers` group and the private SSH backend. The configured concurrent-session cap is enforced by deleting the account and terminating its sessions if exceeded; choose a cap that matches your use case.

6. Check service health and listening sockets:

   ```bash
   sudo systemctl --no-pager --full status \
     caliph-sshd-backend.service caliph-ssh-ws.service \
     caliph-ssh-connection-cap.service caliph-haproxy-sshws.service
   sudo ss -ltnp
   ```

The installer accepts a valid WebSocket upgrade and forwards its stream to the local SSH backend. It does not return a fabricated success response for invalid requests, and it does not forward arbitrary SOCKS destinations.

## Optional Nginx-to-HAProxy WebSocket listener

For an installed Caliph setup, `configure-haproxy-8080.sh` adds a **loopback-only** HAProxy frontend on `127.0.0.1:8080` that routes to the existing SSH WebSocket backend. This is a private Nginx upstream, not a public SOCKS proxy or a fake-response endpoint. Valid SSH authentication is still required by the backend.

Review and run the helper on the VPS:

```bash
less configure-haproxy-8080.sh
sudo bash configure-haproxy-8080.sh
```

The helper refuses if 8080 is already occupied, backs up the HAProxy config, validates the configuration, and restarts the Caliph HAProxy service. It does not alter public listeners or firewall rules. Keep Nginx and HAProxy on distinct listening addresses/ports; this does not resolve a port-80 conflict with an existing Nginx listener.

If Nginx already terminates TLS on 443, an example WebSocket location in the existing HTTPS server is:

```nginx
location /ssh-ws {
    proxy_pass http://127.0.0.1:8080;
    proxy_http_version 1.1;
    proxy_set_header Upgrade $http_upgrade;
    proxy_set_header Connection "upgrade";
    proxy_set_header Host $host;
    proxy_read_timeout 1h;
}
```

Validate and reload Nginx using your distribution's normal procedure. TLS is terminated by Nginx in this example; port 8080 itself is plaintext and bound only to loopback. Do not expose it directly to the internet.

## Network and security notes

- Use only on a VPS and network you administer, and only for authorized access.
- Do not expose an unauthenticated, unrestricted SOCKS or CONNECT proxy to the internet. This project’s SSH accounts are the access control for the SSH-over-WebSocket service.
- The installer is designed for fresh listeners and refuses when TCP ports 80, 8880, 18088, or 2222 are already occupied. Review the script and your SSH, firewall, and reverse-proxy setup before installation.
- This project does not configure TLS termination on port 443 or integrate with an existing Nginx instance automatically.
