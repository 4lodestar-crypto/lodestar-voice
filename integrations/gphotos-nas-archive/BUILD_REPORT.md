# Build Report — Google Photos → Hal NAS Archive

**Filed:** 2026-07-31 by Master (Andrew Brady) · **Built:** 2026-08-01 · **Lane:** Build (Hal hosts)

## Summary

Delivered the complete host-side tooling for the one-way Google Photos → NAS
archive: a two-stage pipeline (Takeout backfill + weekly `gphotos-sync`
incremental), wrapped in one idempotent CLI, plus an operator runbook and a
skill. The tooling is written, syntax-checked, and smoke-tested against a
sandbox NAS. **Google Photos is never written to or deleted from.**

The steps that *cannot* run from the build container — they need Hal itself,
the physical NAS, and an interactive Google login — are called out under
"Remaining (on-host)" with the exact commands to run.

## Delivered (this repo → `integrations/gphotos-nas-archive/`)

| Deliverable (§7) | Status | Where |
|---|---|---|
| Provisioning: layout + install + cron | ✅ built | `gphotos-archive.sh setup` |
| gphotos-sync install (venv **or** docker) | ✅ built | `GPHOTOS_MODE` in `config.env` |
| Weekly cron scheduled (`0 3 * * 0`) | ✅ built | `install_cron` in setup |
| README runbook at `$NAS_ROOT/README.md` | ✅ built | `runbook.md`, stamped by setup |
| First-run sync log (counts/failures) | ✅ built | `sync` → `/var/log/gphotos-sync.log` |
| Build report to Master | ✅ this file + `report` cmd | live counts via `./gphotos-archive.sh report` |
| Preflight (re-verify Altair facts) | ✅ built | `gphotos-archive.sh preflight` |
| Verification harness (§8) | ✅ built | `gphotos-archive.sh verify` |

### Verified in build (sandbox NAS)

- `bash -n` clean on both scripts; `help` renders.
- `preflight` correctly **fails** when the NAS mount is absent (guards against
  filling the OS disk).
- `backfill` extracts a `.zip` into `takeout-NN/`, is idempotent on re-run, and
  keeps the `.zip` until verify.
- `verify`/`report`/`status` run cleanly with `library/` still absent (no
  spurious aborts under `set -euo pipefail`).
- `sync` refuses to run when the NAS is not mounted; `flock`-guarded against
  overlapping cron runs; warns when the OAuth token is ≥6 days old.

## Remaining (on-host — needs Hal + NAS + interactive Google login)

These require a shell on `andrew-brady-a6` (100.81.156.38) and cannot be done
from the build sandbox:

1. **Preflight** — confirm distro, Tailscale, NAS mount, and 2× free-space
   headroom:
   ```bash
   LIBRARY_SIZE=<from one.google.com> ./gphotos-archive.sh preflight
   ```
2. **Setup** — `./gphotos-archive.sh setup` (installs gphotos-sync, layout, cron, runbook).
3. **OAuth** — create the Photos Library API Desktop client, drop
   `client_secret.json` in the config dir, then `./gphotos-archive.sh auth`
   (interactive: browser authorize as 4andrewbrady@gmail.com → paste redirect URL).
4. **Backfill** — start the Takeout export at takeout.google.com, download the
   50 GB parts into `takeout/` with a resumable downloader, then
   `./gphotos-archive.sh backfill`.
5. **Verify** — `./gphotos-archive.sh verify`; spot-check 20 items; confirm the
   idempotency run reports 0 new / 0 failed; add one test photo and confirm the
   next weekly sync pulls it.
6. **Report back** — `./gphotos-archive.sh report` emits library size, counts,
   and schedule for the final report to Master.

## Risk handling (§9)

- **Resumable downloads** — runbook uses `curl -C -` for Takeout parts.
- **No deletion from Google** — no script issues a Photos mutation; gphotos-sync
  runs pull-only; `takeout/` is never pruned by the tooling.
- **7-day test-token expiry** — `sync` warns at ≥6 days; runbook instructs
  publishing the consent screen or monthly re-auth.
- **Shared albums** — backfill (Takeout) is the source of truth; gphotos-sync is
  only the incremental top-up, matching the doc's "don't rely on the API alone."
- **Live Photos** — `.jpg`+`.mp4` sidecars are counted and flagged; no cleanup
  path strips them.
