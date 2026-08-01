#!/usr/bin/env bash
#
# gphotos-archive.sh — one-way archive of Google Photos onto Hal's NAS.
#
#   Stage 1 (one-time)  Google Takeout export  -> $NAS_ROOT/takeout/
#   Stage 2 (weekly)    gphotos-sync            -> $NAS_ROOT/library/
#
# Google Photos stays primary. This tool never deletes from Google and never
# mutates the Photos library — Takeout is a manual read-only export and
# gphotos-sync runs pull-only.
#
# Usage:
#   ./gphotos-archive.sh preflight     Verify host/NAS/space (§5.0). Safe, read-only.
#   ./gphotos-archive.sh setup         Install gphotos-sync, create layout, schedule cron (§5.2).
#   ./gphotos-archive.sh auth          Run the one-time interactive OAuth first sync (§5.2.4).
#   ./gphotos-archive.sh backfill      Inspect/extract Takeout archives in takeout/ (§5.1).
#   ./gphotos-archive.sh sync          Run one incremental sync (what cron calls).
#   ./gphotos-archive.sh verify        Counts + idempotency checks (§8).
#   ./gphotos-archive.sh report        Emit a build report from live counts (§7).
#   ./gphotos-archive.sh status        Quick health snapshot.
#
# Config: edit config.env (see config.env.example). Every value can be
# overridden inline, e.g. `NAS_ROOT=/srv/photos ./gphotos-archive.sh preflight`.

set -euo pipefail

SELF_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=lib/common.sh
source "$SELF_DIR/lib/common.sh"

# ---------------------------------------------------------------------------
# gphotos-sync invocation (venv or docker) — always pull-only.
# ---------------------------------------------------------------------------
gphotos_sync() {
  # Args are passed straight through to gphotos-sync. The library root is the
  # first positional. We never pass any delete/remove flag.
  case "${GPHOTOS_MODE:-venv}" in
    venv)
      "$GPHOTOS_VENV/bin/gphotos-sync" "$@"
      ;;
    docker)
      docker run --rm \
        -v "$NAS_ROOT/library:/storage" \
        -v "$GPHOTOS_CONFIG_DIR:/config" \
        "$GPHOTOS_DOCKER_IMAGE" \
        /storage --db-path /config "$@"
      ;;
    *)
      die "Unknown GPHOTOS_MODE='$GPHOTOS_MODE' (expected venv or docker)"
      ;;
  esac
}

# ---------------------------------------------------------------------------
# preflight — §5.0
# ---------------------------------------------------------------------------
cmd_preflight() {
  load_config
  local fail=0

  info "=== Preflight for $GOOGLE_ACCOUNT -> $NAS_ROOT ==="

  # Host facts (re-verify Altair's recon).
  if have hostnamectl; then
    info "Host: $(hostnamectl --static 2>/dev/null || hostname) / $(. /etc/os-release 2>/dev/null; echo "${PRETTY_NAME:-unknown OS}")"
  else
    warn "hostnamectl not found; skipping OS identification."
  fi

  # Tailscale reachability (expected 100.81.156.38).
  if have tailscale; then
    if tailscale status >/dev/null 2>&1; then
      info "Tailscale: up ($(tailscale ip -4 2>/dev/null | head -n1 || echo '?'))."
    else
      warn "Tailscale installed but 'tailscale status' failed (not logged in?)."
    fi
  else
    warn "tailscale not found — remote reachability unverified (LAN-only?)."
  fi

  # NAS mount.
  if is_mountpoint "$NAS_MOUNT"; then
    info "NAS mount OK: $NAS_MOUNT is a mountpoint."
  else
    err "NAS_MOUNT '$NAS_MOUNT' is NOT a mountpoint. Mount the NAS before continuing."
    err "  Identify it with:  lsblk ; df -h ; cat /etc/fstab"
    err "  Then mount (NFS/SMB per vendor), e.g.:"
    err "    sudo mount -t nfs <nas>:/export/photos $NAS_MOUNT"
    fail=1
  fi

  # Free space vs library size headroom.
  if is_mountpoint "$NAS_MOUNT"; then
    local free_bytes
    free_bytes="$(df -PB1 "$NAS_MOUNT" | awk 'NR==2{print $4}')"
    info "Free space on $NAS_MOUNT: $(human_bytes "$free_bytes")."
    if [[ -n "${LIBRARY_SIZE:-}" ]]; then
      local need_bytes; need_bytes="$(to_bytes "$LIBRARY_SIZE")"
      local want=$(( need_bytes * ${MIN_HEADROOM_FACTOR:-2} ))
      info "Reported library size: $LIBRARY_SIZE  ->  need >= $(human_bytes "$want") (${MIN_HEADROOM_FACTOR}x)."
      if (( free_bytes < want )); then
        err "Insufficient headroom: have $(human_bytes "$free_bytes"), need $(human_bytes "$want")."
        fail=1
      else
        info "Headroom OK."
      fi
    else
      warn "LIBRARY_SIZE not set — cannot check ${MIN_HEADROOM_FACTOR}x headroom."
      warn "  Look it up at one.google.com (storage) or Photos > Settings, then re-run:"
      warn "    LIBRARY_SIZE=350G ./gphotos-archive.sh preflight"
    fi
  fi

  # Tooling for setup.
  have "${PYTHON_BIN:-python3}" || { warn "${PYTHON_BIN:-python3} not found (needed for venv mode)."; }
  [[ "${GPHOTOS_MODE:-venv}" == docker ]] && { have docker || { err "docker not found but GPHOTOS_MODE=docker."; fail=1; }; }

  if (( fail )); then
    die "Preflight FAILED — resolve the errors above before running setup."
  fi
  info "Preflight PASSED."
}

