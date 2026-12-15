#!/usr/bin/env bash
# Vulnerability scans. Both write JSON and succeed also when they find
# something; vuln-report.py decides what a finding means.
#
#   scan.sh go-version  <binary>            Go version the binary was built with
#   scan.sh govulncheck <binary> <json>     govulncheck -mode=binary
#   scan.sh trivy       <image>  <json>     Trivy, HIGH and CRITICAL with a fix
#
# govulncheck needs Go on the host. Trivy runs as a container that only sees
# an export of the image, not the Docker socket.
set -euo pipefail

# renovate: datasource=go depName=golang.org/x/vuln
GOVULNCHECK_VERSION=v1.11.0
# renovate: datasource=docker depName=ghcr.io/aquasecurity/trivy
TRIVY_IMAGE=ghcr.io/aquasecurity/trivy:0.77.0@sha256:6c905f47039ccead7e05e9c452b9a880e02d5a410d7eb6b70fa71fd9f7f54a36

repo=$(cd "$(dirname "$0")/../.." && pwd)
usage() { sed -n '2,10p' "$0" >&2; exit 2; }

case "${1:-}" in
    go-version)
        [ $# = 2 ] || usage
        # "<file>: go1.27.4"
        go version "$2" | sed 's/^.*: //'
        ;;
    govulncheck)
        [ $# = 3 ] || usage
        go install "golang.org/x/vuln/cmd/govulncheck@$GOVULNCHECK_VERSION"
        "$(go env GOPATH)/bin/govulncheck" -mode=binary -format json "$2" > "$3"
        ;;
    trivy)
        [ $# = 3 ] || usage
        work=$(mktemp -d)
        trap 'rm -rf "$work"' EXIT
        chmod 0755 "$work"
        docker save "$2" -o "$work/image.tar"
        chmod 0644 "$work/image.tar"
        ignore=()
        if [ -f "$repo/.trivyignore" ]; then
            cp "$repo/.trivyignore" "$work/trivyignore"
            ignore=(--ignorefile /scan/trivyignore)
        fi
        docker run --rm --user "$(id -u):$(id -g)" --env HOME=/tmp --volume "$work:/scan" "$TRIVY_IMAGE" image \
            --input /scan/image.tar --scanners vuln --severity HIGH,CRITICAL --ignore-unfixed \
            --no-progress --format json --output /scan/trivy.json "${ignore[@]}" >&2
        cp "$work/trivy.json" "$3"
        ;;
    *) usage ;;
esac
