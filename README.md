# Traefik edge proxy

A hardened Traefik 3 for the DMZ. It terminates TLS for requests from the
internet and forwards them to the internal reverse proxy. It does nothing
else: no Docker socket, no dashboard, no plugins.

Publishing a service means dropping one YAML file into `config/dynamic`.
TLS settings, security headers and limits apply to every service
automatically.

## Contents

| Path | Purpose |
|---|---|
| `compose.yml` | the container: ports, hardening options, limits |
| `image/` | scratch image with the Traefik binary and the static configuration |
| `config/dynamic/` | service files, TLS options, middlewares (mounted read-only) |
| `security/seccomp-traefik.json` | system call allowlist |
| `security/apparmor/traefik-edge` | AppArmor profile |
| `security/egress/` | firewall for the container's outgoing connections |

## Set up a node

Needs Docker with the compose plugin, AppArmor, `nftables` and `python3-yaml`.

1. Load the AppArmor profile. The container does not start without it.

   ```sh
   sudo install -m 0644 security/apparmor/traefik-edge /etc/apparmor.d/traefik-edge
   sudo apparmor_parser -r /etc/apparmor.d/traefik-edge
   ```

2. Create `.env` from `.env.example`. Both values may stay empty.

   | Variable | Meaning |
   |---|---|
   | `ACME_EMAIL` | contact address for the ACME accounts |
   | `ACME_DNS_API_BASE` | URL of the acme-dns server, only for the `leDNS` resolver |

3. Set the public address of this node in the `ports` section of
   `compose.yml`. The file ships with `172.25.22.1`.

4. Install the egress filter (details in
   [security/egress/README.md](security/egress/README.md)).

   ```sh
   sudo security/egress/install.sh
   ```

5. Build and start. The build pulls the official Traefik image once, so the
   node needs access to Docker Hub for it.

   ```sh
   docker compose up -d
   docker compose ps        # STATUS must become "healthy"
   ```

## Publish a service

Copy `config/dynamic/_service.yaml.example` to `config/dynamic/<name>.yaml` and
set the four marked values. Traefik and the egress filter pick the file up
within seconds, without a restart.

```yaml
http:
  routers:
    myapp:                                   # 1. unique name
      rule: "Host(`app.example.com`)"        # 2. public host name
      service: myapp
      tls:
        certResolver: leHTTP01Staging        # 3. test first, then leHTTP01

  services:
    myapp:
      loadBalancer:
        servers:
          - url: "http://10.0.0.10:8080"     # 4. backend address
```

Rules for service files:

- The backend is an IP address. The edge cannot resolve internal names, and
  the egress filter does not allow a host name.
- Do not set `entryPoints`, and do not list `standard-chain` under
  `middlewares`. Both are applied by the entry point.
- A router without `tls.certResolver` gets no certificate, and the TLS
  handshake for its host name is refused.

### HTTPS backend

For a backend that speaks HTTPS, set `serverName` to the host name its
certificate is issued for. Traefik sends it as SNI and checks the certificate
against it, although the URL holds an IP address. `rootCAs` is needed when the
certificate is not signed by a public CA. Put the CA file below
`config/dynamic`, which is `/etc/traefik/dynamic` in the container.

```yaml
http:
  services:
    myapp:
      loadBalancer:
        serversTransport: internal-proxy
        servers:
          - url: "https://10.0.0.10:8443"

  serversTransports:
    internal-proxy:
      serverName: proxy.internal
      rootCAs:
        - /etc/traefik/dynamic/certs/internal-ca.pem
```

### Certificate resolvers

| Resolver | Challenge | Use |
|---|---|---|
| `leHTTP01Staging` | HTTP-01, Let's Encrypt staging | first test of a new service; the certificate is not trusted by browsers |
| `leHTTP01` | HTTP-01 on port 80 | default |
| `leHTTP01_ISRG` | HTTP-01, prefers the ISRG Root X1 chain | |
| `leHTTP01_ec` | HTTP-01, new private key at every renewal | |
| `leTLSALPN` | TLS-ALPN-01 on port 443 | when port 80 is not reachable |
| `leDNS` | DNS-01 through acme-dns | when neither port is reachable from the CA |

`leDNS`: Traefik registers at the acme-dns server by itself. The first request
fails with "CNAME required" and names the record to create:
`_acme-challenge.<domain>` as CNAME to the given target. The next attempt
succeeds. The credentials are stored in `acme-dns.json` in the `cert-store`
volume. With the egress filter this resolver may also need port 53 to public
addresses, see the options in
[security/egress/README.md](security/egress/README.md).

### Optional settings per router

| Setting | Effect |
|---|---|
| `tls.options: intermediate` | also accept TLS 1.2 clients (default is TLS 1.3 only) |
| `middlewares: [security-no-frame]` | send `X-Frame-Options: DENY` |

