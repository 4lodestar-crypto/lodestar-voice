# Google Photos → NAS Archive — Runbook

> This file is copied to `{{NAS_ROOT}}/README.md` by `gphotos-archive.sh setup`.
> Placeholders are stamped at install time.

- **Account:** {{GOOGLE_ACCOUNT}}
- **Archive root:** {{NAS_ROOT}}
- **Generated:** {{GENERATED}}
- **Direction:** one-way mirror (cloud is primary). **Nothing is ever deleted from Google Photos.**

## What lives where (§6)

```
{{NAS_ROOT}}/
├── takeout/          # Stage 1: raw Google Takeout exports (read-only after verify)
│   ├── takeout-01/ … ├── takeout-0N/
├── library/          # Stage 2: gphotos-sync incremental mirror
│   ├── albums/       # per-album folders
│   └── media/        # flat media store + metadata JSON sidecars
└── README.md         # this runbook
```

## Two stages

| Stage | Tool | Runs | Covers |
|-------|------|------|--------|
| 1 — Backfill | Google Takeout (manual export) | Once | Everything: albums, shared items, metadata JSON, originals |
| 2 — Incremental | `gphotos-sync` (MIT) | Weekly cron | New items only; dedupes by media ID |

Takeout is the source of truth for the initial copy because the Photos
Library API **cannot see shared albums** — Takeout can. gphotos-sync only
keeps the mirror current afterward.

## Re-running / operating

All commands are subcommands of `gphotos-archive.sh` in the tooling directory:

```bash
./gphotos-archive.sh preflight   # verify host + NAS mount + free space
./gphotos-archive.sh setup       # (re)install gphotos-sync, layout, cron, this runbook
./gphotos-archive.sh auth        # one-time interactive OAuth first sync
./gphotos-archive.sh backfill    # extract Takeout .zip parts into takeout-NN/
./gphotos-archive.sh sync        # one incremental pull (this is what cron runs)
./gphotos-archive.sh verify      # counts + idempotency (§8)
./gphotos-archive.sh status      # quick health snapshot
./gphotos-archive.sh report      # build report from live counts
```

## Backfill (Stage 1) — Takeout, step by step

1. Sign in as {{GOOGLE_ACCOUNT}} → <https://takeout.google.com>.
2. **Deselect all**, then enable **Google Photos** only.
3. Media type: **All photo albums / All video albums**. Format: **Original quality**.
4. Export size: **50 GB** archives (large libraries split cleanly).
5. When the export email arrives (minutes to days), download **all parts**
   into `{{NAS_ROOT}}/takeout/` using a **resumable** downloader:
   ```bash
   # Example: resume-friendly download from a Takeout link
   curl -C - -L -o {{NAS_ROOT}}/takeout/takeout-part-01.zip "<signed-url>"
   #   -C -  ==> resume a partial file instead of restarting (§9)
   ```
6. `./gphotos-archive.sh backfill` extracts each part into its own `takeout-NN/`.
7. **Keep the `.zip` parts** until `verify` passes.

## Incremental (Stage 2) — gphotos-sync OAuth (one time)

1. Google Cloud console → new project → enable **Photos Library API**.
2. OAuth consent screen: **External**, add test user {{GOOGLE_ACCOUNT}}.
3. Credentials → **OAuth client ID → Desktop app** → download `client_secret.json`.
4. Place it at the config dir printed by `status` (default `~/.config/gphotos-sync/`).
5. `./gphotos-archive.sh auth` → authorize in browser → paste redirect URL back.
6. `./gphotos-archive.sh sync` a second time pulls anything Takeout missed.

The weekly cron (`0 3 * * 0` by default) then keeps it current.

## Verification (§8)

- **Counts:** Takeout media count ≈ Google Photos library count (spot-check per album).
- **Integrity:** open 20 random items — EXIF intact, videos play.
- **Idempotency:** a second `sync` reports 0 new / 0 failed.
- **Incremental:** add one photo in Google Photos → next weekly sync pulls it.

## Gotchas (§9)

- **Never delete from Google Photos.** This is a mirror, not a migration.
- **Token expiry:** while the OAuth consent screen is in *Testing*, refresh
  tokens die after 7 days. Publish it (*Testing → In production*) or re-auth
  monthly. `sync` warns when the token is ≥6 days old.
- **Live Photos** export as `.jpg` + `.mp4` (or `.mov`) pairs sharing a
  basename. Keep the pairs together — **never** run a cleanup that strips the
  video sidecars.
- **Shared albums** come only from Takeout; do not rely on gphotos-sync alone.
