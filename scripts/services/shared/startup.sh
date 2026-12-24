#!/usr/bin/env bash
set -euxo pipefail

# shellcheck source=scripts/services/shared/env-vars.sh
source "$(dirname "${BASH_SOURCE[0]}")/env-vars.sh"
# shellcheck source=scripts/services/$GAME_NAME/env-vars.sh
# shellcheck disable=SC1091  # $GAME_NAME is runtime-resolved; shellcheck can't follow
source "$(dirname "${BASH_SOURCE[0]}")/../$GAME_NAME/env-vars.sh"

echo "🚀 $GAME_NAME launcher started at $(date)"

# Keep the service lifecycle marker above in game_startup.log, while routing
# launcher/runtime output for every game to the shared game log. Games with
# native file logging (such as VRising's -logFile) continue to use that path;
# this also captures stdout/stderr from the launcher and Wine.
exec >> "$LOG_FILE" 2>&1

# LAUNCH_CMD can carry the server password (Valheim takes it as an argument), so
# tracing stops before it is expanded and a redacted copy is logged instead.
xtrace_off
: "${LAUNCH_CMD:?LAUNCH_CMD not set — check game env-vars.sh}"
launch_shown="$LAUNCH_CMD"
if [[ -n "${GAME_PASSWORD:-}" ]]; then
  launch_shown="${LAUNCH_CMD//"$GAME_PASSWORD"/<redacted>}"
fi
# The admin server looks for this marker in game.log to tell this session's
# crossplay join code from an earlier one's (LAUNCH_MARKER in admin_server.py).
echo "🚀 Launching: $launch_shown"

$LAUNCH_CMD
