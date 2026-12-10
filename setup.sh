#!/bin/sh
# Prepares this host for the Traefik edge containers. Run it once after
# cloning and again after every update of the checkout:
#
#   sudo ./setup.sh
#
# It
#   1. checks that Docker with the compose plugin, AppArmor, nftables and
#      python3-yaml are installed,
#   2. installs and loads the two AppArmor profiles,
#   3. installs the egress filter (security/egress/install.sh; arguments of
#      this script are passed on to it),
#   4. creates .env from .env.example if there is none yet.
# Nothing is started. Afterwards: docker compose up -d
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

echo "== AppArmor profiles"
for profile in traefik-edge smokescreen-edge; do
    install -o root -g root -m 0644 "$here/security/apparmor/$profile" "/etc/apparmor.d/$profile"
    apparmor_parser -r "/etc/apparmor.d/$profile"
    echo "loaded $profile"
done

echo "== Egress filter"
"$here/security/egress/install.sh" "$@"

echo "== .env"
if [ -e "$here/.env" ]; then
    echo "kept the existing .env"
else
    cp "$here/.env.example" "$here/.env"
    chown --reference="$here" "$here/.env"
    chmod 0640 "$here/.env"
    echo "created .env from .env.example: check EDGE_BIND_IP"
fi

if [ "$(cat /proc/sys/net/ipv4/ip_forward 2>/dev/null)" != 1 ]; then
    echo "warning: net.ipv4.ip_forward is not 1. Docker sets it when it starts; if it stays 0," >&2
    echo "         the published ports are not reachable from other hosts." >&2
fi

echo
echo "Done. Next: docker compose up -d   (in $here)"
echo "Containers that are already running use the new AppArmor profiles after"
echo "docker compose up -d --force-recreate"
