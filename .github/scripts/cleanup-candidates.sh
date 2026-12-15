#!/usr/bin/env bash
# Deletes old candidates from the container registry of GitHub.
#
#   cleanup-candidates.sh [keep]      default: keep the 10 newest candidates
#
# A package version (one manifest) is deleted when
#   - all of its tags are candidate-* and it is not among the newest <keep>
#     of these, or
#   - it has no tag at all and no remaining image refers to it (an image that
#     lost its tag to a newer release).
# A version that carries any other tag (latest, v3.8.1) is never deleted, also
# when it has a candidate tag as well: deleting a version removes all its
# tags. Untagged versions that are part of a remaining image (the manifests
# of an image index) are kept too.
#
# Environment: GH_TOKEN, GITHUB_REPOSITORY_OWNER, REGISTRY_IMAGE, PACKAGE
# (default traefik-edge). Docker must be logged in to the registry.
# "cleanup-candidates.sh --select [keep]" only reads the version list from
# stdin (id, creation time, tags separated by commas, digest; tab separated)
# and prints "delete <id> <digest>" or "keep <id> <digest>" for each.
set -euo pipefail

select_versions() {
    local keep=$1
    sort -t "$(printf '\t')" -k 2,2r | awk -F '\t' -v keep="$keep" '
        $3 == "" { print "untagged", $1, $4; next }
        {
            n = split($3, tags, ",")
            for (i = 1; i <= n; i++) if (tags[i] !~ /^candidate-/) { print "keep", $1, $4; next }
            if (++candidates > keep) print "delete", $1, $4; else print "keep", $1, $4
        }'
}

if [ "${1:-}" = --select ]; then
    select_versions "${2:-10}"
    exit 0
fi

keep=${1:-10}
owner=${GITHUB_REPOSITORY_OWNER:?set GITHUB_REPOSITORY_OWNER}
package=${PACKAGE:-traefik-edge}
case "$(gh api "users/$owner" --jq .type)" in
    Organization) base="orgs/$owner" ;;
    *) base="users/$owner" ;;
esac

image=${REGISTRY_IMAGE:?set REGISTRY_IMAGE}
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT

gh api --paginate "$base/packages/container/$package/versions?per_page=100" \
    --jq '.[] | [.id, .created_at, (.metadata.container.tags | join(",")), .name] | @tsv' > "$work/versions.tsv"
select_versions "$keep" < "$work/versions.tsv" > "$work/plan.txt"

# Manifests that a remaining image consists of.
: > "$work/children.txt"
while read -r action _ digest; do
    [ "$action" = keep ] || continue
    docker buildx imagetools inspect --raw "$image@$digest" \
        | python3 -c 'import json, sys; [print(m["digest"]) for m in json.load(sys.stdin).get("manifests", [])]' >> "$work/children.txt"
done < "$work/plan.txt"

status=0
deleted=0
while read -r action id digest; do
    case "$action" in
        keep) continue ;;
        untagged) ! grep -q -x -F "$digest" "$work/children.txt" || continue ;;
    esac
    if gh api --method DELETE "$base/packages/container/$package/versions/$id" >/dev/null; then
        echo "deleted version $id ($digest)"
        deleted=$((deleted + 1))
    else
        echo "::warning::could not delete version $id of the package $package"
        status=1
    fi
done < "$work/plan.txt"
echo "$(wc -l < "$work/versions.tsv") versions, $deleted deleted"
exit "$status"
