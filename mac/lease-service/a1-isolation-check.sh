#!/usr/bin/env bash
# Experiment A1 isolation check:
# Run this from the agents' macOS login (NOT the dedicated `revue-device` pairing user)
# while the lease is CLOSED. If `devicectl` can reach or launch on the paired iPad,
# macOS does not isolate pairings across local users -> agents get no login on the MacBook
# and the lease service runs their builds instead (SPEC.md §3 / architecture.md §10 A1).
set -euo pipefail

TARGET_UDID="${1:-}"
if [[ -z "$TARGET_UDID" ]]; then
  echo "usage: $0 <IPAD_UDID>" >&2
  exit 2
fi

echo "[A1-isolation] running as user: $(whoami)"
echo "[A1-isolation] probing paired iPad $TARGET_UDID with lease CLOSED..."

if xcrun devicectl device info details --device "$TARGET_UDID" >/tmp/a1-probe.out 2>/tmp/a1-probe.err; then
  echo "FAIL (ISOLATION BREACH): user $(whoami) reached paired iPad $TARGET_UDID outside a lease!"
  echo "Action per A1: do not grant agents a local macOS login; route all builds through the lease service."
  exit 1
else
  echo "PASS: user $(whoami) could NOT access paired iPad $TARGET_UDID outside the lease."
  head -n 5 /tmp/a1-probe.err || true
  exit 0
fi