# ---------------------------------------------------------------------------
# setup — §5.2 (install gphotos-sync, create layout, schedule cron)
# ---------------------------------------------------------------------------
cmd_setup() {
  load_config
  ensure_layout
  mkdir -p "$GPHOTOS_CONFIG_DIR"

  case "${GPHOTOS_MODE:-venv}" in
    venv)
      if [[ ! -x "$GPHOTOS_VENV/bin/gphotos-sync" ]]; then
        info "Creating venv at $GPHOTOS_VENV and installing gphotos-sync..."
        "${PYTHON_BIN:-python3}" -m venv "$GPHOTOS_VENV"
        "$GPHOTOS_VENV/bin/pip" install --upgrade pip >/dev/null
        "$GPHOTOS_VENV/bin/pip" install gphotos-sync
      else
        info "gphotos-sync already installed in venv; upgrading."
        "$GPHOTOS_VENV/bin/pip" install --upgrade gphotos-sync >/dev/null
      fi
      info "gphotos-sync: $("$GPHOTOS_VENV/bin/gphotos-sync" --version 2>/dev/null || echo '(installed)')"
      ;;
    docker)
      info "Pulling $GPHOTOS_DOCKER_IMAGE ..."
      docker pull "$GPHOTOS_DOCKER_IMAGE"
      ;;
  esac

  # client_secret.json is required before auth. Warn, don't fail — setup is
  # allowed to run before the OAuth client is created.
  if [[ ! -f "$GPHOTOS_CONFIG_DIR/client_secret.json" ]]; then
    warn "No client_secret.json in $GPHOTOS_CONFIG_DIR."
    warn "  Create an OAuth client (Desktop app) for the Photos Library API and save it there:"
    warn "    Google Cloud console -> new project -> enable 'Photos Library API'"
    warn "    OAuth consent screen (External, test user = $GOOGLE_ACCOUNT)"
    warn "    Credentials -> OAuth client ID -> Desktop app -> download as client_secret.json"
    warn "  Then run:  ./gphotos-archive.sh auth"
  fi

  install_cron
  install_runbook
  info "Setup complete. Next: place client_secret.json, then './gphotos-archive.sh auth'."
}

