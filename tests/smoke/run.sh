#!/usr/bin/env bash
# Quick test of an image together with the seccomp and AppArmor profiles.
#
#   tests/smoke/run.sh <image>
#
# Starts the stack from compose.yml (unchanged, so with its hardening options)
# with the given image, a backend and an ACME test CA, and uses the paths that
# matter in production:
#   - start, Docker healthcheck (docker exec), stop
#   - redirect on port 80, refusal of an unknown host name on 443
#   - a certificate from the test CA, requested through the forward proxy and
#     written to the cert-store volume
#   - a request over TLS to the backend, over HTTP/2 and over HTTP/3
#   - a new service file is picked up without a restart
#   - a restart reads the stored certificates again
# Then it reads the kernel log. The test fails on
#   - any AppArmor denial for the two profiles,
#   - any system call refused by seccomp that is not listed in
#     tests/smoke/seccomp-expected.
#
# seccomp refuses with an error code and writes nothing to the kernel log. The
# test therefore runs with copies of the two seccomp profiles that have the
# flag SECCOMP_FILTER_FLAG_LOG and are otherwise identical: the same calls are
# refused, and each refusal is logged. Two control runs with deliberately
# broken profiles make sure that a denial is visible in the kernel log at
# all; without them an empty log would prove nothing.
#
# Made for the GitHub runner (Ubuntu, Docker, sudo without a password). Do not
# run it on a host where the stack is running: it uses the same container
# name, ports and bridge names.
#
# SMOKE_NO_SUDO=1  skip everything that needs root: loading the profiles (they
#                  must be loaded already), the control runs and the kernel
#                  log. Only the functional part remains.
# SMOKE_KEEP=1     leave the containers and the staging directory in place.
set -euo pipefail

image=${1:?usage: tests/smoke/run.sh <image>}
here=$(cd "$(dirname "$0")" && pwd)
repo=$(cd "$here/../.." && pwd)
project=edge-smoke
bind_ip=127.0.0.1
no_sudo=${SMOKE_NO_SUDO:-0}
control_profile=traefik-edge-smoke-control
# Only used to build tests/smoke/h3get when there is no Go on the host.
# renovate: datasource=docker depName=golang
golang_image=golang:1.27-alpine@sha256:8a75a689dd0c842764e6df05ff6d8a06fd2c2824f3668352f747bef28e6b39fa

work=$(mktemp -d)
failures=0
results=()

say()  { printf '%s\n' "$*"; }
die()  { say "error: $*" >&2; exit 2; }
pass() { say "ok    $1"; results+=("ok|$1"); }
fail() { say "FAIL  $1${2:+: $2}"; results+=("FAIL|$1${2:+: $2}"); failures=$((failures + 1)); }
# check <description> <command...>: passes when the command succeeds.
check() {
    local what=$1; shift
    if "$@" >"$work/check.out" 2>&1; then pass "$what"; else fail "$what" "$(tail -n 3 "$work/check.out" | tr '\n' ' ')"; fi
}
# wait_for <seconds> <command...>: repeats the command until it succeeds.
wait_for() {
    local deadline=$(( $(date +%s) + $1 )); shift
    until "$@"; do
        [ "$(date +%s)" -lt "$deadline" ] || return 1
        sleep 1
    done
}
group()    { if [ -n "${GITHUB_ACTIONS:-}" ]; then say "::group::$1"; else say "== $1"; fi; }
endgroup() { if [ -n "${GITHUB_ACTIONS:-}" ]; then say "::endgroup::"; fi; }

dc() {
    EDGE_BIND_IP=$bind_ip SMOKE_IMAGE=$image \
        docker compose -p "$project" --project-directory "$work" \
        -f "$work/compose.yml" -f "$here/compose.smoke.yml" "$@"
}

# Options of the traefik service in compose.yml, for the control runs.
run_like_compose() {
    local seccomp=$1 apparmor=$2; shift 2
    timeout 60 docker run --rm --network none --read-only --user 65532:65532 \
        --cap-drop ALL --security-opt no-new-privileges:true \
        --security-opt "seccomp=$seccomp" --security-opt "apparmor=$apparmor" \
        --tmpfs /tmp:size=50m,mode=1777,noexec,nosuid,nodev "$@"
}

