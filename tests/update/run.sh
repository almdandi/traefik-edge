#!/usr/bin/env bash
# Test of update/traefik-edge-update, the way a node installs an image.
#
#   tests/update/run.sh <image>
#
# It sets up a node the way the README describes it, with the files copied
# out of the image, and runs the update script:
#   1. first installation of <image>: profiles out of the image, trial start,
#      stack started with the installed profiles,
#   2. the same image again: nothing to do,
#   3. an image with changed profiles: installed under a new name, the old
#      ones are kept for the way back, the containers use the new ones,
#   4. an image that does not start: the trial start fails, the running
#      containers are not touched,
#   5. --rollback: back to the first image and its profiles,
#   6. an image with changed files for the node, while a file of the release
#      was also changed on the node: the new files are installed, the changed
#      one is kept and the new version is written next to it,
#   7. --rollback: the files of the node are back as well.
# It also checks that the script refuses an image whose profiles do not match
# its label.
#
# Made for the GitHub runner (Docker, AppArmor, sudo without a password).
# Uses the container name, ports and bridge names of the real stack, and
# writes to /etc/apparmor.d and /var/lib/traefik-edge-test. Do not run it on a
# node.
set -euo pipefail

image=${1:?usage: tests/update/run.sh <image>}
repo=$(cd "$(dirname "$0")/../.." && pwd)
work=$(mktemp -d)
node=$work/node
state=/var/lib/traefik-edge-test
failures=0
results=()

say()  { printf '%s\n' "$*"; }
pass() { say "ok    $1"; results+=("ok|$1"); }
fail() { say "FAIL  $1${2:+: $2}"; results+=("FAIL|$1${2:+: $2}"); failures=$((failures + 1)); }
group()    { if [ -n "${GITHUB_ACTIONS:-}" ]; then say "::group::$1"; else say "== $1"; fi; }
endgroup() { if [ -n "${GITHUB_ACTIONS:-}" ]; then say "::endgroup::"; fi; }

update() { sudo EDGE_UPDATE_STATE_DIR="$state" "$node/update/traefik-edge-update" "$@"; }
env_get() { sed -n "s/^$1=//p" "$node/.env" | tail -n 1; }
profile_of() { docker container inspect --format '{{ .AppArmorProfile }}' "$1" 2>/dev/null || true; }
proxy() { docker ps --all --quiet --filter label=com.docker.compose.project=node --filter label=com.docker.compose.service=acme-proxy | head -n 1; }
revision() { docker container inspect --format '{{ index .Config.Labels "org.opencontainers.image.revision" }}' traefik 2>/dev/null || true; }

# build_variant <tag> <file to append a line to> <line>: the image under test
# with a changed copy of the profiles inside and a matching label.
build_variant() {
    local tag=$1 dir="$work/profiles-$1"
    cp -R "$repo/security" "$dir"
    echo "$3" >> "$dir/$2"
    cat > "$dir/Dockerfile" <<DOCKERFILE
FROM $image
COPY seccomp-traefik.json seccomp-smokescreen.json /usr/share/traefik-edge/profiles/
COPY apparmor/traefik-edge apparmor/smokescreen-edge /usr/share/traefik-edge/profiles/apparmor/
LABEL traefik-edge.profiles-sha256=$("$repo/update/profile-checksum" "$dir")
DOCKERFILE
    docker buildx build --quiet --load --provenance=false --sbom=false -t "$tag" "$dir" >/dev/null
}

cleanup() {
    local status=$?
    (cd "$node" 2>/dev/null && sudo docker compose down --volumes --timeout 5 >/dev/null 2>&1) || true
    for f in /etc/apparmor.d/traefik-edge-* /etc/apparmor.d/smokescreen-edge-*; do
        [ -f "$f" ] || continue
        sudo apparmor_parser -R "$f" >/dev/null 2>&1 || true
        sudo rm -f "$f"
    done
    sudo rm -rf "$state" "$work"
    docker image rm traefik-edge:current traefik-edge:previous \
        traefik-edge:test-profiles traefik-edge:test-broken traefik-edge:test-mismatch \
        traefik-edge:test-node >/dev/null 2>&1 || true
    exit "$status"
}
trap cleanup EXIT

docker image inspect "$image" >/dev/null 2>&1 || { say "error: image $image not found"; exit 2; }
if docker container inspect traefik >/dev/null 2>&1; then
    say "error: a container named traefik exists"; exit 2
fi

group "Prepare a node"
mkdir -p "$node"
# As in the README: the files of the node come out of the image.
cid=$(docker create "$image")
docker cp "$cid:/usr/share/traefik-edge/node/." "$node/" >/dev/null
docker rm "$cid" >/dev/null
printf 'EDGE_BIND_IP=127.0.0.1\nEDGE_IMAGE=unused\n' > "$node/.env"
# An image whose files for the node differ: compose.yml and tls.yaml.
mkdir -p "$work/node-variant"
cp "$node/compose.yml" "$node/config/dynamic/tls.yaml" "$work/node-variant/"
echo "# release marker of tests/update/run.sh" >> "$work/node-variant/compose.yml"
echo "# release marker of tests/update/run.sh" >> "$work/node-variant/tls.yaml"
printf 'FROM %s\nCOPY compose.yml /usr/share/traefik-edge/node/compose.yml\nCOPY tls.yaml /usr/share/traefik-edge/node/config/dynamic/tls.yaml\n' "$image" \
    > "$work/node-variant/Dockerfile"
