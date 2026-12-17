# Traefik edge proxy

A hardened Traefik 3 for the DMZ. It terminates TLS for requests from the
internet and forwards them to the internal reverse proxy. It does nothing
else: no Docker socket, no dashboard, no plugins.

Traefik has no direct internet access. Its only outgoing requests besides the
backends go to the ACME CA, through a small forward proxy (Smokescreen) that
tunnels to a fixed list of host names.

```
Internet --> Traefik --> internal reverse proxy
               |
               |  network acme-internal (no route to the outside)
               v
           acme-proxy --> ACME CA, TCP 443 only
```

Publishing a service means dropping one YAML file into `config/dynamic`.
TLS settings, security headers and limits apply to every service
automatically.

## Contents

| Path | Purpose |
|---|---|
| `compose.yml` | the two containers: ports, networks, hardening options, limits |
| `image/` | scratch image with the Traefik binary and the static configuration |
| `update/` | pulls a released image and starts it after a trial start on the node |
| `config/dynamic/` | service files, TLS options, middlewares (mounted read-only) |
| `config/certs/` | CA certificates of HTTPS backends (mounted read-only) |
| `config/acme-proxy/` | configuration of the forward proxy and its list of allowed host names |
| `security/seccomp-*.json` | system call allowlists, one per container (shipped inside the image) |
| `security/apparmor/` | AppArmor profiles, one per container (shipped inside the image) |
| `security/egress/` | firewall for the outgoing connections of both containers |
| `tests/smoke/` | quick test of an image with the seccomp and AppArmor profiles |
| `.github/`, `renovate.json` | build, test and release of the image, see [docs/ci.md](docs/ci.md) |

## Installation

### Requirements

| Area | Requirement |
|---|---|
| Host | Ubuntu VM or LXC container with systemd. Developed and tested in an Ubuntu 26.04 LXC on Proxmox. |
| Proxmox LXC | Docker must run in the container. That needs the `nesting` feature, and `keyctl` for an unprivileged container. |
| Software | Docker Engine with the compose plugin (2.24 or newer), `apparmor`, `nftables`, `python3-yaml`, `curl` |
| Registry | read access to the image in ghcr.io: a personal access token (classic) with the scope `read:packages` |
| Inbound | TCP 80, TCP 443 and UDP 443 from the internet reach the node, plus every additional port published in `compose.yml` |
| Outbound | the internal reverse proxy (IP and port); TCP 443 to the internet for the ACME CA and for pulling the images; DNS |
| DNS | the public host names of the services point to the public address of the node |

The firewall in front of the node (DMZ firewall, Proxmox firewall) should
allow exactly the inbound and outbound connections above. The egress filter
installed below enforces the outbound part on the node itself as a second
line.

```sh
sudo apt install docker.io docker-compose-v2 apparmor nftables python3-yaml curl
```

Docker from Ubuntu is enough; the packages of Docker itself work as well:
<https://docs.docker.com/engine/install/ubuntu/>. A node needs neither git
nor access to this repository: everything it needs comes inside the image.

### Steps