# Kernel messages since the marker, plus the audit log if auditd is running.
kernel_log_since() {
    local marker=$1 since=$2
    sudo dmesg | awk -v m="$marker" 'found; index($0, m) { found = 1 }'
    if sudo test -r /var/log/audit/audit.log; then
        sudo awk -v since="$since" 'match($0, /audit\([0-9]+/) && substr($0, RSTART + 6, RLENGTH - 6) + 0 >= since' /var/log/audit/audit.log
    fi
}
set_marker() {
    local marker="edge-smoke-$$-$1"
    echo "$marker" | sudo tee /dev/kmsg >/dev/null
    say "$marker"
}

cleanup() {
    local status=$?
    if [ "${SMOKE_KEEP:-0}" = 1 ]; then
        say "kept: project $project, directory $work"
        return
    fi
    dc down --volumes --remove-orphans --timeout 5 >/dev/null 2>&1 || true
    if [ "$no_sudo" != 1 ]; then
        sudo apparmor_parser -R "$work/$control_profile" >/dev/null 2>&1 || true
        [ -z "${old_ratelimit:-}" ] || sudo sysctl -q -w "kernel.printk_ratelimit=$old_ratelimit" || true
        [ -z "${old_burst:-}" ] || sudo sysctl -q -w "kernel.printk_ratelimit_burst=$old_burst" || true
    fi
    rm -rf "$work"
    exit "$status"
}
trap cleanup EXIT

# ---- Preconditions ----------------------------------------------------------

command -v docker >/dev/null || die "docker not found"
command -v python3 >/dev/null || die "python3 not found"
command -v openssl >/dev/null || die "openssl not found"
docker image inspect "$image" >/dev/null 2>&1 || die "image $image not found in the local Docker"
if docker container inspect traefik >/dev/null 2>&1; then
    die "a container named traefik exists: do not run this test where the stack is running"
fi
if [ "$no_sudo" != 1 ]; then
    sudo -n true 2>/dev/null || die "sudo without a password is needed (or SMOKE_NO_SUDO=1)"
    command -v apparmor_parser >/dev/null || die "apparmor_parser not found"
fi

# ---- Staging directory ------------------------------------------------------
# A copy of what compose.yml refers to: the seccomp profiles (with the log
# flag), the shared dynamic configuration plus test routers, and the proxy
# configuration extended by the test CA. The checkout is not touched.

group "Prepare"
cp "$repo/compose.yml" "$work/compose.yml"
mkdir -p "$work/security" "$work/config/dynamic" "$work/config/certs" "$work/config/acme-proxy"
cp "$repo/config/dynamic/tls.yaml" "$repo/config/dynamic/middlewares.yaml" "$work/config/dynamic/"
cp "$repo/config/acme-proxy/config.yaml" "$repo/config/acme-proxy/acl.yaml" "$work/config/acme-proxy/"

python3 - "$repo/security" "$work/security" <<'PY'
import json, sys
src, dst = sys.argv[1], sys.argv[2]
for name in ("seccomp-traefik.json", "seccomp-smokescreen.json"):
    with open(f"{src}/{name}", encoding="utf-8") as fh:
        profile = json.load(fh)
    profile["flags"] = sorted(set(profile.get("flags", [])) | {"SECCOMP_FILTER_FLAG_LOG"})
    with open(f"{dst}/{name}", "w", encoding="utf-8") as fh:
        json.dump(profile, fh)
# Control: one call the Go runtime makes at every start and survives without.
with open(f"{dst}/seccomp-traefik.json", encoding="utf-8") as fh:
    profile = json.load(fh)
for rule in profile["syscalls"]:
    rule["names"] = [n for n in rule["names"] if n != "sched_getaffinity"]
with open(f"{dst}/seccomp-control.json", "w", encoding="utf-8") as fh:
    json.dump(profile, fh)
PY

# Static configuration of the image plus a resolver for the test CA.
cid=$(docker create "$image")
docker cp "$cid:/etc/traefik/traefik.yaml" "$work/traefik.image.yaml" >/dev/null
docker rm "$cid" >/dev/null
grep -q '^certificatesResolvers:$' "$work/traefik.image.yaml" || die "no certificatesResolvers section in the static configuration of the image"
awk '{ print }
/^certificatesResolvers:$/ {
    print "  pebble:"
    print "    acme:"
    print "      caServer: https://pebble:14000/dir"
    print "      caCertificates:"
    print "        - /etc/traefik/certs/pebble.minica.pem"
    print "      keyType: \"EC384\""
    print "      email: \"smoke@edge.test\""
    print "      storage: /etc/traefik/cert-store/pebble.json"
    print "      httpChallenge:"
    print "        entryPoint: web"
}' "$work/traefik.image.yaml" > "$work/traefik.smoke.yaml"

