# Egress filter for the Traefik edge containers

Limits which connections the Traefik container and its forward proxy can
open. If Traefik is taken over, the attacker reaches the configured backends
and the forward proxy, and nothing else in the DMZ, the internal networks or
the internet.

The rules are generated from the service files in `config/dynamic`. Traefik
mounts that directory read-only, so it cannot widen its own filter.

This is the second line. The DMZ firewall in front of the host should enforce
the same restrictions, because it still holds when the host itself is taken
over.

## What the containers may reach

Traefik (bridge `br-edge`):

| Destination | Allowed |
|---|---|
| Backend addresses from the service files | the exact IP and port |
| The forward proxy, over the bridge `br-edge-acme` | yes |
| Public addresses | no |
| Private, loopback and link-local addresses | no, unless listed as a backend |
| The host itself | no |

Forward proxy (bridge `br-edge-out`):

| Destination | Allowed |
|---|---|
| Public addresses | TCP 443 |
| Private, loopback and link-local addresses | no |
| The host itself | no |

Nothing is routed out of `br-edge-acme`, the bridge between the two
containers. Which host names the proxy tunnels to is decided by the proxy
itself (`config/acme-proxy/acl.yaml`); this filter only sees addresses.

Answers to incoming connections are not affected. Refused connections are
counted and logged with the prefix `traefik-egress reject:` in the kernel log.
Traefik never tries other destinations by itself, so an entry there means a
wrong service file or an intrusion.

Backends are read from:

- `http.services.*.loadBalancer.servers[].url`, plus `healthCheck.port`
- `http.middlewares.*.forwardAuth.address`
- `tcp.services.*.loadBalancer.servers[].address`
- `udp.services.*.loadBalancer.servers[].address`

A backend must be an IP address. A host name is reported as a warning and not
allowed.

## Install

`setup.sh` in the root of the repository runs the install script below
together with the other host preparation. Use the script here directly for
other options.

Needs `nftables` and `python3-yaml`.

Docker, with the three bridge names from `compose.yml`:

```sh
sudo security/egress/install.sh
```

This is short for the options `--bridge br-edge --public-tcp none
--proxy-bridge br-edge-out --internal-bridge br-edge-acme`.

Rootless Podman with pasta, where `edge` is the user that runs the container:

```sh
sudo security/egress/install.sh --uid edge
```

Use a user that does nothing else, because all its connections are filtered.

The script copies the generator to `/usr/local/sbin/traefik-edge-egress` and
installs three systemd units:

| Unit | Purpose |
|---|---|
| `traefik-edge-egress.service` | loads the rules at boot, before Docker or Podman |
| `traefik-edge-egress.path` | watches `config/dynamic` |
| `traefik-edge-egress-update.service` | reloads the rules after a change |

Run `install.sh` again after moving the checkout or updating the script.

If the networks already existed before the bridge names were set, recreate
them once with `docker compose down && docker compose up -d`.

## Daily use

Nothing to do. Dropping, changing or removing a service file updates the rules
within a second. Subdirectories of `config/dynamic` are not watched; after a
change there run `sudo systemctl start traefik-edge-egress-update.service`.

```sh
# What would be allowed, and warnings about the service files (no root needed)
security/egress/traefik-edge-egress --dynamic-dir config/dynamic --bridge br-edge show

# Active rules and the counter of refused packets
sudo nft list table inet traefik_edge_egress

# Result of the last update
journalctl -u traefik-edge-egress.service -u traefik-edge-egress-update.service
```

## Options

Passed to `install.sh`, which writes them into the units.

| Option | Effect |
|---|---|
| `--bridge NAME` | filter Traefik's traffic, routed in from this bridge (Docker, rootful Podman) |
| `--proxy-bridge NAME` | bridge of the forward proxy: TCP 443 to public addresses only |
| `--internal-bridge NAME` | bridge between Traefik and the proxy: nothing is routed out of it |
| `--uid USER` | filter connections opened by this user (rootless Podman) |
| `--public-tcp PORTS` | TCP ports Traefik may reach on public addresses directly, default `443`, `none` with a forward proxy |
| `--public-udp PORTS` | UDP ports Traefik may reach on public addresses, default none |
| `--allow-tcp IP:PORT` | additional destination for Traefik, for example a forward proxy outside of this host; repeatable |
| `--resolver IP` | DNS server the container may query on port 53, repeatable |

DNS: with Docker the daemon resolves names from the host, so the container
needs no resolver. With `--uid` the servers from `/etc/resolv.conf` are allowed
by default.

## Limits

- A connection that is already open stays open after its backend is removed
  from the service files, until it is closed.
- The forward proxy can open TCP 443 to every public address, because the
  addresses of the ACME CA change. The restriction to host names is done by
  the proxy, not by this filter.
- `--uid` (rootless Podman) knows no proxy bridges. There the proxy needs a
  user of its own, or Traefik keeps `--public-tcp 443`.
- If the generator fails at boot, for example because `python3-yaml` is
  missing, no rules are loaded and the container is not filtered. Check with
  `systemctl status traefik-edge-egress.service`.
- A service file that cannot be parsed is skipped with a warning; its backends
  are not allowed.
- Remove the filter with `sudo traefik-edge-egress remove` and
  `sudo systemctl disable --now traefik-edge-egress.path traefik-edge-egress.service`.
