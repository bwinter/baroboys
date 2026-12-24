import json
import os
import re
import subprocess
from datetime import UTC, datetime

from flask import Flask, Response, render_template, send_from_directory

# Environment-aware paths
ENV = os.getenv("FLASK_ENV", "prod")
THIS_DIR = os.path.dirname(os.path.abspath(__file__))
STATIC_DIR = os.path.join(THIS_DIR, "static") if ENV == "dev" else "/opt/baroboys/static"
TEMPLATE_DIR = os.path.join(THIS_DIR, "templates") if ENV == "dev" else "/opt/baroboys/templates"
LOG_DIR = os.path.join(THIS_DIR, "dev/logs") if ENV == "dev" else "/var/log/baroboys"
STATUS_DIR = os.path.join(THIS_DIR, "dev") if ENV == "dev" else "/opt/baroboys/static"
MANIFEST_PATH = os.path.join(THIS_DIR, "dev/manifest.json") if ENV == "dev" else "/etc/baroboys/manifest.json"

if ENV == "dev":
    print("🧪 Flask running in dev mode – using stubbed logs.")

app = Flask(__name__, template_folder=TEMPLATE_DIR)

# Valheim with -crossplay registers a session and logs "... join code 123456".
# Players on other platforms join with that code instead of the address, and it
# changes on every start. shared/startup.sh writes LAUNCH_MARKER to game.log at
# each launch, so a code from an earlier session is not shown as current.
JOIN_CODE_PATTERN = re.compile(r"join code (\d{4,})")
JOIN_CODE_TAIL_BYTES = 2 * 1024 * 1024
LAUNCH_MARKER = "🚀 Launching: "


def load_manifest():
    """Game manifest written by shared/refresh.sh on every game-refresh.

    Cross-language source of truth lives in terraform/game/<Game>.tfvars.json:
    Terraform reads it natively; refresh.sh projects it into this manifest for
    Python and JS consumers (game name, log set, accent, ports, RAM floor).

    Missing or malformed manifests are configuration errors. Let Flask's
    default error handling expose them instead of masking them with guessed
    game metadata.
    """
    with open(MANIFEST_PATH, encoding="utf-8") as f:
        return json.load(f)


# nginx logs are subprocess-fetched (root-owned, sudo'd via tail). Not in the
# game manifest because they're infrastructure-shared across games.
def _nginx_log_sources():
    if ENV == "dev":
        return {
            "nginx_access": "/var/log/nginx/access.log",
            "nginx_error": "/var/log/nginx/error.log",
        }
    return {
        "nginx_access": ["tail", "-n", "500", "/var/log/nginx/access.log"],
        "nginx_error": ["tail", "-n", "500", "/var/log/nginx/error.log"],
    }


def shutdown_in_progress():
    """Whether game-shutdown.service is still running its save-and-push script.

    `systemctl restart` on a oneshot that is mid-run stops it first, so a second
    trigger would kill the script partway through the Git push and start it over.
    """
    result = subprocess.run(
        ["systemctl", "is-active", "game-shutdown.service"],
        capture_output=True,
        text=True,
        check=False,
    )
    return result.stdout.strip() == "activating"


@app.route("/")
def serve_admin():
    return send_from_directory(STATIC_DIR, "admin.html")


@app.route("/status.json")
def status():
    return send_from_directory(STATUS_DIR, "status.json")


@app.route("/api/ping")
def ping():
    return "pong", 200


@app.route("/api/trigger-shutdown", methods=["POST"])
def trigger_shutdown():
    try:
        now = datetime.now(UTC).strftime("%Y-%m-%d %H:%M:%S UTC")

        if ENV == "dev":
            print("🔧 [Dev Mode] Mock shutdown triggered.")
            return {
                "status": "[Dev Mode] Shutdown triggered",
                "time": now,
                "note": "This is mock data. No actual shutdown occurred."
            }, 200

        if shutdown_in_progress():
            return {
                "status": "Shutdown already in progress",
                "time": now
            }, 200

        subprocess.Popen(["sudo", "systemctl", "restart", "game-shutdown.service"])
        return {
            "status": "Shutdown triggered",
            "time": now
        }, 200

    except (OSError, subprocess.SubprocessError) as e:
        return {
            "status": f"Shutdown Failed: {type(e).__name__}: {e}"
        }, 500


