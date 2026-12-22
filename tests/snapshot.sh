#!/usr/bin/env bash
# Logic of plex-db-snapshot on fake databases. Runs inside the plex image, started by smoke.sh.
set -euo pipefail

export PLEX_HUB_CONFIG
PLEX_HUB_CONFIG=$(mktemp -d)
databases="$PLEX_HUB_CONFIG/Library/Application Support/Plex Media Server/Plug-in Support/Databases"
db="$databases/com.plexapp.plugins.library.db"
blobs="$databases/com.plexapp.plugins.library.blobs.db"
snapshots="$PLEX_HUB_CONFIG/.plex-hub/snapshots"

fail() { echo "FAIL: snapshot: $*" >&2; exit 1; }
same() { [[ "$(cat "$1" 2>/dev/null)" == "$2" ]] || fail "$1 is '$(cat "$1" 2>/dev/null)', expected '$2'"; }
run() { plex-db-snapshot "$1" >/dev/null 2>&1; }

run 1.9.0.5-aaa || fail 'first start failed'
[[ -z "$(ls "$snapshots")" ]] || fail 'copied a database that does not exist'

mkdir -p "$databases"
echo old > "$db"; echo old-blobs > "$blobs"; echo old-wal > "$db-wal"
run 1.9.0.5-aaa
[[ -z "$(ls "$snapshots")" ]] || fail 'copied without a version change'

# 1.10 is newer than 1.9 although it sorts before it as text.
run 1.10.0.1-bbb || fail 'update failed'
same "$snapshots/1.9.0.5-aaa/${db##*/}" old
same "$snapshots/1.9.0.5-aaa/${blobs##*/}" old-blobs
same "$snapshots/1.9.0.5-aaa/${db##*/}-wal" old-wal
same "$db" old

# The new version migrates, fails, and uye-deploy starts the previous image.
echo migrated > "$db"; rm "$db-wal"; echo migrated-shm > "$db-shm"
run 1.9.0.5-aaa || fail 'rollback failed'
same "$db" old
same "$db-wal" old-wal
[[ ! -e "$db-shm" ]] || fail 'a file of the newer database was left behind'
same "$snapshots/1.10.0.1-bbb/${db##*/}" migrated
run 1.9.0.5-aaa || fail 'restart after the rollback failed'
same "$db" old

# The next update replaces the only copy.
echo old2 > "$db"
run 1.11.0.1-ccc || fail 'second update failed'
[[ "$(ls "$snapshots")" == 1.9.0.5-aaa ]] || fail "expected one copy, found: $(ls "$snapshots")"
same "$snapshots/1.9.0.5-aaa/${db##*/}" old2

# No copy for that version: Plex must not start, and nothing changes.
if run 1.8.0.1-ddd; then fail 'started an older version without a copy'; fi
same "$db" old2
same "$PLEX_HUB_CONFIG/.plex-hub/version" 1.11.0.1-ccc

# A copy that cannot be written stops the update and keeps the previous copy.
chmod 000 "$blobs"
if run 1.12.0.1-eee; then fail 'updated without a complete copy'; fi
chmod 644 "$blobs"
same "$snapshots/1.9.0.5-aaa/${db##*/}" old2
run 1.12.0.1-eee || fail 'retry after a failed copy did not work'
same "$snapshots/1.11.0.1-ccc/${db##*/}" old2
echo 'snapshot: OK'
