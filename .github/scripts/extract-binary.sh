#!/usr/bin/env bash
# Copies the Traefik binary out of an image.
#
#   extract-binary.sh <image> <file>
#
# The image is pulled if it is not in the local Docker. Works for the scratch
# image of this repository and for the official Traefik image.
set -euo pipefail

image=${1:?usage: extract-binary.sh <image> <file>}
dest=${2:?usage: extract-binary.sh <image> <file>}

docker image inspect "$image" >/dev/null 2>&1 || docker pull --quiet "$image" >/dev/null
cid=$(docker create "$image")
trap 'docker rm "$cid" >/dev/null' EXIT
mkdir -p "$(dirname "$dest")"
docker cp "$cid:/usr/local/bin/traefik" "$dest" >/dev/null
