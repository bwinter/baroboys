#!/usr/bin/env bash
set -euxo pipefail

# === CONFIGURATION ===
STATIC_NGINX="/opt/baroboys/static"
STATUS_JSON="$STATIC_NGINX/status.json"
IDLE_FLAG="/tmp/server_idle_since.flag"
NETWORK_STATE="/tmp/server_network_counters"
COOLDOWN_MINUTES=60
# Express the cutoff as total CPU work for one vCPU. The effective aggregate
# threshold scales down on larger VMs so the same workload is classified the
# same way across machine types (22 / 2 vCPUs = 11%; 22 / 4 = 5.5%).
# This leaves headroom above the observed 8–9% idle baseline while keeping
# normal one-player activity around 13–15% classified as active.
BASE_CPU_THRESHOLD=22.0
MANIFEST_PATH="/etc/baroboys/manifest.json"

# === DEPENDENCY CHECK ===
command -v mpstat >/dev/null 2>&1 || { echo >&2 "mpstat not found. Install with: sudo apt install sysstat"; exit 1; }

# === GAME MANIFEST ===
# The manifest tells us which process to look for and which services should
# be active. Parsed via python rather than jq to avoid an extra apt package.
# Use a non-whitespace delimiter because the process name may be empty; Bash
# `read` collapses adjacent whitespace and would otherwise shift fields left.
# A missing or malformed manifest is unsafe to interpret as an idle server:
# fail closed and leave the VM running until refresh-repo repairs it.
MANIFEST_FIELDS=$(python3 -c '
import json, sys
path = sys.argv[1]
with open(path, encoding="utf-8") as f:
    m = json.load(f)
required = ("game_name", "process_name", "uses_wine", "process_ram_mb_min")
missing = [key for key in required if key not in m or m[key] is None]
if missing:
    raise ValueError("missing required fields: " + ", ".join(missing))
if not m["game_name"] or not m["process_name"] or float(m["process_ram_mb_min"]) <= 0:
    raise ValueError("game_name, process_name, and process_ram_mb_min must be non-empty/positive")
print("|".join((str(m["game_name"]), str(m["process_name"]),
                str(m["uses_wine"]).lower(), str(m["process_ram_mb_min"]))))
' "$MANIFEST_PATH") || {
  echo "ERROR: cannot load valid game manifest at $MANIFEST_PATH; refusing idle shutdown" >&2
  exit 1
}
IFS='|' read -r MANIFEST_GAME_NAME MANIFEST_PROCESS MANIFEST_USES_WINE MANIFEST_RAM_MIN_MB <<< "$MANIFEST_FIELDS"

# === TIMING METRICS ===
NOW_UNIX=$(date +%s)
NOW_ISO=$(date -u +"%Y-%m-%dT%H:%M:%SZ")

# === CPU USAGE ===
CPU_IDLE=$(mpstat 1 1 | awk '/Average:/ {print $NF}')
CPU_PERCENT=$(awk "BEGIN {print 100 - $CPU_IDLE}")
VCPU_COUNT=$(getconf _NPROCESSORS_ONLN)
[[ "$VCPU_COUNT" =~ ^[1-9][0-9]*$ ]] || VCPU_COUNT=2
CPU_THRESHOLD=$(awk \
  -v base="$BASE_CPU_THRESHOLD" \
  -v vcpus="$VCPU_COUNT" \
  'BEGIN { print base / vcpus }')