docker buildx build --quiet --load --provenance=false --sbom=false -t traefik-edge:test-node "$work/node-variant" >/dev/null
sudo mkdir -p "$state"
pid1=$("$repo/update/profile-checksum" "$repo/security" | cut -c 1-12)
build_variant traefik-edge:test-profiles apparmor/traefik-edge "# changed by tests/update/run.sh"
pid2=$("$repo/update/profile-checksum" "$work/profiles-traefik-edge:test-profiles" | cut -c 1-12)
# Cannot start: the entry point does not exist.
printf 'FROM %s\nLABEL traefik-edge.test-nonce=3\nENTRYPOINT ["/usr/local/bin/missing"]\n' traefik-edge:test-profiles \
    | docker buildx build --quiet --load --provenance=false --sbom=false -t traefik-edge:test-broken - >/dev/null
printf 'FROM %s\nLABEL traefik-edge.profiles-sha256=0000000000000000000000000000000000000000000000000000000000000000\n' "$image" \
    | docker buildx build --quiet --load --provenance=false --sbom=false -t traefik-edge:test-mismatch - >/dev/null
say "profiles of the image under test: $pid1, changed profiles: $pid2"
endgroup

# ---- 1. First installation --------------------------------------------------

group "1. First installation"
if update --image "$image" --no-pull; then
    pass "first installation succeeds"
else
    fail "first installation succeeds"
fi
endgroup
[ "$(env_get EDGE_PROFILE_ID)" = "$pid1" ] && pass ".env names the profiles of the image ($pid1)" \
    || fail ".env names the profiles of the image ($pid1)" "EDGE_PROFILE_ID=$(env_get EDGE_PROFILE_ID)"
[ "$(profile_of traefik)" = "traefik-edge-$pid1" ] && pass "traefik runs under traefik-edge-$pid1" \
    || fail "traefik runs under traefik-edge-$pid1" "$(profile_of traefik)"
[ "$(profile_of "$(proxy)")" = "smokescreen-edge-$pid1" ] && pass "acme-proxy runs under smokescreen-edge-$pid1" \
    || fail "acme-proxy runs under smokescreen-edge-$pid1" "$(profile_of "$(proxy)")"
seccomp_ok() {
    docker container inspect --format '{{ json .HostConfig.SecurityOpt }}' traefik | grep SCMP_ACT_ERRNO >/dev/null \
        && sudo cmp -s "$state/profiles/$1/seccomp-traefik.json" "$repo/security/seccomp-traefik.json"
}
seccomp_ok "$pid1" && pass "traefik has the seccomp profile from the image" || fail "traefik has the seccomp profile from the image"
no_release_files() { [ -z "$(find "$node" -name '*.release' -o -name '*.new.*')" ]; }
sudo test -s "$state/node-files.sha256" && no_release_files \
    && pass "the files of the node are recorded, none was treated as changed on the node" \
    || fail "the files of the node are recorded, none was treated as changed on the node"

# ---- 2. Same image ----------------------------------------------------------

group "2. Same image again"
out=$(update --image "$image" --no-pull 2>&1) || true
say "$out"
endgroup
grep -q 'up to date' <<<"$out" && pass "the same image again: nothing to do" || fail "the same image again: nothing to do"

# ---- Refused image ----------------------------------------------------------

group "Image with profiles that do not match its label"
before=$(docker container inspect --format '{{ .Id }}' traefik)
if out=$(update --image traefik-edge:test-mismatch --no-pull 2>&1); then status=0; else status=$?; fi
say "$out"
endgroup
if [ "$status" = 1 ] && grep -q 'do not match its label' <<<"$out" \
    && [ "$(docker container inspect --format '{{ .Id }}' traefik)" = "$before" ]; then
    pass "an image whose profiles do not match its label is refused, nothing changed"
else
    fail "an image whose profiles do not match its label is refused, nothing changed" "exit $status"
fi

# ---- 3. Changed profiles ----------------------------------------------------

group "3. Image with changed profiles"
if update --image traefik-edge:test-profiles --no-pull; then
    pass "update to an image with changed profiles succeeds"
else
    fail "update to an image with changed profiles succeeds"
fi
endgroup
[ "$(profile_of traefik)" = "traefik-edge-$pid2" ] && pass "traefik runs under the new profile traefik-edge-$pid2" \
    || fail "traefik runs under the new profile traefik-edge-$pid2" "$(profile_of traefik)"
[ "$(profile_of "$(proxy)")" = "smokescreen-edge-$pid2" ] && pass "acme-proxy runs under the new profile smokescreen-edge-$pid2" \
    || fail "acme-proxy runs under the new profile smokescreen-edge-$pid2" "$(profile_of "$(proxy)")"