install_cron() {
  local line="$CRON_SCHEDULE $SELF_DIR/gphotos-archive.sh sync >> $LOG_FILE 2>&1"
  local tag="# gphotos-nas-archive (managed)"
  local current
  current="$(crontab -l 2>/dev/null || true)"
  # Replace any previously-managed line; keep everything else.
  local filtered
  filtered="$(printf '%s\n' "$current" | grep -vF "$tag" | grep -vF "gphotos-archive.sh sync" || true)"
  {
    [[ -n "$filtered" ]] && printf '%s\n' "$filtered"
    printf '%s\n%s\n' "$tag" "$line"
  } | crontab -
  info "Cron scheduled: '$CRON_SCHEDULE' -> sync (log: $LOG_FILE)."
}

install_runbook() {
  local dest="$NAS_ROOT/README.md"
  if [[ -f "$SELF_DIR/runbook.md" ]]; then
    # Stamp the account and dates into a copy on the NAS.
    sed -e "s#{{GOOGLE_ACCOUNT}}#$GOOGLE_ACCOUNT#g" \
        -e "s#{{NAS_ROOT}}#$NAS_ROOT#g" \
        -e "s#{{GENERATED}}#$(_ts)#g" \
        "$SELF_DIR/runbook.md" > "$dest"
    info "Runbook written to $dest."
  fi
}

# ---------------------------------------------------------------------------
# auth — §5.2.4 one-time interactive OAuth
# ---------------------------------------------------------------------------
cmd_auth() {
  load_config
  [[ -f "$GPHOTOS_CONFIG_DIR/client_secret.json" ]] \
    || die "Missing $GPHOTOS_CONFIG_DIR/client_secret.json — create the OAuth Desktop client first (see setup output)."
  info "Starting interactive first sync. A browser/URL prompt will appear."
  info "Authorize as $GOOGLE_ACCOUNT, then paste the redirect URL back here."
  # First run pulls the 'Metadata Json' album too so sidecar JSON lands locally.
  gphotos_sync "$NAS_ROOT/library" \
    --db-path "$GPHOTOS_CONFIG_DIR" \
    --album "Metadata Json" || true
  info "If auth succeeded, the token now lives under $GPHOTOS_CONFIG_DIR."
  info "Run './gphotos-archive.sh sync' once more to pull anything Takeout missed."
}