# === NETWORK RATES ===
# Linux exposes cumulative per-interface byte counters. Compare against the
# previous timer run (normally one minute ago); keep this observational until
# we have enough runtime data to choose a safe shutdown signal.
NETWORK_RATES=$(python3 - "$NETWORK_STATE" <<'PY'
import json
import os
import sys
import time

state_path = sys.argv[1]
now = time.time()
received = sent = 0
with open("/proc/net/dev", encoding="utf-8") as dev:
    for line in dev.readlines()[2:]:
        interface, counters = line.split(":", 1)
        if interface.strip() == "lo":
            continue
        values = [int(value) for value in counters.split()]
        received += values[0]
        sent += values[8]

try:
    with open(state_path, encoding="utf-8") as state_file:
        previous = json.load(state_file)
except (OSError, ValueError):
    previous = None

elapsed = now - previous["timestamp"] if previous else 0
if elapsed > 0 and received >= previous["received_bytes"] and sent >= previous["sent_bytes"]:
    rx_rate = (received - previous["received_bytes"]) / elapsed
    tx_rate = (sent - previous["sent_bytes"]) / elapsed
else:
    rx_rate = tx_rate = 0

temporary_path = state_path + ".tmp"
with open(temporary_path, "w", encoding="utf-8") as state_file:
    json.dump({"timestamp": now, "received_bytes": received, "sent_bytes": sent}, state_file)
os.replace(temporary_path, state_path)
print(f"{rx_rate:.2f} {tx_rate:.2f}")
PY
)
read -r NETWORK_RX_BPS NETWORK_TX_BPS <<< "$NETWORK_RATES"

# === MEMORY USAGE ===
MEM_USED=$(free | awk '/Mem:/ {print $3}')
MEM_TOTAL=$(free | awk '/Mem:/ {print $2}')
MEM_PERCENT=$(awk -v used="$MEM_USED" -v total="$MEM_TOTAL" \
    'BEGIN { printf("%.2f", (used/total) * 100) }')

# === HEALTH: SERVICES ===
# Required services for any game; xvfb-* added when manifest says wine.
HEALTH_SERVICES=(infrastructure-refresh refresh-repo-refresh refresh-repo-startup
                 admin-server-refresh admin-server-startup
                 game-unit-refresh game-refresh game-startup)
[[ "$MANIFEST_USES_WINE" == "true" ]] && HEALTH_SERVICES+=(xvfb-refresh xvfb-startup)
SERVICES_HEALTHY=true
for svc in "${HEALTH_SERVICES[@]}"; do
  if [[ "$svc" == *-refresh ]]; then
    # oneshot: check Result=success rather than active (oneshots go inactive
    # after success and that's fine).
    result=$(systemctl show "$svc.service" --property=Result --value 2>/dev/null || echo "")
    [[ "$result" == "success" ]] || SERVICES_HEALTHY=false
  else
    state=$(systemctl is-active "$svc.service" 2>/dev/null || echo "")
    [[ "$state" == "active" ]] || SERVICES_HEALTHY=false
  fi
done

# === HEALTH: GAME PROCESS ===
# Pick the largest-RSS process matching the manifest's process_name — Wine games
# have multiple matches (start.exe, wineserver, the game proper), and we
# want the actual game.
PROCESS_ALIVE=false
PROCESS_RSS_MB=0
if [[ -n "$MANIFEST_PROCESS" ]]; then
  # Match the full command line, with the configured process name treated as
  # a literal string rather than a regular expression.
  PROCESS_PATTERN=$(printf '%s' "$MANIFEST_PROCESS" | sed 's/[][\\.^$*+?(){}|]/\\&/g')
  # `|| true` because pgrep returns 1 when no process matches, and that's
  # an expected state at the boot-time fire (game-startup hasn't completed
  # yet). Without this the pipeline-failure trips set -e.
  pid=$(pgrep -f "$PROCESS_PATTERN" 2>/dev/null | while read -r p; do
    rss=$(awk '/VmRSS/ {print $2}' "/proc/$p/status" 2>/dev/null || echo 0)
    echo "$rss $p"
  done | sort -n | tail -1 | awk '{print $2}' || true)
  if [[ -n "$pid" ]]; then
    PROCESS_ALIVE=true
    rss_kb=$(awk '/VmRSS/ {print $2}' "/proc/$pid/status" 2>/dev/null || echo 0)
    PROCESS_RSS_MB=$((rss_kb / 1024))
  fi
fi