@app.route("/api/restart-game", methods=["POST"])
def restart_game():
    """Restart the game process without poweroff. Useful when the game
    crashes or hangs but the VM itself is fine — saves the cost of a
    full provision cycle."""
    try:
        now = datetime.now(UTC).strftime("%Y-%m-%d %H:%M:%S UTC")

        if ENV == "dev":
            print("🔧 [Dev Mode] Mock game-restart triggered.")
            return {
                "status": "[Dev Mode] Game restart triggered",
                "time": now,
                "note": "This is mock data."
            }, 200

        # Restarting the game now would bring it back up underneath a shutdown
        # that is about to commit the save and power the VM off.
        if shutdown_in_progress():
            return {
                "status": "Game restart refused: a shutdown is in progress"
            }, 409

        subprocess.Popen(["sudo", "systemctl", "restart", "game-startup.service"])
        return {
            "status": "Game restart triggered",
            "time": now
        }, 200

    except (OSError, subprocess.SubprocessError) as e:
        return {
            "status": f"Game restart failed: {type(e).__name__}: {e}"
        }, 500


@app.route("/api/manifest")
def get_manifest():
    """Expose the game manifest so the admin panel JS can render
    game-aware UI (log dropdown, game name, etc.) without hardcoding."""
    return load_manifest(), 200


@app.route("/api/join-code")
def join_code():
    """The latest crossplay join code in the game log, or null.

    Only the end of the log is read: the game repeats the code whenever a player
    joins or leaves, and the log grows for as long as the session runs. Games
    that never log a code get null and the page hides the row.
    """
    try:
        with open(os.path.join(LOG_DIR, "game.log"), "rb") as f:
            f.seek(0, os.SEEK_END)
            f.seek(max(0, f.tell() - JOIN_CODE_TAIL_BYTES))
            tail = f.read().decode("utf-8", errors="ignore")
    except OSError:
        return {"join_code": None}, 200
    current_session = tail.rsplit(LAUNCH_MARKER, 1)[-1]
    codes = JOIN_CODE_PATTERN.findall(current_session)
    return {"join_code": codes[-1] if codes else None}, 200


@app.route("/api/logs/<name>")
def tail_log(name):
    manifest = load_manifest()
    nginx_sources = _nginx_log_sources()

    dev_log_path = os.path.join(LOG_DIR, name)
    if name in manifest["log_files"] or (ENV == "dev" and os.path.isfile(dev_log_path)):
        cmd = os.path.join(LOG_DIR, name)
    elif name in nginx_sources:
        cmd = nginx_sources[name]
    else:
        return f"Unknown log: {name}", 404

    try:
        if isinstance(cmd, str):
            with open(cmd, encoding="utf-8", errors="ignore") as f:
                return Response("".join(f.readlines()[-500:]), mimetype="text/html")
        else:
            out = subprocess.check_output(cmd, stderr=subprocess.STDOUT, text=True)
            return Response(out, mimetype="text/html")
    except (OSError, subprocess.SubprocessError) as e:
        return f"Error loading log: {type(e).__name__}: {e}", 500


@app.route("/api/directory")
def directory():
    manifest = load_manifest()

    # Categorize manifest log_files. Anything that wasn't in the original
    # hardcoded "game" set ends up in "system" — works for current set
    # (game.log, idle_check.log are game; the rest are infra) and for
    # any new logs added to the manifest from a future game.
    game_log_names = {
        "game.log", "game_startup.log", "game_refresh.log",
        "game_shutdown.log", "game_unit_refresh.log", "idle_check.log"
    }
    game_logs = []
    system_logs = []
    for f in manifest["log_files"]:
        display = f.replace(".log", "").replace("_", " ").title()
        link = (f"/api/logs/{f}", display, "GET")
        if f in game_log_names:
            game_logs.append(link)
        else:
            system_logs.append(link)

    sections = [
        {
            "icon": "🛠",
            "title": "Admin",
            "links": [
                ("/", "Admin Panel", "GET"),
                ("/api/directory", "Site Directory", "GET"),
                ("/api/ping", "Health Check", "GET"),
                ("/api/manifest", "Game Manifest (JSON)", "GET"),
            ]
        },
        {
            "icon": "🎮",
            "title": f"Game Control — {manifest['game_name']}",
            "links": [
                ("/status.json", "Structured Server Status", "GET"),
                ("/api/join-code", "Crossplay Join Code (JSON)", "GET"),
                ("/api/trigger-shutdown", "Trigger Graceful Shutdown", "POST"),
            ]
        },
        {
            "icon": "📄",
            "title": "Game Logs",
            "links": game_logs,
        },
        {
            "icon": "🌀",
            "title": "System Logs",
            "links": system_logs,
        },
        {
            "icon": "🌐",
            "title": "Nginx Logs",
            "links": [
                ("/api/logs/nginx_access", "Nginx Access Log", "GET"),
                ("/api/logs/nginx_error", "Nginx Error Log", "GET"),
            ]
        },
    ]
    return render_template("directory.html", sections=sections)


if __name__ == "__main__":
    app.run(host="0.0.0.0", port=5000)
