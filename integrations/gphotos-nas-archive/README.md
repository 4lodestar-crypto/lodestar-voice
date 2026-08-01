# gphotos-nas-archive

Host-side tooling that builds a **one-way archive of Google Photos onto Hal's
NAS**. Google Photos stays primary; this makes a second local copy so the
library exists in two places. **Read-only toward Google — nothing is ever
deleted from the cloud.**

This is deployment tooling, not part of the Android app — it lives here
alongside the other host-side helpers under `integrations/`.

## Design

```
Stage 1 (one-time)   Google Takeout export   →  $NAS_ROOT/takeout/
Stage 2 (weekly cron) gphotos-sync (MIT)      →  $NAS_ROOT/library/
```

- **Takeout** gives the complete backfill: albums, **shared items**, metadata
  JSON, original quality — no API quota/keys, and it is the only source that
  includes shared albums.
- **gphotos-sync** keeps the mirror current, deduping by media ID and pulling
  only new items. It is invoked pull-only; no delete/mutate flags are ever passed.

## Files

| File | Purpose |
|------|---------|
| `gphotos-archive.sh` | CLI dispatcher: `preflight`, `setup`, `auth`, `backfill`, `sync`, `verify`, `report`, `status` |
| `lib/common.sh` | Shared config loader + helpers |
| `config.env.example` | All tunables (NAS root, account, cron, install mode) |
| `runbook.md` | Operator runbook; `setup` stamps a copy to `$NAS_ROOT/README.md` |
| `SKILL.md` | Agent-facing instructions for re-running the sync |
| `BUILD_REPORT.md` | Status of this build + what remains for on-host execution |

## Deploy to Hal

```bash
# 1. Copy this directory to Hal (e.g. rsync over Tailscale) and cd into it.
cp config.env.example config.env      # edit NAS_ROOT / GOOGLE_ACCOUNT / schedule

# 2. Verify the host, NAS mount, and free space (safe, read-only).
LIBRARY_SIZE=350G ./gphotos-archive.sh preflight

# 3. Install gphotos-sync, create the §6 layout, schedule the weekly cron.
./gphotos-archive.sh setup

# 4. Create the OAuth Desktop client, drop client_secret.json in the config
#    dir (see `status`), then authorize once:
./gphotos-archive.sh auth

# 5. Do the Takeout export (see runbook), download parts into takeout/, then:
./gphotos-archive.sh backfill
./gphotos-archive.sh verify
```

## Install modes

`config.env` → `GPHOTOS_MODE=venv` (default; `python3 -m venv` + `pip install
gphotos-sync`) or `GPHOTOS_MODE=docker` (uses
`ghcr.io/gilesknap/gphotos-sync`). Both run pull-only against
`$NAS_ROOT/library`.

## Safety guarantees

- No script deletes from Google Photos or from `takeout/`.
- `sync` refuses to run if the NAS is not mounted (so an offline NAS can never
  silently fill the OS disk).
- `sync` is `flock`-guarded so overlapping cron runs cannot collide.
- Live Photo `.jpg`+`.mp4` sidecars are counted and reported, never stripped.

See `BUILD_REPORT.md` for the current state of the build and the steps that
require interactive/on-host access.
