---
name: gphotos-nas-archive
description: Operate the one-way Google Photos → Hal NAS archive. Use when asked to run, check, or troubleshoot the photo backup on Hal — the weekly incremental sync, the Takeout backfill, verification counts, or the OAuth token. Never use to delete anything from Google Photos.
---

# gphotos-nas-archive skill

A one-way mirror of Google Photos ({{account}}) onto Hal's NAS. Google Photos
is **primary and read-only** here — this only ever copies *from* Google *to*
the NAS. Two stages: a one-time Takeout backfill and a weekly `gphotos-sync`
incremental.

## When to use

- "Did the photo backup run / is it current?" → `gphotos-archive.sh status` then `verify`.
- "A new photo isn't on the NAS yet" → `gphotos-archive.sh sync`.
- "Sync is failing / auth error" → check token age; the consent app may need
  publishing (test tokens expire at 7 days).
- Setting up on a fresh host → `preflight` → `setup` → `auth` → `backfill`.

## When NOT to use

- Anything that removes, trims, or "cleans up" items from Google Photos — this
  is a mirror, not a migration. Refuse.
- Stripping Live Photo `.mp4`/`.mov` sidecars next to their `.jpg`.

## Commands

Run from the tooling dir on Hal (default `~/gphotos-nas-archive` or wherever it
was rsynced):

```bash
./gphotos-archive.sh status     # is it mounted / installed / scheduled / last log line
./gphotos-archive.sh sync       # one incremental pull (also the cron target)
./gphotos-archive.sh verify     # counts + idempotency (§8)
./gphotos-archive.sh report     # build report from live counts
```

## Key facts to remember

- Config is `config.env`; NAS root default `/mnt/nas/photos`.
- The weekly cron is `0 3 * * 0` → `sync`, logging to `/var/log/gphotos-sync.log`.
- Shared albums only come from the Takeout backfill, never from gphotos-sync.
- If the token is ≥6 days old, `sync` prints a warning — publish the OAuth
  consent screen or re-auth.