1. Log in to the registry and copy the files of the node out of the image.
   Use a path without spaces and keep it: the egress filter remembers where
   the service files are.

   ```sh
   sudo docker login ghcr.io          # user name and the access token
   sudo mkdir -p /opt/traefik-edge
   sudo docker create --name traefik-edge-files ghcr.io/<owner>/traefik-edge:latest
   sudo docker cp traefik-edge-files:/usr/share/traefik-edge/node/. /opt/traefik-edge/
   sudo docker rm traefik-edge-files
   cd /opt/traefik-edge
   ```

   From then on the update script keeps these files up to date, see
   [Update Traefik](#update-traefik).

2. Prepare the host. The script checks the requirements, installs the
   egress filter, creates `.env` and adds the acme-dns host from `.env` to the
   name list of the forward proxy. It starts nothing and can be run again at
   any time, for example after changing `.env`.

   ```sh
   sudo ./setup.sh
   ```

3. Check `.env`.

   | Variable | Meaning |
   |---|---|
   | `EDGE_BIND_IP` | address of the node the public ports are published on. `0.0.0.0` is every IPv4 address; set one address if the node has several. |
   | `EDGE_IMAGE` | image of this repository in the registry, `ghcr.io/<owner>/traefik-edge:latest` |
   | `ACME_DNS_API_BASE` | URL of the acme-dns server, only for the `leDNS` resolver |
   | `ACME_PROXY_URL`, `ACME_PROXY_REPLICAS` | only to use a forward proxy outside of this node, see [below](#use-another-forward-proxy) |
   | `ACME_NO_PROXY` | networks of HTTPS backends, if they are not in the private ranges |

4. Start. The script pulls the released image, installs the seccomp and
   AppArmor profiles that come inside it, tests it on this node in a second
   set of containers without published ports, and only then starts the
   stack with it.

   ```sh
   sudo update/traefik-edge-update
   ```

   To let the node follow new releases by itself, install the nightly timer:

   ```sh
   sudo update/install.sh
   ```

5. Check the result.

   | Command | Expected |
   |---|---|
   | `docker compose ps` | `traefik` is `healthy`, `acme-proxy` is `Up` |
   | `docker inspect -f '{{.AppArmorProfile}}' traefik` | `traefik-edge-<id>`, the id is `EDGE_PROFILE_ID` in `.env` |
   | `sudo nft list table inet traefik_edge_egress` | a table with the chains `egress` and `proxy_egress` |
   | `curl -sI http://<node>/` | `308 Permanent Redirect` to `https://` |
   | `curl -k https://<node>/` | TLS error `unrecognized name`. This is correct: no service is published yet, and unknown host names are refused. |
   | `docker compose logs traefik` | no lines with `ERR` |

6. Publish the first service, see the next section. Use `leHTTP01Staging`
   until a certificate is issued, then switch to `leHTTP01`.

[security/egress/README.md](security/egress/README.md) describes the egress
filter that `setup.sh` installs.

### Files of the node

| Path | Comes from | Changed by updates |
|---|---|---|
| `.env` | you (created by `setup.sh`) | only `EDGE_PROFILE_ID`, `EDGE_PROFILE_DIR` |
| `config/dynamic/*.yaml` except `tls.yaml` and `middlewares.yaml` | you: the service files | never |
| `config/certs/` | you: CA certificates of backends | never |
| everything else (`compose.yml`, `setup.sh`, `update/`, `security/`, `config/dynamic/tls.yaml`, `middlewares.yaml`, `config/acme-proxy/`, the documentation) | the image | yes |

The update script installs the files of a new release together with its
image, after the trial start. A file of the release that you changed on the
node is not overwritten: the script keeps it, writes the new version next to
it as `<file>.release` and says so. Merge the two and delete the
`.release` file; from the next update on the file is updated again. To change
`tls.yaml` or `middlewares.yaml` for good, change them in this repository.

The acme-dns host from `.env` is added to `config/acme-proxy/acl.yaml` at
every update. After a change of `.env`, run `sudo ./setup.sh` and
`docker compose up -d`. If an update changes the units of the egress filter,
the script asks for `sudo ./setup.sh` as well.

### Notes for an LXC container

- AppArmor denials and the reject log of the egress filter are written to the
  kernel log, which is only visible on the Proxmox host. For the filter log
  the host may need `sysctl net.netfilter.nf_log_all_netns=1`.
- `net.ipv4.ip_forward` must be 1 in the container. Docker sets it when it
  starts; `setup.sh` warns if it is not.
- The ports are published on IPv4 only.

## Connect the internal reverse proxy

The edge forwards every published host name to the internal reverse proxy.
One service file per host name, or one with several names in the rule:

```yaml
http:
  routers:
    intranet:
      rule: "Host(`app.example.com`) || Host(`shop.example.com`)"
      service: internal-proxy
      tls:
        certResolver: leHTTP01Staging

  services:
    internal-proxy:
      loadBalancer:
        serversTransport: internal-proxy
        servers:
          - url: "https://10.0.0.10:443"

  serversTransports:
    internal-proxy:
      # A name the certificate of the internal proxy is valid for
      serverName: app.example.com
```

The request keeps its `Host` header, so the internal proxy routes it as
before. Three things change for the internal proxy:

- **Client address.** It sees the edge as the client. Let it trust
  `X-Forwarded-For` and the other `X-Forwarded-*` headers from the address of
  the edge, and from nowhere else. In Traefik that is
  `entryPoints.<name>.forwardedHeaders.trustedIPs`. Without it, its logs,
  rate limits and IP allow lists work on the address of the edge.
- **Its own certificates.** ACME challenges for the public host names now
  arrive at the edge. An internal proxy that gets its certificates with
  HTTP-01 or TLS-ALPN-01 can no longer renew them. Use DNS-01 or a
  certificate of an internal CA there (with `rootCAs`, see
  [HTTPS backend](#https-backend)).
- **Redirects.** Use its HTTPS port as the backend. Its HTTP port usually
  redirects to HTTPS, which the client would follow in a loop.

### Test a node before switching DNS

HTTP-01 and TLS-ALPN-01 only work when the public DNS name already points to
the node. To test before the switch, publish a separate test host name that
points to the new node, with `leHTTP01Staging`. `leDNS` works without inbound
access.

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
certificate is not signed by a public CA. Put the CA certificate into
`config/certs`, which is mounted read-only as `/etc/traefik/certs`. Only CA
certificates belong there, no private keys.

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
        - /etc/traefik/certs/internal-ca.pem
      minVersion: VersionTLS13
      curvePreferences:
        - X25519MLKEM768
```

Connections to HTTPS backends use TLS 1.3 with the post-quantum key exchange
X25519MLKEM768 only: the default transport is set so in
`image/traefik.yaml`, and a `serversTransport` of a service file needs the
two fields above, because it does not inherit them. A backend without
X25519MLKEM768 (it needs OpenSSL 3.5, Go 1.24 or newer) is refused, Traefik
answers with 502. Check a backend before you publish it:

```sh
openssl s_client -connect 10.0.0.10:8443 -groups X25519MLKEM768 -tls1_3 </dev/null 2>&1 \
    | grep -E 'Negotiated TLS1.3 group|alert'
```

`Negotiated TLS1.3 group: X25519MLKEM768` means it works. For a backend that
cannot do it, leave out `minVersion` and `curvePreferences` in its
`serversTransport`; Traefik then logs a post-quantum warning for it.

### Certificate resolvers

| Resolver | Challenge | Use |
|---|---|---|
| `leHTTP01Staging` | HTTP-01, Let's Encrypt staging | first test of a new service; the certificate is not trusted by browsers |
| `leHTTP01` | HTTP-01 on port 80 | default |
| `leHTTP01_ISRG` | HTTP-01, prefers the ISRG Root X1 chain | |
| `leHTTP01_ec` | HTTP-01, new private key at every renewal | |
| `leTLSALPN` | TLS-ALPN-01 on port 443 | when port 80 is not reachable |
| `leDNS` | DNS-01 through acme-dns | when neither port is reachable from the CA |

`leDNS`: set `ACME_DNS_API_BASE` in `.env`, run `sudo ./setup.sh`, which adds
the host name of the acme-dns server to `config/acme-proxy/acl.yaml`, and then
`docker compose up -d` and `docker compose restart acme-proxy`.
Traefik registers at the acme-dns server by itself. The first request fails
with "CNAME required" and names the record to create:
`_acme-challenge.<domain>` as CNAME to the given target. The next attempt
succeeds. The credentials are stored in `acme-dns.json` in the `cert-store`
volume.

`leDNS` checks that the TXT record is visible through the recursive resolver
(Docker, then the resolver of the host) and not by asking the authoritative
name servers directly, because the egress filter allows no DNS traffic to the
internet (`propagation.disableANSChecks` in `image/traefik.yaml`).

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
      - "${EDGE_BIND_IP}:8510:443"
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
| Egress filter | Traefik reaches the backends from the service files and the forward proxy, nothing else |
| Configuration | static configuration is part of the image; the dynamic directory is mounted read-only |

The forward proxy is the official Smokescreen image (distroless, static
binary), pinned by digest. It runs with the same container settings, its own
seccomp profile (72 system calls) and its own AppArmor profile, under which it
cannot write any file. It publishes no port. The egress filter lets it open
TCP 443 to public addresses only, and Smokescreen itself tunnels only to the
names in `config/acme-proxy/acl.yaml` and never to a private address. The
name list knows no ports, so the limit to port 443 comes from the egress
filter alone.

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
docker compose logs -f acme-proxy         # one line per request through the proxy
sudo nft list table inet traefik_edge_egress    # egress rules and reject counter
```

The proxy logs every request as `CANONICAL-PROXY-DECISION` with `allow` and
the reason. In normal operation only the ACME CA appears there; anything else
is a wrong configuration or an intrusion.

The access log is one JSON object per request. `ClientHost` is the client
address. The redirects on port 80 and refused TLS handshakes are not logged.
Docker keeps 100 MB of log (`logging` in `compose.yml`).

### Backup

Back up the `cert-store` volume. It holds the ACME account keys, the
certificates and, for `leDNS`, the acme-dns credentials in `acme-dns.json`.
Nothing in it belongs in this repository.

### Change the static configuration

`image/traefik.yaml` is part of the image. Commit the change and push it: the
CI builds and tests a new image and releases it, and the nodes pick it up
with the next run of `update/traefik-edge-update` (see
[Update Traefik](#update-traefik)). The contact address for the ACME accounts
is the repository variable `ACME_EMAIL` in GitHub.

Values in `.env` are read by `docker compose up -d`.

To try a change without the CI, build the image in a checkout of this
repository and install it with the update script, which also installs the
profiles and the files of the node that the build puts into the image. This
skips every test of the CI:

```sh
update/make-bundle /tmp/node
docker buildx build --load --build-context profiles=security --build-context node=/tmp/node \
    --build-arg ACME_EMAIL=you@example.com -t traefik-edge:local image/
sudo update/traefik-edge-update --image traefik-edge:local --no-pull
```

The build needs both build contexts; without them, it fails with "pull
access denied" for `profiles` or `node`.

### Use another forward proxy

To send the ACME requests through a proxy that already exists in the network,
set its URL in `.env` and switch the local proxy off:

```sh
ACME_PROXY_URL=http://10.1.2.3:3128
ACME_PROXY_REPLICAS=0
```

Install the egress filter with that address, then recreate the containers:

```sh
sudo security/egress/install.sh --bridge br-edge --public-tcp none --allow-tcp 10.1.2.3:3128
docker compose up -d
```

The other proxy has to allow `CONNECT` to the ACME CA
(`acme-v02.api.letsencrypt.org:443`, for tests also
`acme-staging-v02.api.letsencrypt.org:443`) and to the acme-dns server.

### Update the forward proxy

Set the new version and its digest in the `image` line of `acme-proxy` in
`compose.yml`, then run `docker compose up -d`.

```sh
docker pull ghcr.io/stripe/smokescreen:vX.Y.Z
docker image inspect ghcr.io/stripe/smokescreen:vX.Y.Z --format '{{index .RepoDigests 0}}'
```

Check afterwards that the log shows `Self-connection detection initialized`
and that a certificate is issued with `leHTTP01Staging`.

### Update Traefik

Updates are automatic as long as nothing looks risky.
[docs/ci.md](docs/ci.md) describes the workflows in detail.

1. Renovate opens a pull request that sets `TRAEFIK_VERSION` and
   `TRAEFIK_DIGEST` in `image/Dockerfile`. It is merged at the earliest seven
   days after the release on GitHub (status "Traefik release age").
2. The CI builds the image and starts it with the seccomp and AppArmor
   profiles: certificate from a test CA, requests over HTTP/2 and HTTP/3,
   reload, restart. Any AppArmor denial or unexpected refused system call
   fails the test.
3. If the tests pass and Traefik is built with the same Go release as before
   (a patch release such as go1.27.4 → go1.27.5 counts as the same), Renovate
   merges the pull request, and the CI releases the image as `latest`.
4. On each node `update/traefik-edge-update` (by hand or by the nightly
   timer) pulls `latest` and installs the seccomp and AppArmor profiles that
   come inside the image, under names of their own, so the running
   containers keep theirs. The files of the node from the image (see
   [Files of the node](#files-of-the-node)) are used for the trial start and
   installed after it. It starts the new image with them in a second set
   of containers without published ports and, if Traefik becomes healthy,
   recreates the containers with the new image and profiles. If Traefik does
   not become healthy, the previous image and profiles are started again.

The image and its profiles are one unit: a new Go runtime that needs another
system call comes with a changed profile in the same image, tested together
in the CI. A node never runs an image with profiles it was not tested with.

A new Go release (go1.27 → go1.28) can need a system call or a file that the
profiles do not allow yet. Such a pull request gets the label
`profiltest-noetig` and is neither merged nor released automatically. What to do then:
[docs/ci.md](docs/ci.md#label-profiltest-noetig).

```sh
sudo update/traefik-edge-update                 # update now
sudo update/traefik-edge-update --trial-only    # pull and test, change nothing
sudo update/traefik-edge-update --rollback      # back to the image and profiles before
systemctl status traefik-edge-update.service    # result of the last timer run
docker image inspect traefik-edge:current --format '{{ json .Config.Labels }}'
```

`--rollback` also puts back the files of the node the last update replaced.

Installed profiles: `/etc/apparmor.d/traefik-edge-<id>`,
`/etc/apparmor.d/smokescreen-edge-<id>` and
`/var/lib/traefik-edge/profiles/<id>/`. Those of the current and of the
previous image are kept, older ones are removed.

## Troubleshooting

| Symptom | Likely cause |
|---|---|
| `docker compose` reports `required variable EDGE_BIND_IP is missing` | there is no `.env`, or it lacks the value (step 3) |
| Container does not start and the error mentions AppArmor | the profile named by `EDGE_PROFILE_ID` in `.env` is not loaded: `sudo apparmor_parser -r /etc/apparmor.d/traefik-edge-<id> /etc/apparmor.d/smokescreen-edge-<id>` |
| `docker compose up` reports that the image `traefik-edge:current` is missing | no image was installed yet: run `sudo update/traefik-edge-update` (step 4) |
| The update script cannot pull the image | no registry login for root (`sudo docker login ghcr.io`), or the token expired |
| The update script says the image has no profiles | the image was built before the profiles were shipped in the image; release a newer one |
| The update script says the profiles do not match the label | the image was changed after the CI built it; do not use it |
| The update script says the image failed before | it did not become healthy after a switch and is skipped since. Check `docker compose logs traefik`, then `sudo rm /var/lib/traefik-edge/failed` to retry |
| No certificate, Traefik logs `Request rejected by proxy` | the host is not in `config/acme-proxy/acl.yaml`, or the proxy was not restarted after a change |
| No certificate, Traefik logs a proxy connection error | the `acme-proxy` container is not running, or `ACME_PROXY_URL` is wrong |
| TLS handshake fails for a new service | no `tls.certResolver` in the router, or the host name does not match the rule |
| Browser warns about the certificate | the router still uses `leHTTP01Staging` |
| 502 or 504 from a service | backend not reachable. Check the reject counter of the egress filter and whether the backend is an IP address. |
| 500 from an HTTPS backend | `serverName` or `rootCAs` do not match the backend certificate; the Traefik log names the reason. If the proxy log shows the backend address, its network is missing in `ACME_NO_PROXY`. |
| 429 | a client exceeded the rate or in-flight limit. If all clients are affected, a NAT in front hides their addresses: check `ClientHost` in the access log. |
| Old clients cannot connect | they do not support TLS 1.3; set `tls.options: intermediate` for that router |
| Operation fails after an update | AppArmor or seccomp denial. AppArmor logs `apparmor="DENIED" profile="traefik-edge-<id>"` in the kernel log; in an LXC container that log is on the Proxmox host. Go back with `sudo update/traefik-edge-update --rollback`. |