# Test CA: its configuration with the validation port set to 80, and the root
# certificate its own HTTPS endpoint is signed with.
pebble_image=$(dc config --format json | python3 -c 'import json,sys; print(json.load(sys.stdin)["services"]["pebble"]["image"])')
dc pull --quiet pebble whoami acme-proxy
cid=$(docker create "$pebble_image")
docker cp "$cid:/test/config/pebble-config.json" "$work/pebble-config.orig.json" >/dev/null
docker cp "$cid:/test/certs/pebble.minica.pem" "$work/config/certs/pebble.minica.pem" >/dev/null
docker rm "$cid" >/dev/null
python3 - "$work/pebble-config.orig.json" "$work/pebble-config.json" <<'PY'
import json, sys
with open(sys.argv[1], encoding="utf-8") as fh:
    config = json.load(fh)
config["pebble"]["httpPort"] = 80
with open(sys.argv[2], "w", encoding="utf-8") as fh:
    json.dump(config, fh)
PY
chmod 0644 "$work/pebble-config.json" "$work/config/certs/pebble.minica.pem"

# The proxy refuses private addresses and unknown names. The test CA has both.
cat >> "$work/config/acme-proxy/config.yaml" <<'YAML'
allow_ranges:
  - 10.0.0.0/8
  - 172.16.0.0/12
  - 192.168.0.0/16
YAML
echo "    - pebble" >> "$work/config/acme-proxy/acl.yaml"

cat > "$work/config/dynamic/smoke-app.yaml" <<'YAML'
http:
  routers:
    smoke-app:
      rule: "Host(`app.edge.test`)"
      service: smoke-whoami
      tls:
        certResolver: pebble
  services:
    smoke-whoami:
      loadBalancer:
        servers:
          - url: "http://whoami:80"
YAML

# HTTP/3 client.
h3get=${SMOKE_H3GET:-}
if [ -z "$h3get" ]; then
    h3get=$work/h3get
    if command -v go >/dev/null; then
        (cd "$here/h3get" && CGO_ENABLED=0 go build -o "$h3get" .)
    else
        mkdir -p "$work/go"
        docker run --rm --network host -u "$(id -u):$(id -g)" -e HOME=/tmp -e GOPATH=/go -e GOCACHE=/go/cache -e CGO_ENABLED=0 \
            -v "$work/go:/go" -v "$here/h3get:/src:ro" -w /src "$golang_image" go build -o /go/h3get .
        cp "$work/go/h3get" "$h3get"
        chmod -R u+w "$work/go"
    fi
fi
endgroup

# ---- Profiles and control runs ----------------------------------------------

if [ "$no_sudo" = 1 ]; then
    say "SMOKE_NO_SUDO=1: profiles are not loaded, the kernel log is not read"
