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
#   4. creates .env from .env.example if there is none yet,
#   5. adds the host name from ACME_DNS_API_BASE in .env to the name list of
#      the forward proxy (config/acme-proxy/acl.yaml), if it is missing.
# Nothing is started. Afterwards: sudo update/traefik-edge-update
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
    echo "created .env from .env.example: check EDGE_BIND_IP and EDGE_IMAGE"
fi

echo "== acme-dns host in the proxy name list"
/usr/bin/python3 - "$here/.env" "$here/config/acme-proxy/acl.yaml" <<'PY'
import re, sys
from urllib.parse import urlsplit
import yaml

env_path, acl_path = sys.argv[1], sys.argv[2]
value = ""
with open(env_path, encoding="utf-8") as fh:
    for line in fh:
        m = re.match(r"\s*(?:export\s+)?ACME_DNS_API_BASE\s*=\s*(.*?)\s*$", line)
        if m:
            value = m.group(1)
            q = re.match(r"""(["'])(.*?)\1""", value)
            value = q.group(2) if q else value.split(" #", 1)[0].strip()
if not value:
    print("ACME_DNS_API_BASE is empty, nothing to add")
    sys.exit(0)
host = (urlsplit(value).hostname or "").lower()
if not host or not re.fullmatch(r"[a-z0-9.-]+", host):
    sys.exit(f"error: cannot read a host name from ACME_DNS_API_BASE={value!r}")

with open(acl_path, encoding="utf-8") as fh:
    text = fh.read()
allowed = [d.lower() for d in yaml.safe_load(text)["default"].get("allowed_domains") or []]
if host in allowed:
    print(f"{host} is already listed")
    sys.exit(0)

# Append at the end of the allowed_domains block, after its comments.
lines = text.splitlines(keepends=True)
start = next(i for i, l in enumerate(lines) if l.strip() == "allowed_domains:")
last, indent = start, "    "
for i in range(start + 1, len(lines)):
    stripped = lines[i].strip()
    if stripped.startswith("- "):
        last, indent = i, re.match(r"\s*", lines[i]).group(0)
    elif stripped.startswith("#"):
        last = i
    elif stripped:
        break
if not lines[last].endswith("\n"):
    lines[last] += "\n"
lines.insert(last + 1, f"{indent}- {host}    # from ACME_DNS_API_BASE, added by setup.sh\n")
new_text = "".join(lines)
check = yaml.safe_load(new_text)["default"]["allowed_domains"]
if host not in [d.lower() for d in check]:
    sys.exit("error: could not add the host to the name list")
with open(acl_path, "w", encoding="utf-8") as fh:
    fh.write(new_text)
print(f"added {host}; if the proxy is running: docker compose restart acme-proxy")
PY

if [ "$(cat /proc/sys/net/ipv4/ip_forward 2>/dev/null)" != 1 ]; then
    echo "warning: net.ipv4.ip_forward is not 1. Docker sets it when it starts; if it stays 0," >&2
    echo "         the published ports are not reachable from other hosts." >&2
fi

echo
echo "Done. Next: sudo update/traefik-edge-update   (in $here; pulls the image and starts the stack)"
echo "Containers that are already running use the new AppArmor profiles after"
echo "docker compose up -d --force-recreate"
