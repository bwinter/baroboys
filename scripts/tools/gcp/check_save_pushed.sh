#!/usr/bin/env bash
# Before a game VM is destroyed, check that the save from its last session
# reached origin. shutdown.sh powers the VM off even when the save push fails
# (the commit stays on the VM's disk), and destroying the VM deletes that disk.
#
# Usage: check_save_pushed.sh <Game>       (SKIP_SAVE_CHECK=1 bypasses it)
# Exit:  0 = safe to destroy, or nothing to check
#        1 = the last session's save may exist only on the VM
set -euo pipefail

GAME="${1:?Usage: $0 <Game>}"
PROJECT="${PROJECT:-$(gcloud config get-value project 2>/dev/null)}"
ZONE="${ZONE:-us-west1-b}"
MACHINE_NAME="${MACHINE_NAME:-$(echo "$GAME" | tr '[:upper:]' '[:lower:]')}"
REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/../../.." && pwd)"
BYPASS="To destroy anyway: SKIP_SAVE_CHECK=1 make terraform-destroy-$GAME"

if [[ "${SKIP_SAVE_CHECK:-0}" == "1" ]]; then
  echo "⚠️  SKIP_SAVE_CHECK=1: not checking whether ${GAME}'s last save reached origin."
  exit 0
fi

vm_info="$(gcloud compute instances describe "$MACHINE_NAME" \
  --zone="$ZONE" --project="$PROJECT" \
  --format='value(status,lastStartTimestamp)' 2>/dev/null || true)"
if [[ -z "$vm_info" ]]; then
  echo "ℹ️  No VM named $MACHINE_NAME: no save to check."
  exit 0
fi
read -r vm_status last_start <<< "$vm_info"

if [[ "$vm_status" == "RUNNING" ]]; then
  {
    echo "❌ $MACHINE_NAME is RUNNING. Destroying it now would cut its save short."
    echo "   Shut it down first so the save is pushed: make game-shutdown-$GAME"
    echo "   $BYPASS"
  } >&2
  exit 1
fi

if [[ -z "${last_start:-}" ]]; then
  echo "ℹ️  $MACHINE_NAME has never been started: no save to check."
  exit 0
fi

git -C "$REPO_ROOT" fetch --quiet origin main
last_save="$(git -C "$REPO_ROOT" log -1 --format=%cI \
  --grep='^Auto-save before shutdown' origin/main -- "$GAME")"

if [[ -n "$last_save" ]] && python3 -c '
import sys
from datetime import datetime

start, save = (datetime.fromisoformat(value.replace("Z", "+00:00")) for value in sys.argv[1:3])
sys.exit(0 if save >= start else 1)
' "$last_start" "$last_save"; then
  echo "✅ origin has ${GAME}'s save from $last_save, after the VM last started ($last_start)."
  exit 0
fi

{
  echo "❌ No auto-save commit for $GAME on origin since the VM last started ($last_start)."
  echo "   Latest on origin: ${last_save:-none}. The last session's save may exist only on the VM's disk."
  echo "   (If nobody played in that session there was nothing to save, and this is a false alarm.)"
  echo "   To check: make game-start-$GAME, read game_shutdown.log in the admin panel, shut down again."
  echo "   $BYPASS"
} >&2
exit 1