else
    group "Load the AppArmor profiles, control runs"
    for profile in traefik-edge smokescreen-edge; do
        sudo apparmor_parser -r "$repo/security/apparmor/$profile"
        say "loaded $profile"
    done
    # Refusals by seccomp are logged only if the kernel logs "errno" actions.
    logged=$(cat /proc/sys/kernel/seccomp/actions_logged)
    case " $logged " in
        *" errno "*) ;;
        *) sudo sysctl -q -w "kernel.seccomp.actions_logged=$logged errno" ;;
    esac
    # Without auditd the messages go through printk, which drops messages
    # above a rate limit. Switch the limit off for the test.
    old_ratelimit=$(cat /proc/sys/kernel/printk_ratelimit)
    old_burst=$(cat /proc/sys/kernel/printk_ratelimit_burst)
    sudo sysctl -q -w kernel.printk_ratelimit=0 kernel.printk_ratelimit_burst=100000

    # Control profile for AppArmor: the real one without read access to the
    # configuration, under another name. Traefik must fail to start with it.
    sed -e "s/traefik-edge/$control_profile/g" -e '\#^ */etc/traefik/#d' \
        "$repo/security/apparmor/traefik-edge" > "$work/$control_profile"
    ! grep -q '^ */etc/traefik/' "$work/$control_profile" || die "control profile still allows /etc/traefik"
    grep -q "^profile $control_profile " "$work/$control_profile" || die "control profile has no profile line"
    sudo apparmor_parser -r "$work/$control_profile"

    control_since=$(date +%s)
    control_marker=$(set_marker control)
    run_like_compose "$work/security/seccomp-control.json" traefik-edge \
        --entrypoint /usr/local/bin/traefik "$image" version >/dev/null \
        || die "control run for seccomp did not start"
    if run_like_compose "$work/security/seccomp-traefik.json" "$control_profile" "$image" >"$work/control.out" 2>&1; then
        die "control run for AppArmor: Traefik started without access to its configuration"
    fi
    sleep 1
    kernel_log_since "$control_marker" "$control_since" > "$work/control.kernel.log"
    sched_getaffinity=204
    if grep -E 'type=(1326|SECCOMP)' "$work/control.kernel.log" | grep "syscall=$sched_getaffinity " >/dev/null; then
        pass "control: a call refused by seccomp appears in the kernel log"
    else
        fail "control: a call refused by seccomp appears in the kernel log" "no message, so the seccomp result below means nothing"
    fi
    if grep 'apparmor="DENIED"' "$work/control.kernel.log" | grep "profile=\"$control_profile\"" >/dev/null; then
        pass "control: an AppArmor denial appears in the kernel log"
    else
        fail "control: an AppArmor denial appears in the kernel log" "no message, so the AppArmor result below means nothing"
    fi
    sudo apparmor_parser -R "$work/$control_profile"
    endgroup

    test_since=$(date +%s)
    test_marker=$(set_marker test)
fi

# ---- Start ------------------------------------------------------------------

group "Start the stack"
started=1
if dc up --detach --wait --wait-timeout 120; then
    pass "stack starts, traefik is healthy (healthcheck through docker exec)"
else
    fail "stack starts, traefik is healthy (healthcheck through docker exec)"
    started=0
    dc ps --all || true
    dc logs --no-color --tail 80 || true
fi
endgroup

# Without a running stack the remaining checks would only wait for their
# timeouts. The kernel log below is still read: it usually names the reason.
if [ "$started" = 1 ]; then

proxy_container=$(dc ps --all --quiet acme-proxy | head -n 1)

confined() {
    local container=$1 profile=$2 pid
    [ "$(docker inspect -f '{{.AppArmorProfile}}' "$container")" = "$profile" ] || { echo "AppArmor profile is not $profile"; return 1; }
    pid=$(docker inspect -f '{{.State.Pid}}' "$container")
    grep -q '^Seccomp:[[:space:]]*2$' "/proc/$pid/status" || { echo "no seccomp filter"; return 1; }
    grep -q '^NoNewPrivs:[[:space:]]*1$' "/proc/$pid/status" || { echo "no_new_privs is not set"; return 1; }
}
check "traefik runs under the profile traefik-edge with a seccomp filter" confined traefik traefik-edge
check "acme-proxy runs under the profile smokescreen-edge with a seccomp filter" confined "$proxy_container" smokescreen-edge

# ---- Requests ---------------------------------------------------------------

http_code() { curl -sS -o /dev/null -w '%{http_code}' --max-time 5 "$@"; }
https_code() { # <host> <port> [curl options]
    local host=$1 port=$2; shift 2
    http_code -k --resolve "$host:$port:$bind_ip" "$@" "https://$host:$port/"
}
served_cert() { # <host>: issuer and serial of the certificate served for it
    openssl s_client -connect "$bind_ip:443" -servername "$1" </dev/null 2>/dev/null | openssl x509 -noout -issuer -serial 2>/dev/null
}
is() { [ "$("${@:2}" 2>/dev/null)" = "$1" ]; }

group "Requests"
# Traefik answers GET with 301 and other methods with 308.
redirects() {
    curl -sS -o /dev/null -w '%{http_code} %{redirect_url}' --max-time 5 -H 'Host: app.edge.test' "http://$bind_ip/" \
        | grep -E '^30[18] https://app\.edge\.test/'
}
check "port 80 redirects to https" redirects

if wait_for 120 is 200 https_code app.edge.test 443; then
    pass "certificate from the test CA is issued through the proxy, request reaches the backend"
else
    fail "certificate from the test CA is issued through the proxy, request reaches the backend" "no answer with 200 within 120 s"
