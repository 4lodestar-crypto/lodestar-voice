#!/usr/bin/env bash
# Shared helpers for the gphotos-nas-archive tooling. Sourced by
# gphotos-archive.sh — not meant to be executed directly.
#
# Safety posture: this whole package is a one-way MIRROR of Google Photos
# onto the NAS. It never deletes from Google and never issues a Photos API
# mutation. gphotos-sync is invoked in its default pull-only mode.

set -euo pipefail

# ---------------------------------------------------------------------------
# Paths / config
# ---------------------------------------------------------------------------

# Directory containing gphotos-archive.sh (this lib lives in ./lib under it).
PKG_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"

log()   { printf '%s %s\n' "$(_ts)" "$*" >&2; }
info()  { log "INFO  $*"; }
warn()  { log "WARN  $*"; }
err()   { log "ERROR $*"; }
die()   { err "$*"; exit 1; }

# Timestamps come from `date` at call time. Scripts run on Hal, not in the
# resume-sensitive workflow sandbox, so `date` is fine here.
_ts() { date -u '+%Y-%m-%dT%H:%M:%SZ'; }

# Load config.env if present, else config.env.example, without clobbering
# values already exported in the environment.
load_config() {
  local cfg="${GPHOTOS_CONFIG_FILE:-$PKG_DIR/config.env}"
  if [[ ! -f "$cfg" ]]; then
    cfg="$PKG_DIR/config.env.example"
    warn "config.env not found; falling back to config.env.example defaults."
    warn "Copy it to config.env and edit before a real run: cp config.env.example config.env"
  fi
  # shellcheck disable=SC1090
  # Only set variables that are not already present in the environment, so an
  # inline override (FOO=bar ./gphotos-archive.sh ...) always wins.
  local key val line
  while IFS= read -r line || [[ -n "$line" ]]; do
    [[ "$line" =~ ^[[:space:]]*# ]] && continue
    [[ "$line" =~ ^[[:space:]]*$ ]] && continue
    key="${line%%=*}"; key="${key//[[:space:]]/}"
    [[ "$key" =~ ^[A-Za-z_][A-Za-z0-9_]*$ ]] || continue
    if [[ -z "${!key+x}" ]]; then
      # Strip surrounding quotes from the value, then eval-expand ${HOME} etc.
      # Done in a subshell with `set +u` so an unset var (e.g. ${USER} under a
      # bare cron/systemd environment) expands to empty instead of aborting.
      val="${line#*=}"
      val="$(set +u; eval "printf '%s' ${val}")"
      export "$key=$val"
    fi
  done < "$cfg"
  : "${NAS_ROOT:?NAS_ROOT must be set}"
  : "${NAS_MOUNT:?NAS_MOUNT must be set}"
}

# ---------------------------------------------------------------------------
# Small utilities
# ---------------------------------------------------------------------------

have() { command -v "$1" >/dev/null 2>&1; }

# Convert a human size like "1.4T" / "820G" / "500000000000" to bytes.
to_bytes() {
  local s="${1:-0}" num unit
  s="${s//,/}"
  if [[ "$s" =~ ^([0-9]+(\.[0-9]+)?)[[:space:]]*([KkMmGgTtPp]?)[Bb]?$ ]]; then
    num="${BASH_REMATCH[1]}"; unit="${BASH_REMATCH[3]}"
  else
    printf '0'; return
  fi
  local mult=1
  case "${unit^^}" in
    K) mult=1024 ;;
    M) mult=$((1024**2)) ;;
    G) mult=$((1024**3)) ;;
    T) mult=$((1024**4)) ;;
    P) mult=$((1024**5)) ;;
  esac
  # bash has no float math; use awk for the multiply.
  awk -v n="$num" -v m="$mult" 'BEGIN{printf "%.0f", n*m}'
}

human_bytes() {
  awk -v b="${1:-0}" 'BEGIN{
    split("B KiB MiB GiB TiB PiB", u, " ");
    i=1; while (b>=1024 && i<6){b/=1024; i++}
    printf (i==1 ? "%d %s" : "%.1f %s"), b, u[i]
  }'
}

is_mountpoint() { mountpoint -q "$1" 2>/dev/null; }

# Storage layout — §6. Idempotent.
ensure_layout() {
  local root="$NAS_ROOT"
  mkdir -p \
    "$root/takeout" \
    "$root/library/albums" \
    "$root/library/media"
  info "Layout ready under $root (takeout/, library/albums/, library/media/)."
}
