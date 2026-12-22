#!/usr/bin/env bash
# Start both images the way production does and check what the deployment depends on.
# Usage: tests/smoke.sh <plex image> <exporter image>
set -euo pipefail

plex_image=$1
exporter_image=$2
repo=$(cd "$(dirname "$0")/.." && pwd)
id="plex-smoke-$$"
tmp=$(mktemp -d)
# shellcheck disable=SC2054 # the comma belongs to the tmpfs options
# The same privileges as in infra-ansible. KILL lets the init system stop Plex, which runs as
# another user; without it every stop is a hard kill with an open database.
plex_options=(--cap-drop ALL --cap-add CHOWN --cap-add DAC_OVERRIDE --cap-add KILL --cap-add SETGID
    --cap-add SETUID --security-opt no-new-privileges:true --tmpfs /transcode:size=512m,mode=1777)

cleanup() {
    docker stop -t 1 "$id-plex" "$id-exporter" "$id-refused" >/dev/null 2>&1 || true
    docker network rm "$id" >/dev/null 2>&1 || true
    rm -rf "$tmp"
}
trap cleanup EXIT
fail() {
    echo "FAIL: $*" >&2
    docker logs --tail 40 "$id-plex" >&2 2>/dev/null || true
    docker logs --tail 20 "$id-exporter" >&2 2>/dev/null || true
    exit 1
}
wait_for() {  # wait_for <seconds> <description> <command...>
    local tries=$1 what=$2
    shift 2
    for _ in $(seq "$tries"); do
        if "$@" >/dev/null 2>&1; then return; fi
        sleep 1
    done
    fail "$what"
}
inside() { docker exec "$id-plex" "$@"; }
get() { inside curl -q -fsS -m 10 "http://127.0.0.1:32400$1"; }
preferences() { inside cat '/config/Library/Application Support/Plex Media Server/Preferences.xml'; }

# --- Independent of the running server, in the background -----------------------------------------
docker run --rm --user plex -v "$repo/tests/snapshot.sh:/snapshot.sh:ro" --entrypoint bash \
    "$plex_image" /snapshot.sh &
snapshot_test=$!

# An older Plex on a newer database without a copy: the container must stop, not start Plex.
docker run --rm --name "$id-refused" "${plex_options[@]}" --entrypoint bash "$plex_image" -c '
    dir="/config/Library/Application Support/Plex Media Server/Plug-in Support/Databases"
    mkdir -p "$dir" /config/.plex-hub
    echo newer > "$dir/com.plexapp.plugins.library.db"
    echo 99.0.0.1-newer > /config/.plex-hub/version
    chown -R plex:plex /config
    exec /init' >"$tmp/refused.log" 2>&1 &
refused_test=$!

# --- The server -----------------------------------------------------------------------------------
docker network create "$id" >/dev/null
docker run -d --rm --name "$id-plex" --network "$id" -p 127.0.0.1::32400 \
    "${plex_options[@]}" -e TZ=Europe/Moscow -v "$repo/tests/fixtures/music:/music:ro" "$plex_image" >/dev/null
# Production uses http://plex:32400 with a token. A server without an owner needs no token, but only
# for requests to its IP address.
address=$(docker inspect -f '{{range .NetworkSettings.Networks}}{{.IPAddress}}{{end}}' "$id-plex")
docker run -d --rm --name "$id-exporter" --network "$id" --read-only --cap-drop ALL \
    --security-opt no-new-privileges:true -e PLEX_URL="http://$address:32400" -e PLEX_TOKEN_FILE=/run/plex/token \
    "$exporter_image" >/dev/null
# /healthcheck.sh is the production health check.
wait_for 60 'Plex did not start' inside /healthcheck.sh

version=$(get /identity | sed -n 's/.*machineIdentifier=.* version="\([^"]*\)".*/\1/p')
oldest=1.43.3.10861  # first version without the exploited CVE-2026-96652 chain
[[ "$(printf '%s\n' "$oldest" "${version%%-*}" | sort -V | head -n 1)" == "$oldest" ]] || fail "Plex $version is vulnerable"
# shellcheck disable=SC2016 # expanded by dpkg-query
installed=$(inside dpkg-query -W -f='${Version}' plexmediaserver)
[[ "$installed" == "$version" ]] || fail "running $version, installed $installed"

# Every setting is known to this Plex version and has our value. Two are hidden from the list
# without Plex Pass or an account; Plex still has to keep them in its file.
get /:/prefs > "$tmp/prefs.xml"
check_preferences() {
    preferences > "$tmp/Preferences.xml"
    python3 - "$repo/docker/plex/root/etc/plex-hub/preferences.conf" "$tmp/prefs.xml" "$tmp/Preferences.xml" <<'PY'
import sys
import xml.etree.ElementTree as ElementTree

conf, listed, stored = sys.argv[1:]
listed = {item.get('id'): item.get('value') for item in ElementTree.parse(listed).getroot()}
stored = ElementTree.parse(stored).getroot().attrib
hidden = {'MusicAnalysisBehavior', 'LanNetworksBandwidth'}
for line in open(conf, encoding='utf-8'):
    if line.strip() and not line.startswith('#'):
        name, value = line.rstrip('\n').split('=', 1)
        if name not in listed and name not in hidden:
            sys.exit(f'FAIL: this Plex version has no setting {name}')
        if listed.get(name, value) != value or stored.get(name) != value:
            sys.exit(f'FAIL: {name} is {listed.get(name)!r} / {stored.get(name)!r}, expected {value!r}')
PY
}
check_preferences || fail 'settings differ from preferences.conf'

