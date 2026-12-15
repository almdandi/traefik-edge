#!/usr/bin/env bash
# Makes a candidate the release: sets the tags "latest" and the Traefik
# version (v3.8.1) on the image of the candidate, without building anything.
#
#   release.sh auto   <commit>           after a green CI run on master
#   release.sh manual <commit> <true|false>   release workflow; the last
#                                        argument is "profiltest_lokal_ok"
#
# The Go version of the candidate is compared with the one of the current
# "latest" (label traefik-edge.go-version). A patch release of Go (go1.27.4 ->
# go1.27.5) is released like any other change. If the Go release differs
# (go1.27 -> go1.28), or if there is no "latest" yet, the profiles have to be
# checked on a node first:
#   auto    does not release and says so (exit 0, released=false),
#   manual  releases only with the confirmation, otherwise fails.
#
# Environment: REGISTRY_IMAGE, e.g. ghcr.io/owner/traefik-edge (lower case).
# Docker must be logged in to the registry. Writes "released", "version" and
# "digest" to GITHUB_OUTPUT and a paragraph to GITHUB_STEP_SUMMARY.
set -euo pipefail

mode=${1:?usage: release.sh auto|manual <commit> [true|false]}
commit=${2:?usage: release.sh auto|manual <commit> [true|false]}
confirmed=${3:-false}
image=${REGISTRY_IMAGE:?set REGISTRY_IMAGE}
go_label=traefik-edge.go-version

case "$mode" in auto|manual) ;; *) echo "error: mode is auto or manual" >&2; exit 2 ;; esac
case "$commit" in
    *[!0-9a-f]*|"") echo "error: the candidate is a commit SHA in lower-case hex, got '$commit'" >&2; exit 2 ;;
esac
[ "${#commit}" -ge 7 ] || { echo "error: the commit SHA needs at least 7 characters" >&2; exit 2; }

summary() { echo "$*"; [ -z "${GITHUB_STEP_SUMMARY:-}" ] || echo "$*" >> "$GITHUB_STEP_SUMMARY"; }
output()  { [ -z "${GITHUB_OUTPUT:-}" ] || echo "$1=$2" >> "$GITHUB_OUTPUT"; }
label()   { docker image inspect --format "{{ index .Config.Labels \"$2\" }}" "$1"; }
# go1.27.4 -> go1.27
go_release() { echo "$1" | sed -E 's/^(go[0-9]+\.[0-9]+).*/\1/'; }

candidate="$image:candidate-${commit:0:7}"
docker pull --quiet "$candidate" >/dev/null || {
    echo "error: $candidate not found. Candidates exist only for commits on master whose CI run passed." >&2
    exit 1
}
digest=$(docker buildx imagetools inspect "$candidate" --format '{{ .Manifest.Digest }}')
revision=$(label "$candidate" org.opencontainers.image.revision)
version=$(label "$candidate" org.opencontainers.image.version)
go_new=$(label "$candidate" "$go_label")
case "$revision" in
    "$commit"*) ;;
    *) echo "error: $candidate was built from $revision, not from $commit" >&2; exit 1 ;;
esac
case "$version" in
    v[0-9]*) ;;
    *) echo "error: $candidate has no usable version label ('$version')" >&2; exit 1 ;;
esac
[ -n "$go_new" ] || { echo "error: $candidate has no label $go_label" >&2; exit 1; }

# Current release. "No such tag" is the first release; any other error stops.
go_old=""
if pull_error=$(docker pull --quiet "$image:latest" 2>&1 >/dev/null); then
    go_old=$(label "$image:latest" "$go_label")
    old_digest=$(docker buildx imagetools inspect "$image:latest" --format '{{ .Manifest.Digest }}')
elif grep -q -i -E 'not found|manifest unknown' <<<"$pull_error"; then
    old_digest=""
else
    echo "error: cannot read $image:latest: $pull_error" >&2
    exit 1
fi

if [ -n "$old_digest" ] && [ "$old_digest" = "$digest" ]; then
    summary "Nothing to do: \`latest\` already is the candidate \`${commit:0:7}\` ($version, $go_new)."
    output released true; output version "$version"; output digest "$digest"
    exit 0
fi

if [ -z "$old_digest" ]; then
    reason="There is no release yet"
elif [ "$(go_release "$go_old")" != "$(go_release "$go_new")" ]; then
    reason="The Go release changed from ${go_old:-unknown} to $go_new"
else
    reason=""
fi

if [ -n "$reason" ] && [ "$confirmed" != true ]; then
    summary "### Not released"
    summary ""
    summary "$reason. A new Go release can need system calls or files that the seccomp and AppArmor profiles do not allow yet."
    summary "Check the candidate \`$candidate\` on a test node (docs/ci.md), then run the workflow **Release** with the commit \`$commit\` and \`profiltest_lokal_ok\` set."
    output released false
    if [ "$mode" = manual ]; then
        echo "::error::$reason: profiltest_lokal_ok is required"
        exit 1
    fi
    echo "::warning::$reason: not released automatically, see the summary"
    exit 0
fi

docker buildx imagetools create --tag "$image:latest" --tag "$image:$version" "$image@$digest"

summary "### Released"
summary ""
summary "\`$image:latest\` and \`$image:$version\` now are the candidate \`${commit:0:7}\`."
summary ""
summary "| | |"
summary "|---|---|"
summary "| Traefik | $version |"
summary "| Go | $go_new${go_old:+ (before: $go_old)} |"
summary "| Digest | \`$digest\` |"
[ -z "$reason" ] || summary "| Confirmed | profiles checked locally: $reason |"
output released true; output version "$version"; output digest "$digest"