### Another public port

Traefik listens on 80 and 443 only. A service that clients reach on another
port needs no new entry point: publish the port in `compose.yml` and map it to
443.

```yaml
    ports:
      - "172.25.22.1:8510:443"
```

Routing is by host name, so the service file stays the same. The service must
speak HTTPS on that port. Recreate the container with `docker compose up -d`.

## What every service gets

| Area | Setting |
|---|---|
| Transport | HTTPS only, port 80 redirects; HTTP/2 and HTTP/3 |
| TLS | TLS 1.3, unknown host names are refused (strict SNI) |
| Headers added | HSTS for one year, `X-Content-Type-Options: nosniff`, `Referrer-Policy` |
| Headers removed | `Server`, `X-Powered-By`, `X-AspNet-Version`, `X-AspNetMvc-Version`, `X-Generator`, `X-Runtime`, `X-Redirect-By` |
| Limits per client address | 100 requests per second (burst 200), 100 requests in flight |
| Request path | encoded slashes, backslashes, null bytes and similar are rejected with 400 |
| Forwarded headers | `X-Forwarded-*` sent by clients are replaced |

Defined in `config/dynamic/tls.yaml`, `config/dynamic/middlewares.yaml` and
`image/traefik.yaml`.

## Hardening

| Layer | What it does |
|---|---|
| Image | built from scratch: the Traefik binary, the CA bundle and the configuration. No shell, no package manager. |
| Container | runs as user 65532, read-only root file system, all capabilities dropped, `no-new-privileges`, limits for CPU, memory and processes |
| seccomp | allows 86 system calls. No process start, no executable memory, sockets only for TCP and UDP over IPv4 and IPv6. |
| AppArmor | allowlist of files and network families. Writing is possible only in `cert-store` and `/tmp`. |
| Egress filter | the container reaches the backends from the service files and TCP 443 on public addresses, nothing else |
| Configuration | static configuration is part of the image; the dynamic directory is mounted read-only |

Consequences:

- `docker exec` cannot start a shell. Only `traefik healthcheck` runs in the
  container.
- WebAssembly plugins and the Docker provider do not work.
- Environment variables and command line flags for Traefik are ignored,
  because a configuration file exists.

## Operation

```sh
docker compose ps                         # state and health
docker compose logs -f traefik            # Traefik log and access log
sudo nft list table inet traefik_edge_egress    # egress rules and reject counter
```

The access log is one JSON object per request. `ClientHost` is the client
address. The redirects on port 80 and refused TLS handshakes are not logged.
Docker keeps 100 MB of log (`logging` in `compose.yml`).

### Backup

Back up the `cert-store` volume. It holds the ACME account keys, the
certificates and, for `leDNS`, the acme-dns credentials in `acme-dns.json`.
Nothing in it belongs in this repository.

### Change the static configuration

Edit `image/traefik.yaml` or `.env`, then run `docker compose up -d`. The image
is rebuilt and the container recreated.

### Update Traefik

1. Get the digest of the new version.

   ```sh
   docker pull traefik:vX.Y.Z
   docker image inspect traefik:vX.Y.Z --format '{{index .RepoDigests 0}}'
   ```

2. Set `TRAEFIK_VERSION` and `TRAEFIK_DIGEST` in `image/Dockerfile` and the
   image tag in `compose.yml`.
3. Run `docker compose up -d` on a test node first.
4. Check that the container becomes healthy, that a request through a service
   works and that a certificate is issued with `leHTTP01Staging`.

A new Go version can need a system call that the seccomp profile does not
allow yet. Traefik then fails at start or in a single function. There is no
automated test for this in the repository yet.

## Troubleshooting

| Symptom | Likely cause |
|---|---|
| Container does not start and the error mentions AppArmor | the AppArmor profile is not loaded (step 1) |
| TLS handshake fails for a new service | no `tls.certResolver` in the router, or the host name does not match the rule |
| Browser warns about the certificate | the router still uses `leHTTP01Staging` |
| 502 or 504 from a service | backend not reachable. Check the reject counter of the egress filter and whether the backend is an IP address. |
| 500 from an HTTPS backend | `serverName` or `rootCAs` do not match the backend certificate; the Traefik log names the reason |
| 429 | a client exceeded the rate or in-flight limit. If all clients are affected, a NAT in front hides their addresses: check `ClientHost` in the access log. |
| Old clients cannot connect | they do not support TLS 1.3; set `tls.options: intermediate` for that router |
| Operation fails after an update | AppArmor or seccomp denial. AppArmor logs `apparmor="DENIED" profile="traefik-edge"` in the kernel log; in an LXC container that log is on the Proxmox host. |
