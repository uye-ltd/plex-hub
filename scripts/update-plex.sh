#!/usr/bin/env bash
# Point docker/plex/Dockerfile at the newest stable Plex image. Prints "<old> <new>" after a change
# and nothing when the version is current. Used by .github/workflows/update-plex.yml.
#
# Dependabot cannot do this: Plex tags end with a build hash (1.43.6.11212-fa660d0cd), and it
# compares only tags with the same suffix.
set -euo pipefail

dockerfile="$(cd "$(dirname "$0")/.." && pwd)/docker/plex/Dockerfile"
image=docker.io/plexinc/pms-docker
hub=${PLEX_HUB_API:-https://hub.docker.com/v2/repositories/plexinc/pms-docker/tags}

current=$(sed -n "s|^FROM $image:\([^@]*\)@sha256:[0-9a-f]\{64\}\$|\1|p" "$dockerfile")
[[ -n "$current" ]] || { echo "no pinned $image in $dockerfile" >&2; exit 1; }

# `latest` is the stable channel. It names no version, so find the version tag with its digest.
digest=$(curl -fsS -m 30 --retry 3 "$hub/latest" | jq -er .digest)
[[ "$digest" =~ ^sha256:[0-9a-f]{64}$ ]] || { echo "unexpected digest: $digest" >&2; exit 1; }
new=$(curl -fsS -m 30 --retry 3 "$hub?page_size=100&ordering=last_updated" | jq -er --arg digest "$digest" \
    '[.results[] | select(.digest == $digest) | .name | select(test("^[0-9]+(\\.[0-9]+){3}-[0-9a-f]+$"))] | first')

[[ "$new" != "$current" ]] || exit 0
newest=$(printf '%s\n' "${current%%-*}" "${new%%-*}" | sort -V | tail -n 1)
if [[ "$newest" != "${new%%-*}" ]]; then
    # The database cannot go back, so a withdrawn release needs a decision, not an automatic change.
    echo "the stable channel went back from $current to $new; not following" >&2
    exit 1
fi

sed -i.bak "s|^FROM $image:.*\$|FROM $image:$new@$digest|" "$dockerfile"
rm "$dockerfile.bak"
echo "$current $new"
