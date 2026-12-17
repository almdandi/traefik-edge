#!/bin/sh
# Prepares this host for the Traefik edge containers. Run it once after
# copying the files of the node out of the image (README, Installation), and
# again after a change of .env:
#
#   sudo ./setup.sh
#
# It
#   1. checks that Docker with the compose plugin, AppArmor, nftables and
#      python3-yaml are installed,
#   2. installs the egress filter (security/egress/install.sh; arguments of
#      this script are passed on to it),
#   3. creates .env from .env.example if there is none yet,
#   4. adds the host name from ACME_DNS_API_BASE in .env to the name list of
#      the forward proxy (config/acme-proxy/acl.yaml), if it is missing.
# The seccomp and AppArmor profiles come inside the image and are installed
# by update/traefik-edge-update. Nothing is started. Afterwards:
#   sudo update/traefik-edge-update
set -eu

here=$(cd "$(dirname "$0")" && pwd)

if [ "$(id -u)" != 0 ]; then
    echo "error: run as root: sudo $0" >&2
    exit 1
fi

missing=""
command -v docker >/dev/null 2>&1 || missing="$missing docker"
docker compose version >/dev/null 2>&1 || missing="$missing docker-compose-plugin"
command -v apparmor_parser >/dev/null 2>&1 || missing="$missing apparmor"
command -v nft >/dev/null 2>&1 || missing="$missing nftables"
/usr/bin/python3 -c 'import yaml' 2>/dev/null || missing="$missing python3-yaml"
if [ -n "$missing" ]; then
    echo "error: not installed:$missing" >&2
    echo "       apparmor, nftables and python3-yaml come with: apt install apparmor nftables python3-yaml" >&2
    echo "       Docker: https://docs.docker.com/engine/install/ubuntu/" >&2
    exit 1
fi

echo "== Egress filter"
"$here/security/egress/install.sh" "$@"

echo "== .env"
if [ -e "$here/.env" ]; then
    echo "kept the existing .env"
else
    cp "$here/.env.example" "$here/.env"
    chown --reference="$here" "$here/.env"
    chmod 0640 "$here/.env"
    echo "created .env from .env.example: check EDGE_BIND_IP and EDGE_IMAGE"
fi

echo "== acme-dns host in the proxy name list"
"$here/update/proxy-acl" "$here/.env" "$here/config/acme-proxy/acl.yaml"

if [ "$(cat /proc/sys/net/ipv4/ip_forward 2>/dev/null)" != 1 ]; then
    echo "warning: net.ipv4.ip_forward is not 1. Docker sets it when it starts; if it stays 0," >&2
    echo "         the published ports are not reachable from other hosts." >&2
fi

echo
echo "Done. Next: sudo update/traefik-edge-update   (in $here; pulls the image and starts the stack)"
