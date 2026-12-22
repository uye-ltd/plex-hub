# plex-hub

Plex Media Server for the UYE music library, used with Plexamp next to Navidrome: our settings and
start-up scripts on top of the official image, and a small Prometheus exporter.

| Image | Contents | Where it listens in production |
|---|---|---|
| `ghcr.io/uye-ltd/plex-hub` | `plexinc/pms-docker` + `docker/plex/root/` | `127.0.0.1:32400` |
| `ghcr.io/uye-ltd/plex-exporter` | `docker/exporter/exporter.py` | `telemetry-net`, port 9594 |

`https://plex.uye.rocks` is open to the LAN and WireGuard only. Port 32400 is never published to the
internet, and Remote Access and Relay stay off.

## Deployment

```
merge to main → CI: smoke test, build, sign, promote `latest` → uye-deploy on the server picks it up
```

The executor (`infra-ansible`, `roles/uye_deploy`) verifies the signatures, starts the containers,
waits for their health and restores the previous images on failure. **Merging to `main` is a
production deploy**, and every merge restarts Plex. Result of the last cycle, on the server:
`cat /run/uye-deploy/status.json`.

### First installation

1. Merge this repository, wait for CI, and make both GHCR packages public.
2. In `infra-ansible`, run each playbook with `--check --diff` first:
   `edge-prepare.yml` (certificate), `wireguard.yml` (DNS and rules for friends), `plex.yml`.
   `plex.yml` asks for a token from <https://plex.tv/claim>, which is valid for 4 minutes. It binds
   the server to your account, creates both libraries and gives the exporter its token.
3. Merge the site in `infra-edge`, then the dashboard in `infra-observability`.
4. Sign in to Plexamp at home or through WireGuard. The first scan of the library takes a while.

### Updates

`update-plex.yml` checks the stable Plex channel every night at 3:23 Moscow time. It runs the smoke
test on a new version, commits it to `main` and starts CI. Nobody reviews it.

- To pause updates, disable the workflow "Update Plex" on GitHub.
- GitHub disables scheduled workflows after 60 days without activity in the repository.
- Dependabot proposes updates of the exporter's Python image and of the GitHub Actions.

A new Plex migrates its database, and an older Plex must not run on the result. The executor rolls
back only the image, so `plex-db-snapshot` handles the database at start:

| The container starts | What happens to the database |
|---|---|
| a newer version | It is copied to `/config/.plex-hub/snapshots/` first. One copy is kept |
| the version before the update | The copy is put back |
| another older version | The container refuses to start |

This copy is on the same disk. **There are no backups**: if the disk fails, playlists, ratings, play
counts and library shares are lost. The music is not affected.

## Settings

`docker/plex/root/etc/plex-hub/preferences.conf` holds the settings that matter for access, scanning
and maintenance. They are applied at every start and override the web interface. Everything else is
managed in the web interface.

The two libraries come from `plex-libraries`: names, genres and covers from the file tags, the rest
from Plex. The script never changes an existing library. A new top-level music folder needs a mount
in `infra-ansible` (`roles/uye_deploy/files/compose/plex.yml`) and a line in that script; then run
`playbooks/plex.yml`.

### Enabling audio analysis

Sonic analysis gives Plexamp similar tracks, radio and mixes; loudness analysis levels the volume.
Both need Plex Pass. Set `MusicAnalysisBehavior` or `LoudnessAnalysisBehavior` to `scheduled` in
`preferences.conf`. They then run from 3:00 to 7:00 within the container's limit of 2 CPUs, and
26,500 tracks take many nights.

## Friends

Friends reach Plex through WireGuard. Their devices get addresses in `10.0.1.0/24`, which can open
only `https://10.0.0.1`: no home network, no internet through the server, and `infra-edge` refuses
them on every other private site.

1. Once: create the public DNS record `A plex.uye.rocks → 10.0.0.1` in Cloudflare, without the proxy.
   Friends keep their own DNS server and still find Plex.
2. For each device: add a peer as described in the `infra-ansible` README, "Adding a friend", and
   send the generated file over a private channel.
3. In Plex: Settings → Manage Library Access → invite the friend's Plex account to the libraries.

## Monitoring

The Grafana dashboard "Plex" shows health, load, sessions, library sizes and who listens to what.
Names of listeners and tracks are only in the exporter's log, so every Grafana user can read them.

## Local run

```bash
cp .env.example .env   # set PLEX_MUSIC_PATH
docker compose up --build   # http://127.0.0.1:32400/web
```

Tests, the same as in CI:

```bash
python3 -m unittest discover -s tests
docker build -t ph:dev -f docker/plex/Dockerfile .
docker build -t pe:dev -f docker/exporter/Dockerfile .
tests/smoke.sh ph:dev pe:dev
```