# === IDLE TRACKING ===
# /tmp on Debian 12 GCE images is on the root partition (no tmpfs), so files
# written during Packer build persist into the runtime image. Without this
# guard, a stale IDLE_FLAG from build time would compute IDLE_DURATION as
# (now - build_time) — potentially exceeding COOLDOWN_MINUTES on the very
# first boot-time fire and triggering shutdown of a brand-new VM.
boot_unix=$(date -d "$(uptime -s)" +%s)
if [[ -f "$IDLE_FLAG" ]] && (( $(stat -c %Y "$IDLE_FLAG") < boot_unix )); then
  echo "🧹 Discarding pre-boot IDLE_FLAG (mtime predates current uptime)"
  rm -f "$IDLE_FLAG"
fi

IDLE_FLAG_SET=false
IDLE_DURATION=0
IDLE_SINCE_ISO=""

if awk "BEGIN {exit !($CPU_PERCENT > $CPU_THRESHOLD)}"; then
  echo "💡 CPU usage at ${CPU_PERCENT}%. Above threshold → active."
  rm -f "$IDLE_FLAG"
else
  IDLE_FLAG_SET=true
  if [[ ! -f "$IDLE_FLAG" ]]; then
    echo "$NOW_UNIX" > "$IDLE_FLAG"
    echo "💤 CPU below threshold. Marking start of idle period."
  else
    IDLE_SINCE=$(cat "$IDLE_FLAG")
    IDLE_DURATION=$(( (NOW_UNIX - IDLE_SINCE) / 60 ))
    IDLE_SINCE_ISO=$(date -u -d "@$IDLE_SINCE" +"%Y-%m-%dT%H:%M:%SZ")
    echo "💤 CPU below threshold. Idle duration: $IDLE_DURATION minutes"
  fi
fi

# === WRITE STATUS.JSON ===
# Health fields self-report game state — admin panel and external smoke
# tests can poll status.json instead of SSHing in to run vm_checks.sh.
tee "$STATUS_JSON" > /dev/null <<EOF
{
  "timestamp_utc": "$NOW_ISO",
  "game_name": "$MANIFEST_GAME_NAME",
  "cpu_percent": $CPU_PERCENT,
  "vcpu_count": $VCPU_COUNT,
  "cpu_threshold_percent": $CPU_THRESHOLD,
  "network_received_bytes_per_second": $NETWORK_RX_BPS,
  "network_sent_bytes_per_second": $NETWORK_TX_BPS,
  "mem_percent": $MEM_PERCENT,
  "services_healthy": $SERVICES_HEALTHY,
  "process_alive": $PROCESS_ALIVE,
  "process_rss_mb": $PROCESS_RSS_MB,
  "process_ram_mb_min": $MANIFEST_RAM_MIN_MB,
  "idle_flag_set": $IDLE_FLAG_SET,
  "idle_since": "$IDLE_SINCE_ISO",
  "idle_duration_minutes": $IDLE_DURATION
}
EOF

echo "📤 Wrote status to $STATUS_JSON"

# === SHUTDOWN TRIGGER ===
if (( IDLE_DURATION >= COOLDOWN_MINUTES )); then
  # This check fires every minute and a shutdown can run longer than that (VRising
  # waits 90s before it even starts saving). `systemctl restart` on a oneshot that
  # is still running stops it first, so re-triggering here would kill shutdown.sh
  # partway through the save commit or push and start it over. Leave a running
  # shutdown alone; a failed one is no longer "activating", so it is retried.
  shutdown_state=$(systemctl is-active game-shutdown.service 2>/dev/null || true)
  if [[ "$shutdown_state" == "activating" ]]; then
    echo "🕒 Idle for $IDLE_DURATION minutes. Shutdown already in progress; not re-triggering."
  else
    echo "🕒 Idle for $IDLE_DURATION minutes. Triggering shutdown..."
    if ! /usr/bin/sudo systemctl restart game-shutdown.service; then
      echo "⚠️  Failed to start game-shutdown.service" >&2
    fi
  fi
else
  echo "⏳ No shutdown triggered. Cooldown not yet reached ($IDLE_DURATION / $COOLDOWN_MINUTES min)"
fi
