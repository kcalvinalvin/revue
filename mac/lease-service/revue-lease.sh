#!/usr/bin/env bash
# MacBook physical-iPad testing lease gate (SPEC.md §3).
# Run under the dedicated macOS pairing user (e.g. `revue-device`) that holds the iPad pairing.
# Agents may only invoke `exec` while an active, non-expired lease exists.
set -euo pipefail

LEASE_DIR="${REVUE_LEASE_DIR:-$HOME/.revue-lease}"
LEASE_FILE="$LEASE_DIR/active-lease"
mkdir -p "$LEASE_DIR"
chmod 700 "$LEASE_DIR"

cmd="${1:-status}"
shift || true

now_epoch() { date +%s; }

is_lease_active() {
  [[ -f "$LEASE_FILE" ]] || return 1
  local exp
  exp="$(cat "$LEASE_FILE" 2>/dev/null || echo 0)"
  [[ "$exp" =~ ^[0-9]+$ ]] || return 1
  (( $(now_epoch) < exp ))
}

case "$cmd" in
  open)
    mins="${1:-30}"
    if ! [[ "$mins" =~ ^[0-9]+$ ]] || (( mins < 1 || mins > 240 )); then
      echo "usage: $0 open [minutes 1..240]" >&2
      exit 2
    fi
    exp=$(( $(now_epoch) + mins * 60 ))
    printf '%s\n' "$exp" > "$LEASE_FILE"
    chmod 600 "$LEASE_FILE"
    echo "lease OPEN for ${mins}m (expires epoch $exp)"
    ;;
  close)
    rm -f "$LEASE_FILE"
    echo "lease CLOSED"
    ;;
  status)
    if is_lease_active; then
      exp="$(cat "$LEASE_FILE")"
      rem=$(( exp - $(now_epoch) ))
      echo "lease ACTIVE (${rem}s remaining)"
    else
      rm -f "$LEASE_FILE"
      echo "lease CLOSED"
      exit 1
    fi
    ;;
  exec)
    if ! is_lease_active; then
      rm -f "$LEASE_FILE"
      echo "REFUSED: iPad device lease is CLOSED. Ask the developer to run: revue-lease.sh open <minutes>" >&2
      exit 1
    fi
    if [[ "${1:-}" == "--" ]]; then shift; fi
    if [[ $# -eq 0 ]]; then
      echo "usage: $0 exec -- <command...>" >&2
      exit 2
    fi
    exec "$@"
    ;;
  *)
    echo "usage: $0 {open [mins] | close | status | exec -- <cmd...>}" >&2
    exit 2
    ;;
esac
