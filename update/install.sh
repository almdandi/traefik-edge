#!/bin/sh
# Installs a systemd timer that runs update/traefik-edge-update every night.
#
#   sudo update/install.sh             install and enable the timer
#   sudo update/install.sh --remove    disable and remove it
#
# Without the timer nothing is updated by itself: run the script by hand.
# The registry login must exist for root: sudo docker login ghcr.io
# Result of the last run: systemctl status traefik-edge-update.service
set -eu

here=$(cd "$(dirname "$0")" && pwd)
repo=$(cd "$here/.." && pwd)
units="traefik-edge-update.service traefik-edge-update.timer"

if [ "$(id -u)" != 0 ]; then
    echo "error: run as root (sudo $0)" >&2
    exit 1
fi

if [ "${1:-}" = --remove ]; then
    systemctl disable --now traefik-edge-update.timer 2>/dev/null || true
    for unit in $units; do rm -f "/etc/systemd/system/$unit"; done
    systemctl daemon-reload
    echo "Removed."
    exit 0
fi
[ $# = 0 ] || { echo "usage: $0 [--remove]" >&2; exit 1; }

case "$repo" in
    *[!A-Za-z0-9/._-]*) echo "error: unsupported character in the path $repo" >&2; exit 1 ;;
esac

for unit in $units; do
    sed -e "s|@REPO@|$repo|g" "$here/systemd/$unit" > "/etc/systemd/system/$unit"
    chmod 0644 "/etc/systemd/system/$unit"
done
systemctl daemon-reload
systemctl enable --now traefik-edge-update.timer

echo "Installed. Next run: systemctl list-timers traefik-edge-update.timer"
