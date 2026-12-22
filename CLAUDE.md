# CLAUDE.md

This file provides guidance to Claude Code (claude.ai/code) when working with code in this repository.

## Overview

Plex for the UYE music library, packaged as two signed images: `plex-hub` (the official image plus
settings and start-up scripts) and `plex-exporter` (Prometheus metrics and a listening log).
See README.md for deployment, updates and access for friends.

**Merging to `main` is a production deploy**: CI signs the images and `uye-deploy` on the server
applies them. Compose manifests, volumes, networks and WireGuard live in `infra-ansible`, the site in
`infra-edge`, the dashboard in `infra-observability`. Never deploy by hand.

## Common Commands

```bash
docker build -t ph:dev -f docker/plex/Dockerfile .
docker build -t pe:dev -f docker/exporter/Dockerfile .
tests/smoke.sh ph:dev pe:dev            # the same test as in CI, about 30 seconds
python3 -m unittest discover -s tests   # exporter only
scripts/update-plex.sh                  # move the Dockerfile to the newest stable Plex
```

## Repository Structure

- `docker/plex/root/etc/plex-hub/preferences.conf` — settings applied at every start
- `docker/plex/root/etc/cont-init.d/` — start-up steps, after the official image's own (40-50)
- `docker/plex/root/usr/local/bin/` — `plex-db-snapshot` (runs at start); `plex-claim`, `plex-token`
  and `plex-libraries` (called by `infra-ansible/playbooks/plex.yml`)
- `docker/exporter/exporter.py` — standard library only
- `tests/smoke.sh` — starts both images with production privileges; `tests/snapshot.sh` runs inside it

## Rules

- The repository is public. Tokens never go into the images, the logs or a command line.
- `allowedNetworks` stays empty, `RelayEnabled` and `PublishServerOnPlexOnlineKey` stay `0`. Plex had
  exploited remote code execution bugs in 2026, so the server must not be reachable from the internet.
- Never go below Plex 1.43.3.10861, and never to an older version than the one on the server.
- The container needs the capability `KILL` and a stop timeout above 10 seconds. Without them Docker
  kills Plex with an open database.
- No user or track names in metric labels (`infra-telemetry/docs/telemetry-contract.md`); they go to
  the log.
- `update-plex.yml` must start `ci.yml` itself: pushes made with `GITHUB_TOKEN` trigger no workflow.
