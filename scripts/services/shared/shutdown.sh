#!/usr/bin/env bash
set -euxo pipefail

# shellcheck source=scripts/services/shared/env-vars.sh
source "$(dirname "${BASH_SOURCE[0]}")/env-vars.sh"
# shellcheck source=scripts/services/$GAME_NAME/env-vars.sh
# shellcheck disable=SC1091  # $GAME_NAME is runtime-resolved; shellcheck can't follow
source "$(dirname "${BASH_SOURCE[0]}")/../$GAME_NAME/env-vars.sh"

# process_name comes from the manifest (written by shared/refresh.sh from the
# per-game tfvars.json). Manifest is guaranteed present before shutdown runs:
# game-refresh writes it on every boot, before game-startup, before any
# poweroff path that would invoke this script.
PROCESS_NAME=$(jq -r .process_name /etc/baroboys/manifest.json)

# Preconditions — fail fast before any side effects
: "${PROCESS_NAME:?process_name missing from /etc/baroboys/manifest.json}"
: "${GAME_DIR:?GAME_DIR not set — check shared env-vars.sh}"

# `ps -C`/`pkill` match the kernel's 15-character comm name, which truncates
# Valheim's `valheim_server.x86_64`. Match the full command line instead, but
# escape the configured name so punctuation is treated literally as a string.
PROCESS_PATTERN=$(printf '%s' "$PROCESS_NAME" | sed 's/[][\\.^$*+?(){}|]/\\&/g')

process_pids() {
  pgrep -f -- "$PROCESS_PATTERN" 2>/dev/null || true
}

# === Graceful shutdown ===
# RCON-capable games warn players and let the engine save before killing.
# Others get a direct signal.
# The RCON password is expanded both by this test and on the mcrcon command
# line, so neither is traced (game_shutdown.log is served by the admin panel).
xtrace_off
use_rcon=false
if [[ -n "${RCON_PORT:-}" && -n "${RCON_PASSWORD:-}" ]]; then
  use_rcon=true
  mcrcon -H 127.0.0.1 -P "$RCON_PORT" -p "$RCON_PASSWORD" \
    "shutdown ${SHUTDOWN_DELAY_MINUTES:-1} \"Server will shut down in ~{t}m! Get to a safe place.\"" \
    || echo "⚠️ mcrcon failed to send shutdown command"
fi
xtrace_restore

if [[ "$use_rcon" == "true" ]]; then
  echo "⏳ Waiting ${SHUTDOWN_DELAY_MINUTES:-1} minutes for graceful shutdown..."
  sleep "$(( ${SHUTDOWN_DELAY_MINUTES:-1} * 60 + 30 ))"
else
  mapfile -t pids < <(process_pids)
  if ((${#pids[@]})); then
    kill "${pids[@]}"
  else
    echo "$PROCESS_NAME not running, nothing to kill"
  fi
fi

# === Wait for process exit ===
echo "🔃 Monitoring $PROCESS_NAME status..."
# The child shell intentionally expands PROCESS_PATTERN from its environment.
# shellcheck disable=SC2016
if ! PROCESS_PATTERN="$PROCESS_PATTERN" timeout 300 bash -c \
  'while pgrep -f -- "$PROCESS_PATTERN" >/dev/null 2>&1; do sleep 1; done'; then
  echo "⚠️ $PROCESS_NAME did not exit in time."
else
  echo "✅ $PROCESS_NAME exited cleanly."
fi

# Create a durable bucket snapshot after the game has stopped. systemd keeps
# periodic and shutdown invocations of the same oneshot service serialized.
if [[ "${SAVE_BUCKET_BACKUP_ENABLED:-0}" == "1" ]] && \
   systemctl cat save-backup.service >/dev/null 2>&1; then
  echo "☁️ Waiting for save-backup.service..."
  sudo systemctl start --wait save-backup.service \
    || echo "⚠️ Save-backup service failed; continuing shutdown"
elif [[ "${SAVE_BUCKET_BACKUP_ENABLED:-0}" != "1" ]]; then
  echo "ℹ️ Save bucket backup disabled by SAVE_BUCKET_BACKUP_ENABLED"
else
  echo "ℹ️ save-backup.service is not installed; skipping bucket snapshot"
fi

cd "$GAME_DIR"

# === Stage saves for commit ===
# Git tracks the game's raw save files. Do not create compression artifacts in
# the live save directory: game formats differ, and per-file gzip can leave a
# mixture of game files and tool-generated files that the game may inspect.
if [[ -n "${SAVE_FILE_PATH:-}" && -d "$SAVE_FILE_PATH" ]]; then
  # Exclude leftover tool-generated gzip files from older deployments. Do not
  # delete them automatically: recovery may still need them inspected first.
  if [[ -n "$(find "$SAVE_FILE_PATH" -type f -name '*.gz' -print -quit)" ]]; then
    echo "⚠️ Ignoring leftover .gz files under $SAVE_FILE_PATH"
  fi
  SAVE_STAGE_PATH="$SAVE_FILE_PATH"
  if [[ "$SAVE_FILE_PATH" == "$GAME_DIR/"* ]]; then
    SAVE_STAGE_PATH="${SAVE_FILE_PATH#"$GAME_DIR/"}"
  fi
  echo "📦 Staging raw save path: $SAVE_STAGE_PATH"
  git add -- "$SAVE_STAGE_PATH" ':(exclude,glob)**/*.gz'
else
  echo "ℹ️ Save path is not configured or does not exist; skipping save staging"
fi
git commit -m "Auto-save before shutdown $(date -u +'%Y-%m-%d %H:%M:%S UTC')" || echo "Nothing to commit"

# === Git sync ===
# The stash is intentional: the working tree can accumulate local taint (envsubst'd
# config files, steamcmd artifacts, etc.) that would cause `pull --rebase` to fail.
# Stashing clears that state before the rebase so the push lands cleanly, then pops
# it back. Do NOT simplify this to a bare `git fetch && git rebase` — the stash step
# is load-bearing.
git stash push --include-untracked --quiet || echo "Nothing to stash"
# A failed pull or push does not keep the VM up (Brendan, 2026-12-23): the save
# is committed on this disk either way, staying up only bills, and the repair
# needs a person, who can do it after the next start. One retry covers a blip.
# Until it is pushed the save exists on this disk only, which is why
# `make terraform-destroy-<GAME>` runs scripts/tools/gcp/check_save_pushed.sh first.
save_pushed=false
for attempt in 1 2; do
  if git pull --rebase && git push origin main; then
    save_pushed=true
    break
  fi
  echo "⚠️ Save sync attempt $attempt failed." >&2
  # Leave no half-finished rebase behind for the retry or the next boot's pull.
  git rebase --abort 2>/dev/null || true
  if (( attempt < 2 )); then
    sleep 15
  fi
done
if [[ "$save_pushed" == "true" ]]; then
  echo "✅ Save pushed to origin."
else
  echo "❌ Save NOT pushed: it is committed on this disk only. Powering off anyway." >&2
fi
git stash pop --quiet || echo "No stash to pop"

sudo systemctl poweroff
