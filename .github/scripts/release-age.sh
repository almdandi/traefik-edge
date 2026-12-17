#!/usr/bin/env bash
# Sets the commit status "Traefik release age" on pull requests.
#
#   release-age.sh <pull request number>...    the given pull requests
#   release-age.sh --all                       every open pull request
#
# A pull request that changes TRAEFIK_VERSION in image/Dockerfile gets
#   success  when that version was released on GitHub at least MIN_AGE_DAYS
#            (default 7) days ago,
#   pending  before, with the date from which it is old enough,
#   failure  when there is no such release on GitHub.
# A pull request that does not change the version gets success.
#
# Renovate merges only when every status is green, so a pending status holds
# its pull request back. The age is taken from the release on GitHub, not
# from Docker Hub, where a rebuilt image is pushed again under the same tag.
# CI sets the status when a pull request is opened or updated; the nightly
# workflow sets it again every day, which turns pending into success.
#
# Environment: GH_TOKEN (with statuses: write), GITHUB_REPOSITORY.
# DRY_RUN=1 prints the statuses instead of setting them.
set -euo pipefail

context="Traefik release age"
min_days=${MIN_AGE_DAYS:-7}
repo=${GITHUB_REPOSITORY:?set GITHUB_REPOSITORY}

version_at() { # <commit>: TRAEFIK_VERSION in image/Dockerfile at that commit
    gh api "repos/$repo/contents/image/Dockerfile?ref=$1" -H "Accept: application/vnd.github.raw" \
        | sed -n 's/^ARG TRAEFIK_VERSION=//p' | head -n 1
}

set_status() { # <commit> <state> <description> [<url>]
    if [ "${DRY_RUN:-0}" = 1 ]; then echo "  (dry run) $2: $3"; return; fi
    gh api --method POST "repos/$repo/statuses/$1" -f "state=$2" -f "context=$context" \
        -f "description=${3:0:140}" ${4:+-f "target_url=$4"} >/dev/null
    echo "  $2: $3"
}

check() { # <pull request number>
    local pr=$1 head base new old published ready now
    read -r head base < <(gh api "repos/$repo/pulls/$pr" --jq '[.head.sha, .base.sha] | @tsv')
    new=$(version_at "$head")
    old=$(version_at "$base")
    echo "#$pr: ${old:-none} -> ${new:-none}"
    if [ -z "$new" ] || [ "$new" = "$old" ]; then
        set_status "$head" success "Traefik version unchanged"
        return
    fi
    if ! published=$(gh api "repos/traefik/traefik/releases/tags/$new" --jq 'select(.draft == false) | .published_at' 2>/dev/null) \
        || [ -z "$published" ]; then
        set_status "$head" failure "No release $new of traefik/traefik on GitHub"
        return
    fi
    ready=$(date -u -d "$published + $min_days days" +%s)
    now=$(date -u +%s)
    local url="https://github.com/traefik/traefik/releases/tag/$new"
    if [ "$now" -ge "$ready" ]; then
        set_status "$head" success "$new released ${published:0:10}, older than $min_days days" "$url"
    else
        set_status "$head" pending "$new released ${published:0:10}, waits until $(date -u -d "@$ready" +%Y-%m-%d)" "$url"
    fi
}

if [ "${1:-}" = --all ]; then
    mapfile -t prs < <(gh api "repos/$repo/pulls?state=open&per_page=100" --jq '.[].number')
    set -- "${prs[@]}"
fi
[ $# -gt 0 ] || { echo "no pull requests"; exit 0; }
for pr in "$@"; do
    case "$pr" in *[!0-9]*) echo "error: not a pull request number: $pr" >&2; exit 2 ;; esac
    check "$pr"
done