# ---------------------------------------------------------------------------
# backfill — §5.1 helper (inspect + extract Takeout archives)
# ---------------------------------------------------------------------------
cmd_backfill() {
  load_config
  local tdir="$NAS_ROOT/takeout"
  mkdir -p "$tdir"
  info "Takeout dir: $tdir"

  shopt -s nullglob
  local zips=("$tdir"/*.zip "$tdir"/*.tgz "$tdir"/*.tar.gz)
  shopt -u nullglob
  if (( ${#zips[@]} == 0 )); then
    warn "No archive parts found in $tdir."
    warn "Download the Takeout parts (Google Photos, Original quality, 50GB parts)"
    warn "into $tdir with a RESUMABLE downloader (see runbook), then re-run backfill."
    return 0
  fi

  local i=0 z base target
  for z in "${zips[@]}"; do
    i=$((i+1))
    base="$(basename "$z")"
    target="$(printf '%s/takeout-%02d' "$tdir" "$i")"
    if [[ -d "$target" && -n "$(ls -A "$target" 2>/dev/null)" ]]; then
      info "[$base] already extracted -> $target (skip)."
      continue
    fi
    mkdir -p "$target"
    info "[$base] extracting -> $target ..."
    case "$z" in
      *.zip)            unzip -q -o "$z" -d "$target" ;;
      *.tgz|*.tar.gz)   tar -xzf "$z" -C "$target" ;;
    esac
  done
  info "Extraction pass done. KEEP the .zip parts until 'verify' passes (§5.1.6)."
  local n
  n="$(find "$tdir" -type f \( -iname '*.jpg' -o -iname '*.jpeg' -o -iname '*.png' -o -iname '*.heic' \
        -o -iname '*.gif' -o -iname '*.webp' -o -iname '*.mp4' -o -iname '*.mov' -o -iname '*.m4v' \
        -o -iname '*.avi' -o -iname '*.3gp' \) | wc -l)"
  info "Extracted media files so far: $n"
}

# ---------------------------------------------------------------------------
# sync — one incremental run (cron target). Locked + logged. Pull-only.
# ---------------------------------------------------------------------------
cmd_sync() {
  load_config
  is_mountpoint "$NAS_MOUNT" || die "NAS_MOUNT '$NAS_MOUNT' not mounted — refusing to sync (would fill OS disk)."

  local lock="$GPHOTOS_CONFIG_DIR/.sync.lock"
  mkdir -p "$GPHOTOS_CONFIG_DIR"
  exec 9>"$lock"
  if ! flock -n 9; then
    warn "Another sync holds the lock ($lock); exiting."
    return 0
  fi

  _token_age_warning
  info "Sync start -> $NAS_ROOT/library"
  if gphotos_sync "$NAS_ROOT/library" --db-path "$GPHOTOS_CONFIG_DIR"; then
    info "Sync OK."
  else
    local rc=$?
    err "Sync FAILED (exit $rc). Check auth/token and $LOG_FILE."
    return "$rc"
  fi
}

# Warn if the OAuth token file is older than 6 days — test-consent refresh
# tokens expire after 7 days (§9). Publish the consent app or re-auth.
_token_age_warning() {
  local tok
  tok="$(find "$GPHOTOS_CONFIG_DIR" -maxdepth 1 -name '*.token' -o -name 'token*' 2>/dev/null | head -n1 || true)"
  [[ -z "$tok" ]] && return 0
  local age_days
  age_days=$(( ( $(date +%s) - $(stat -c %Y "$tok" 2>/dev/null || echo 0) ) / 86400 ))
  if (( age_days >= 6 )); then
    warn "OAuth token is ${age_days}d old. Test-consent tokens expire at 7d."
    warn "  Publish the OAuth consent screen (Testing -> In production) or re-run 'auth'."
  fi
}

# ---------------------------------------------------------------------------
# verify — §8
# ---------------------------------------------------------------------------
_count_media() {
  # Count media files under a dir, ignoring the metadata JSON sidecars.
  # Guard a missing dir explicitly: under `pipefail` a failing find would
  # otherwise sink the whole pipeline (and, under set -e, abort the caller).
  [[ -d "$1" ]] || { printf '0'; return 0; }
  find "$1" -type f \( \
      -iname '*.jpg'  -o -iname '*.jpeg' -o -iname '*.png'  -o -iname '*.heic' \
   -o -iname '*.gif'  -o -iname '*.webp' -o -iname '*.tif'  -o -iname '*.tiff' \
   -o -iname '*.dng'  -o -iname '*.raw'  -o -iname '*.mp4'  -o -iname '*.mov'  \
   -o -iname '*.m4v'  -o -iname '*.avi'  -o -iname '*.3gp'  -o -iname '*.mkv'  \
   -o -iname '*.webm' \) 2>/dev/null | wc -l
}

cmd_verify() {
  load_config
  local tdir="$NAS_ROOT/takeout" ldir="$NAS_ROOT/library"
  local t_media l_media t_json
  t_media="$(_count_media "$tdir")"
  l_media="$(_count_media "$ldir")"
  t_json="$(find "$tdir" -type f -iname '*.json' 2>/dev/null | wc -l)"

  info "=== Verification (§8) ==="
  info "Takeout media files : $t_media"
  info "Takeout JSON sidecars: $t_json"
  info "Library media files : $l_media"
  info "Compare against your Google Photos library count (Photos > Settings)."
  info "  Expect: takeout media ~= Google count (Live Photos add .jpg + .mp4 pairs)."

  # Idempotency: a second sync should report 0 new / 0 failed.
  if [[ "${SKIP_IDEMPOTENCY:-0}" != 1 ]] && [[ -x "$GPHOTOS_VENV/bin/gphotos-sync" || "${GPHOTOS_MODE:-venv}" == docker ]]; then
    info "Idempotency check: running a second sync (should download nothing new)..."
    if gphotos_sync "$NAS_ROOT/library" --db-path "$GPHOTOS_CONFIG_DIR" 2>&1 | tee /tmp/gphotos_verify.$$ | tail -n 20; then
      if grep -Eiq 'downloaded 0|0 .*downloaded|no new' /tmp/gphotos_verify.$$; then
        info "Idempotency PASS (no new downloads)."
      else
        warn "Idempotency inconclusive — inspect the sync output above."
      fi
    fi
    rm -f /tmp/gphotos_verify.$$
  fi

  # Sidecar pairing sanity for Live Photos (§9): every .mov/.mp4 that shares a
  # basename with a .jpg is a Live Photo pair — just report, never strip.
  local pairs dirs=()
  [[ -d "$ldir" ]] && dirs+=("$ldir")
  [[ -d "$tdir" ]] && dirs+=("$tdir")
  pairs="$( ((${#dirs[@]})) && find "${dirs[@]}" -type f -iname '*.mp4' 2>/dev/null | wc -l || echo 0 )"
  info "Video files present (incl. Live Photo sidecars): $pairs — do NOT run any cleanup that strips these."
  info "Manual checks remaining: open 20 random items, confirm EXIF intact + videos play."
}

# ---------------------------------------------------------------------------
# report — §7 build report from live counts
# ---------------------------------------------------------------------------
cmd_report() {
  load_config
  local tdir="$NAS_ROOT/takeout" ldir="$NAS_ROOT/library"
  local t_media l_media used free
  t_media="$(_count_media "$tdir" 2>/dev/null || echo 0)"
  l_media="$(_count_media "$ldir" 2>/dev/null || echo 0)"
  used="$(du -sh "$NAS_ROOT" 2>/dev/null | awk '{print $1}')"
  free="$(df -Ph "$NAS_MOUNT" 2>/dev/null | awk 'NR==2{print $4}')"
  cat <<EOF
# Build Report — Google Photos -> Hal NAS Archive

Generated: $(_ts)
Account:   $GOOGLE_ACCOUNT
Host:      $(hostname)
NAS root:  $NAS_ROOT

## Counts
- Takeout media files (Stage 1): $t_media
- Library media files (Stage 2): $l_media
- Archive size on disk:          ${used:-n/a}
- NAS free remaining:            ${free:-n/a}

## Schedule
- Cron: $CRON_SCHEDULE -> $SELF_DIR/gphotos-archive.sh sync
- Log:  $LOG_FILE

## Verification
Run './gphotos-archive.sh verify' and paste its output here.
Confirm: counts match Google, 20 random items open, videos play,
second sync reports 0 new / 0 failed.
EOF
}

cmd_status() {
  load_config
  is_mountpoint "$NAS_MOUNT" && echo "NAS mount : OK ($NAS_MOUNT)" || echo "NAS mount : NOT MOUNTED ($NAS_MOUNT)"
  [[ -x "$GPHOTOS_VENV/bin/gphotos-sync" ]] && echo "gphotos   : installed (venv)" \
    || { [[ "${GPHOTOS_MODE:-venv}" == docker ]] && echo "gphotos   : docker mode" || echo "gphotos   : NOT installed"; }
  [[ -f "$GPHOTOS_CONFIG_DIR/client_secret.json" ]] && echo "oauth     : client_secret.json present" || echo "oauth     : client_secret.json MISSING"
  crontab -l 2>/dev/null | grep -q 'gphotos-archive.sh sync' && echo "cron      : scheduled" || echo "cron      : NOT scheduled"
  [[ -f "$LOG_FILE" ]] && echo "last log  : $(tail -n1 "$LOG_FILE" 2>/dev/null)" || echo "last log  : (none)"
}

usage() {
  sed -n '3,23p' "${BASH_SOURCE[0]}" | sed 's/^# \{0,1\}//'
}

main() {
  local cmd="${1:-help}"; shift || true
  case "$cmd" in
    preflight) cmd_preflight "$@" ;;
    setup)     cmd_setup "$@" ;;
    auth)      cmd_auth "$@" ;;
    backfill)  cmd_backfill "$@" ;;
    sync)      cmd_sync "$@" ;;
    verify)    cmd_verify "$@" ;;
    report)    cmd_report "$@" ;;
    status)    cmd_status "$@" ;;
    help|-h|--help) usage ;;
    *) err "Unknown command: $cmd"; usage; exit 2 ;;
  esac
}

main "$@"