# Requests through infra-edge carry X-Forwarded-For. Without a login they get nothing, not even
# from a server that has no owner yet.
published="http://$(docker port "$id-plex" 32400/tcp)"
for client in 192.168.1.20 10.0.1.2 203.0.113.5; do
    status=$(curl -s -m 10 -o /dev/null -w '%{http_code}' -H "X-Forwarded-For: $client" "$published/library/sections")
    [[ "$status" == 401 ]] || fail "a proxied request from $client got HTTP $status without a login"
done

if inside plex-token >/dev/null 2>&1; then fail 'plex-token succeeded on an unclaimed server'; fi
if echo 'not-a-claim' | docker exec -i "$id-plex" plex-claim 2>/dev/null; then fail 'plex-claim accepted a malformed token'; fi

# --- Libraries ------------------------------------------------------------------------------------
[[ "$(inside plex-libraries)" == $'created: terra_incognita\ncreated: russian_ark' ]] || fail 'libraries were not created'
[[ "$(inside plex-libraries)" == $'exists: terra_incognita\nexists: russian_ark' ]] || fail 'libraries were created twice'
get '/library/sections?includePreferences=1' > "$tmp/sections.xml"
for expected in 'language="en-US"' 'language="ru-RU"' 'agent="tv.plex.agents.music"'; do
    grep -q "$expected" "$tmp/sections.xml" || fail "no library has $expected"
done
for key in 1 2; do
    get "/library/sections/$key/prefs" > "$tmp/library.xml"
    for expected in 'respectTags true' 'genres 2' 'albumPosters 1'; do
        [[ "$(grep "id=\"${expected% *}\"" "$tmp/library.xml")" == *" value=\"${expected#* }\""* ]] || fail "library $key: expected $expected"
    done
done

scanned() { [[ "$(get "/library/sections/$1/all?type=10" | grep -c '<Track ')" == 1 ]]; }
wait_for 60 'terra_incognita was not scanned' scanned 1
wait_for 60 'russian_ark was not scanned' scanned 2
# XML encodes Cyrillic as character references, JSON does not.
inside curl -q -fsS -m 10 -H 'Accept: application/json' 'http://127.0.0.1:32400/library/sections/2/all?type=9' > "$tmp/album.json"
for expected in '"title":"Проверка"' '"parentTitle":"Дымовой Тест"' '"tag":"Дымвейв"'; do
    grep -qF "$expected" "$tmp/album.json" || fail "$expected does not come from the file tags"
done

metrics() { docker exec "$id-exporter" wget -q -O - http://127.0.0.1:9594/metrics; }
measured() { [[ "$(metrics)" == *"$1"* ]]; }
wait_for 20 'the exporter does not reach Plex' measured 'plex_up 1'
wait_for 20 'the exporter gets no sessions' measured 'plex_sessions{state="playing"} 0'
wait_for 20 'the exporter does not count the libraries' measured 'plex_library_items{library="russian_ark",type="album"}'
measured "plex_server_info{version=\"$installed\"} 1" || fail 'the exporter reports another version'

# --- Restart after a version change ----------------------------------------------------------------
# Pretend that an older version ran before, and change a setting that this repository owns.
inside curl -q -fsS -m 10 -X PUT 'http://127.0.0.1:32400/:/prefs?RelayEnabled=1'
inside bash -c 'echo 1.0.0.1-older > /config/.plex-hub/version'
started=$SECONDS
docker restart -t 60 "$id-plex" >/dev/null
[ $((SECONDS - started)) -lt 45 ] || fail 'Plex did not stop by itself'
[[ "$(docker logs "$id-plex" 2>&1)" == *'Stopping Plex Media Server'* ]] || fail 'Plex was not asked to stop'
wait_for 60 'Plex did not start again' inside /healthcheck.sh
inside test -s /config/.plex-hub/snapshots/1.0.0.1-older/com.plexapp.plugins.library.db || fail 'no copy of the database'
get /:/prefs > "$tmp/prefs.xml"
check_preferences || fail 'a changed setting survived the restart'
wait_for 20 'the library is lost after a restart' scanned 1

started=$SECONDS
docker stop -t 30 "$id-exporter" >/dev/null
[ $((SECONDS - started)) -lt 10 ] || fail 'the exporter did not stop by itself'

wait "$snapshot_test" || fail 'plex-db-snapshot'
wait "$refused_test" || true
grep -q 'there is no copy for' "$tmp/refused.log" || fail "the older version gave no reason: $(tail -5 "$tmp/refused.log")"
if grep -q 'Starting Plex Media Server' "$tmp/refused.log"; then fail 'Plex started on the database of a newer version'; fi

echo "smoke: OK (Plex $installed)"
