#!/bin/sh
# Installs the egress filter for the Traefik edge container on this host:
# the generator in /usr/local/sbin and three systemd units that load the
# rules at boot and after every change in the dynamic directory.
#
#   sudo security/egress/install.sh                    the setup in compose.yml
#   sudo security/egress/install.sh --uid edge         rootless Podman (pasta)
#
# Without arguments the options for compose.yml are used:
#   --bridge br-edge --public-tcp none
#   --proxy-bridge br-edge-out --internal-bridge br-edge-acme
# Other arguments replace them and are passed to traefik-edge-egress (see its
# --help).
# DYNAMIC_DIR overrides the directory with the service files; the default is
# config/dynamic of this checkout.
set -eu

here=$(cd "$(dirname "$0")" && pwd)
dynamic_dir=${DYNAMIC_DIR:-$here/../../config/dynamic}
dynamic_dir=$(cd "$dynamic_dir" && pwd)
[ $# -gt 0 ] || set -- --bridge br-edge --public-tcp none --proxy-bridge br-edge-out --internal-bridge br-edge-acme
options=$*

if [ "$(id -u)" != 0 ]; then
    echo "error: run as root (sudo $0 $options)" >&2
    exit 1
fi
case "$dynamic_dir$options" in
    *[!A-Za-z0-9\ /._:,=-]*)
        echo "error: unsupported character in the directory or the options" >&2
        exit 1 ;;
esac
case "$dynamic_dir" in
    *\ *) echo "error: the directory must not contain spaces" >&2; exit 1 ;;
esac
command -v nft >/dev/null || { echo "error: nft not found (apt install nftables)" >&2; exit 1; }
/usr/bin/python3 -c 'import yaml' 2>/dev/null || { echo "error: python3-yaml not found (apt install python3-yaml)" >&2; exit 1; }

install -o root -g root -m 0755 "$here/traefik-edge-egress" /usr/local/sbin/traefik-edge-egress

# Stop here if nft does not accept the rules.
# shellcheck disable=SC2086
/usr/local/sbin/traefik-edge-egress --dynamic-dir "$dynamic_dir" $options check

for unit in traefik-edge-egress.service traefik-edge-egress-update.service traefik-edge-egress.path; do
    sed -e "s|@DYNAMIC_DIR@|$dynamic_dir|g" -e "s|@OPTIONS@|$options|g" \
        "$here/systemd/$unit" > "/etc/systemd/system/$unit"
    chmod 0644 "/etc/systemd/system/$unit"
done
systemctl daemon-reload
systemctl enable traefik-edge-egress.service traefik-edge-egress.path
systemctl restart traefik-edge-egress.service traefik-edge-egress.path

echo "Installed. Active rules: nft list table inet traefik_edge_egress"