fi
cert_before=$(served_cert app.edge.test || true)
check "the served certificate is the one from the test CA" grep -qi 'pebble' <<<"$cert_before"
check "the proxy log shows the tunnel to the test CA" \
    sh -c "docker logs '$proxy_container' 2>&1 | grep 'CANONICAL-PROXY-DECISION' | grep -q pebble"

# curl exit code 35: the TLS handshake failed (and not: nothing is listening).
unknown_sni() {
    local status=0
    curl -sS -o /dev/null -k --max-time 5 --resolve "unknown.edge.test:443:$bind_ip" https://unknown.edge.test/ || status=$?
    [ "$status" = 35 ] || { echo "curl exit code $status, expected 35"; return 1; }
}
check "an unknown host name is refused in the TLS handshake" unknown_sni
check "the standard chain is applied (HSTS header)" \
    sh -c "curl -sS -k -I --max-time 5 --resolve 'app.edge.test:443:$bind_ip' https://app.edge.test/ | grep -qi '^strict-transport-security:'"
check "HTTP/2 works" is 2 curl -sS -o /dev/null -w '%{http_version}' -k --http2 --max-time 5 --resolve "app.edge.test:443:$bind_ip" https://app.edge.test/
check "the additional port 8510 reaches websecure" is 200 https_code app.edge.test 8510
h3() { "$h3get" "$bind_ip:443" https://app.edge.test/ | grep '^200 HTTP/3' >/dev/null; }
check "HTTP/3 works (QUIC on UDP 443)" h3

# A new service file, with a second certificate written to the existing store.
cat > "$work/config/dynamic/smoke-reload.yaml" <<'YAML'
http:
  routers:
    smoke-reload:
      rule: "Host(`reload.edge.test`)"
      service: smoke-whoami
      tls:
        certResolver: pebble
YAML
if wait_for 120 is 200 https_code reload.edge.test 443; then
    pass "a new service file is picked up without a restart, second certificate issued"
else
    fail "a new service file is picked up without a restart, second certificate issued" "no answer with 200 within 120 s"
fi
endgroup

# ---- Restart and stop -------------------------------------------------------

group "Restart and stop"
dc restart traefik >/dev/null 2>&1 || true
if wait_for 60 is 200 https_code app.edge.test 443; then
    cert_after=$(served_cert app.edge.test || true)
    if [ -n "$cert_before" ] && [ "$cert_before" = "$cert_after" ]; then
        pass "after a restart the stored certificate is served again"
    else
        fail "after a restart the stored certificate is served again" "certificate changed or missing"
    fi
else
    fail "after a restart the stored certificate is served again" "no answer with 200 within 60 s"
fi
healthy() { [ "$(docker inspect -f '{{.State.Health.Status}}' traefik 2>/dev/null)" = healthy ]; }
if wait_for 90 healthy; then pass "traefik is healthy after the restart"; else fail "traefik is healthy after the restart"; fi

dc stop --timeout 30 >/dev/null 2>&1 || true
# exit code 0, not killed by the OOM killer; prints both otherwise.
stopped_cleanly() {
    local state
    state=$(docker inspect -f '{{.State.ExitCode}} {{.State.OOMKilled}} {{.State.Error}}' "$1")
    [ "$state" = "0 false " ] || { echo "exit code, OOM killed, error: $state"; return 1; }
}
check "traefik stops cleanly on SIGTERM" stopped_cleanly traefik
check "acme-proxy stops cleanly on SIGTERM" stopped_cleanly "$proxy_container"

docker logs traefik > "$work/traefik.log" 2>&1 || true
docker logs "$proxy_container" > "$work/acme-proxy.log" 2>&1 || true
# The access log is JSON on stdout; everything else is the Traefik log.
grep -v '^{' "$work/traefik.log" > "$work/traefik.messages.log" || true
no_permission_errors() { ! grep -i -E 'permission denied|operation not permitted' "$1"; }
check "no permission error in the Traefik log" no_permission_errors "$work/traefik.messages.log"
check "no permission error in the proxy log" no_permission_errors "$work/acme-proxy.log"
endgroup

group "Traefik log (without the access log)"
cat "$work/traefik.messages.log"
endgroup
if [ "$failures" -gt 0 ]; then
    group "Proxy log"
    cat "$work/acme-proxy.log"
    endgroup
fi

fi # started

# ---- Kernel log -------------------------------------------------------------

if [ "$no_sudo" != 1 ]; then
    group "Kernel log"
    sleep 1
    kernel_log_since "$test_marker" "$test_since" > "$work/kernel.log"
    python3 - "$work/kernel.log" "$here/seccomp-expected" > "$work/kernel.report" <<'PY' || true
import re, sys

log_path, expected_path = sys.argv[1], sys.argv[2]

names = {}
for header in ("/usr/include/x86_64-linux-gnu/asm/unistd_64.h", "/usr/include/asm/unistd_64.h"):
    try:
        with open(header, encoding="utf-8") as fh:
            for line in fh:
                m = re.match(r"#define __NR_(\w+)\s+(\d+)\s*$", line)
                if m:
                    names[int(m.group(2))] = m.group(1)
        break
    except OSError:
        continue

expected = set()
with open(expected_path, encoding="utf-8") as fh:
    for line in fh:
        fields = line.split("#", 1)[0].split()
        if len(fields) == 2:
            expected.add((fields[0], fields[1]))

apparmor, seccomp, lost = [], {}, []
with open(log_path, encoding="utf-8", errors="replace") as fh:
    for line in fh:
        line = line.rstrip("\n")
        if 'apparmor="DENIED"' in line and re.search(r'profile="(traefik-edge|smokescreen-edge)"', line):
            apparmor.append(line)
        elif re.search(r"type=(1326|SECCOMP)\b", line):
            comm = re.search(r'comm="([^"]*)"', line)
            number = re.search(r"\bsyscall=(\d+)", line)
            if comm and number:
                n = int(number.group(1))
                key = (comm.group(1), names.get(n, f"syscall_{n}"))
                seccomp.setdefault(key, [0, line])[0] += 1
        elif re.search(r"audit_lost=|audit: rate limit exceeded|audit: backlog limit exceeded|callbacks suppressed", line):
            lost.append(line)

for line in apparmor:
    print(f"APPARMOR\t{line}")
for (comm, name), (count, line) in sorted(seccomp.items()):
    kind = "SECCOMP-EXPECTED" if (comm, name) in expected else "SECCOMP"
    print(f"{kind}\t{comm} {name}\t{count}x\t{line}")
for comm, name in sorted(expected - set(seccomp)):
    print(f"SECCOMP-UNUSED\t{comm} {name}")
for line in lost:
    print(f"LOST\t{line}")
PY
    cat "$work/kernel.report"
    count() { grep -c "^$1	" "$work/kernel.report" || true; }
    if [ "$(count APPARMOR)" = 0 ]; then
        pass "no AppArmor denial for traefik-edge and smokescreen-edge"
    else
        fail "no AppArmor denial for traefik-edge and smokescreen-edge" "$(count APPARMOR) message(s), see the kernel log group"
    fi
    if [ "$(count SECCOMP)" = 0 ]; then
        pass "no system call refused by seccomp beyond tests/smoke/seccomp-expected"
    else
        fail "no system call refused by seccomp beyond tests/smoke/seccomp-expected" \
            "$(grep '^SECCOMP	' "$work/kernel.report" | cut -f 2 | tr '\n' ',' | sed 's/,$//')"
    fi
    if [ "$(count LOST)" = 0 ]; then
        pass "the kernel log is complete"
    else
        fail "the kernel log is complete" "messages were dropped"
    fi
    if [ "$(count SECCOMP-UNUSED)" != 0 ]; then
        say "note: listed in tests/smoke/seccomp-expected but not seen: $(grep '^SECCOMP-UNUSED	' "$work/kernel.report" | cut -f 2 | tr '\n' ',' | sed 's/,$//')"
    fi
    endgroup
fi

# ---- Result -----------------------------------------------------------------

if [ -n "${GITHUB_STEP_SUMMARY:-}" ]; then
    {
        echo "### Profile quick test"
        echo
        [ "$no_sudo" != 1 ] || echo "Run without root: profiles not loaded by the test, kernel log not read."
        echo "| Result | Check |"
        echo "|---|---|"
        for r in "${results[@]}"; do
            echo "| ${r%%|*} | ${r#*|} |"
        done
        if [ -s "$work/kernel.report" ]; then
            echo
            echo "Kernel log:"
            echo
            echo '```'
            cut -f 1-3 "$work/kernel.report"
            echo '```'
        fi
    } >> "$GITHUB_STEP_SUMMARY"
fi

say
if [ "$failures" -gt 0 ]; then
    say "$failures check(s) failed"
    exit 1
fi
say "all ${#results[@]} checks passed"