kept() { sudo test -f "/etc/apparmor.d/traefik-edge-$pid1" && sudo test -d "$state/profiles/$pid1" && sudo grep -q -x "traefik-edge-$pid1 (enforce)" /sys/kernel/security/apparmor/profiles; }
kept && pass "the previous profiles $pid1 stay installed for the way back" || fail "the previous profiles $pid1 stay installed for the way back"
[ "$(docker image inspect --format '{{ .Id }}' traefik-edge:previous 2>/dev/null)" = "$(docker image inspect --format '{{ .Id }}' "$image")" ] \
    && pass "traefik-edge:previous is the image before" || fail "traefik-edge:previous is the image before"

# ---- 4. Broken image --------------------------------------------------------

group "4. Image that does not start"
before=$(docker container inspect --format '{{ .Id }}' traefik)
if out=$(update --image traefik-edge:test-broken --no-pull 2>&1); then status=0; else status=$?; fi
say "$out"
endgroup
if [ "$status" = 1 ] && grep -q 'trial start' <<<"$out" \
    && [ "$(docker container inspect --format '{{ .Id }}' traefik)" = "$before" ] \
    && [ "$(docker container inspect --format '{{ .State.Health.Status }}' traefik)" = healthy ]; then
    pass "a broken image fails the trial start, the running container is not touched"
else
    fail "a broken image fails the trial start, the running container is not touched" "exit $status"
fi
[ "$(env_get EDGE_PROFILE_ID)" = "$pid2" ] && pass ".env still names the running profiles" \
    || fail ".env still names the running profiles" "EDGE_PROFILE_ID=$(env_get EDGE_PROFILE_ID)"

# ---- 5. Rollback ------------------------------------------------------------

group "5. Rollback"
if update --rollback; then pass "rollback succeeds"; else fail "rollback succeeds"; fi
endgroup
[ "$(profile_of traefik)" = "traefik-edge-$pid1" ] && pass "after the rollback traefik runs under traefik-edge-$pid1 again" \
    || fail "after the rollback traefik runs under traefik-edge-$pid1 again" "$(profile_of traefik)"
[ "$(profile_of "$(proxy)")" = "smokescreen-edge-$pid1" ] && pass "after the rollback acme-proxy runs under smokescreen-edge-$pid1 again" \
    || fail "after the rollback acme-proxy runs under smokescreen-edge-$pid1 again" "$(profile_of "$(proxy)")"
[ "$(docker container inspect --format '{{ .Image }}' traefik)" = "$(docker image inspect --format '{{ .Id }}' "$image")" ] \
    && pass "after the rollback traefik runs the first image again" || fail "after the rollback traefik runs the first image again"

# ---- 6. Changed files for the node ------------------------------------------

group "6. Image with changed files for the node, tls.yaml changed on the node"
echo "# local change of tests/update/run.sh" | sudo tee -a "$node/config/dynamic/tls.yaml" >/dev/null
if update --image traefik-edge:test-node --no-pull; then pass "update with changed files for the node succeeds"; else fail "update with changed files for the node succeeds"; fi
endgroup
grep -q 'release marker' "$node/compose.yml" && pass "the new compose.yml is installed" || fail "the new compose.yml is installed"
grep -q 'local change' "$node/config/dynamic/tls.yaml" && ! grep -q 'release marker' "$node/config/dynamic/tls.yaml" \
    && pass "tls.yaml, changed on the node, is kept" || fail "tls.yaml, changed on the node, is kept"
grep -q 'release marker' "$node/config/dynamic/tls.yaml.release" 2>/dev/null \
    && pass "the new tls.yaml is written next to it as tls.yaml.release" || fail "the new tls.yaml is written next to it as tls.yaml.release"
[ "$(docker container inspect --format '{{ .State.Health.Status }}' traefik)" = healthy ] \
    && pass "traefik is healthy after the update" || fail "traefik is healthy after the update"

# ---- 7. Rollback of the files -----------------------------------------------

group "7. Rollback with files"
if update --rollback; then pass "second rollback succeeds"; else fail "second rollback succeeds"; fi
endgroup
! grep -q 'release marker' "$node/compose.yml" && pass "after the rollback compose.yml is the one before" \
    || fail "after the rollback compose.yml is the one before"
grep -q 'local change' "$node/config/dynamic/tls.yaml" && pass "the local change of tls.yaml is still there" \
    || fail "the local change of tls.yaml is still there"
[ "$(docker container inspect --format '{{ .State.Health.Status }}' traefik)" = healthy ] \
    && pass "traefik is healthy after the rollback" || fail "traefik is healthy after the rollback"

# ---- Result -----------------------------------------------------------------

if [ -n "${GITHUB_STEP_SUMMARY:-}" ]; then
    {
        echo "### Update script test"
        echo
        echo "| Result | Check |"
        echo "|---|---|"
        for r in "${results[@]}"; do echo "| ${r%%|*} | ${r#*|} |"; done
    } >> "$GITHUB_STEP_SUMMARY"
fi
say
if [ "$failures" -gt 0 ]; then
    say "$failures check(s) failed"
    (cd "$node" && sudo docker compose logs --no-color --tail 40) || true
    exit 1
fi
say "all ${#results[@]} checks passed"
