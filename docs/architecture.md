# System Architecture

This document describes how baroboys works end-to-end: image building, VM lifecycle, service
dependencies, networking, secrets, and state persistence.

---

## Architecture Decisions

### VM lifecycle is owned by systemd, not Terraform

Terraform provisions the VM once. After that, the VM is self-managing: it pulls the latest repo
from Git on every boot, runs via systemd-managed services, and handles its own shutdown gracefully.

This means:
- **Script changes deploy via Git**, not Terraform. Commit, push, restart the VM — `refresh-repo`
  pulls on boot and the new scripts run.
- **Terraform metadata scripts are not used.** `startup-script` was redundant because
  `game-startup.service` auto-starts via `WantedBy=multi-user.target`. `shutdown-script` is
  replaced by `game-shutdown.service` hooking into `poweroff.target` via `[Install]`.
- **Git acts as a stability gate.** The VM only runs what is in `origin/main`. Changes go through
  normal review before they reach production, even without a formal CI pipeline.

Tying runtime script execution to Terraform metadata would be an implicit external dependency
orthogonal to these goals — it would push scripts from a local dev environment directly to the
VM, bypassing the Git-based stability guarantees the rest of the system relies on.

---

## Overview

```
[Local Machine]                    [GCP: europan-world]
 Makefile
   ├── packer build.sh  ──────────► GCE Images (Packer)
   └── terraform build.sh ────────► VM: <game> (Terraform)
                                         │
                                    systemd units
                                    ├── refresh-repo
                                    ├── game-refresh
                                    ├── game-startup  ──► VRising.exe (Wine) / DedicatedServer
                                    ├── game-shutdown ──► save → git commit → git push → poweroff
                                    ├── admin-server  ──► Flask :5000 ← Nginx :8080
                                    └── idle-check    ──► auto-shutdown after 60min CPU idle
```

---

## Packer Image Layers

Images are built in a strict hierarchy; each layer bakes in the one above it:

```
debian-12 (upstream)
  └── core             packer/base/core.pkr.hcl
        └── admin            packer/base/admin.pkr.hcl
              ├── barotrauma       packer/game/Barotrauma.pkr.hcl
              ├── vrising          packer/game/VRising.pkr.hcl
              └── valheim          packer/game/Valheim.pkr.hcl
```

| Layer | Adds |
|-------|------|
| **core** | Debian Bookworm apt sources, i386 arch, git/curl/htop/screen/sysstat/gzip, gcloud CLI, Ops Agent (metrics + journald), clones repo, sets up refresh-repo service |
| **admin** | Nginx, SteamCMD, Flask admin server, idle-check service |
| **barotrauma** | Barotrauma dedicated server binaries (Steam app 1026340), game systemd services |
| **vrising** | Xvfb, WineHQ stable, winetricks fonts, VRising server binaries (Steam app 1829350, Windows platform), game systemd services |
| **valheim** | PulseAudio/libatomic runtime libs for `-crossplay`, Valheim server binaries (Steam app 896660), game systemd services |

**How `packer/build.sh` works:** it copies `terraform/shared.tfvars` and `terraform/variables.tf`
into a per-invocation `packer/tmp-<meta>-<name>/` build dir and passes them as Packer variable files. This means Packer and Terraform share
one source of truth for project, zone, machine type, and image names.

---

## Terraform

`terraform/main.tf` provisions:
- One GCE VM per game (`vrising`, `barotrauma` or `valheim`, `e2-standard-2`, `us-west1-b`, 20GB pd-ssd)
- Generic UDP/TCP firewall rules driven by `var.game_ports_udp` / `var.game_ports_tcp` (count
  guards skip the resource when the list is empty). Workspace-scoped admin firewall on TCP 8080
  targets the `admin` tag both VMs carry.

No metadata startup/shutdown scripts — game lifecycle is entirely owned by systemd `[Install]`
targets. `game-startup.service` auto-starts via `WantedBy=multi-user.target`; `game-shutdown.service`
hooks into `poweroff/halt/reboot` targets.

Per-game config is the single JSON file `terraform/game/<Game>.tfvars.json` — the cross-language
source of truth. Terraform reads it natively (`-var-file=...tfvars.json`); bash reads it once
via python3 in `shared/refresh.sh` to project the runtime manifest at `/etc/baroboys/manifest.json`.
All other consumers (`shared/post-checkout.sh`, `shared/shutdown.sh`, `idle_check.sh`,
`smoke_test/vm_checks.sh`) read the manifest via jq. The local `smoke_test/run.sh` reads the
JSON directly because it runs on the laptop, where the manifest doesn't exist. Schema:
`machine_name`, `game_image`, `game_tags`, `game_ports_udp/tcp`, `game_name`, `process_name`,
`uses_wine`, `accent_color`, `process_ram_mb_min`, `templates` (list of `[input, output]`
pairs envsubst'd by `shared/post-checkout.sh`), plus runtime paths `game_dir`, `save_name`,
and `save_path` projected from the active game's env-vars. Shared services should consume
these manifest paths instead of reconstructing per-game paths independently.
Each game gets its own Terraform workspace (lowercase game name), so `terraform apply` for one
game doesn't affect another. `make terraform-apply-VRising` or `make terraform-destroy-Barotrauma`.

The `cloud_run/vm_control` service is shared infrastructure outside those game workspaces.
It reads a fixed VM-instance mapping and can inspect or start existing VMs; it does not create
or destroy them. Its public Discord interaction endpoint is protected by Discord signature and
guild/channel allowlists. The service has to stay public for Discord, so Cloud Run's invoker
check protects nothing: the manual `/v1` routes check a Google identity token against an
operator allowlist themselves (`docs/setup/vm-control.md`). `make bootstrap` establishes and deploys it, while
`make vm-control-deploy` publishes later code changes.

Discord interactions that need Compute Engine API calls are acknowledged immediately,
then dispatched through a Cloud Tasks queue to avoid Discord's short interaction deadline.
The acknowledgement goes out before the task is queued: the queueing runs on a thread and the
Google client libraries are imported lazily, so a cold start still answers within Discord's 3
seconds. That thread needs CPU after the response, hence `--no-cpu-throttling` on the service.
The worker authenticates with a Cloud Tasks OIDC token and edits Discord's original
deferred response. The queue has bounded retries; failed tasks are visible in Cloud Tasks
logs before Cloud Tasks removes them after the retry limit.

State is stored remotely in `gs://tf-state-baroboys/terraform/prod`, with per-game workspace isolation.

---

## VM Boot Sequence

When the VM starts, systemd brings up services in dependency order. `game-startup.service`
auto-starts via `WantedBy=multi-user.target` — no metadata scripts involved:

```
network-online.target
  ├── refresh-repo-refresh.service   (oneshot, root)
  │     Installs sudoers from repo (self-heal)
  │     └── refresh-repo-startup.service  (oneshot, bwinter_sc81)
  │           Clones/pulls latest Git into /home/bwinter_sc81/baroboys
  │
  └── infrastructure-refresh.service (oneshot, root, parallel with refresh-repo)
        Ensures /var/log/baroboys/ and /opt/baroboys ownership
              ↓ (both refresh-repo-startup and infrastructure-refresh must complete)
              ├── admin-server-refresh.service   (oneshot, root)
              │     Installs nginx config, derives .htpasswd from server-password
              │     └── admin-server-startup.service  (simple, auto-restart)
              │           Flask app at /opt/baroboys/admin_server.py on :5000
              │
              ├── idle-check-refresh.service     (oneshot, bwinter_sc81)
              │     └── idle-check.timer  →  idle-check.service  (every 1 min)
              │
              ├── save-backup-refresh.service    (oneshot, bwinter_sc81)
              │     Installs save-backup.service and its timer; the timer is disabled,
              │     so bucket backups run only from the shutdown flow
              │
              ├── xvfb-refresh.service           (VRising only, oneshot, bwinter_sc81)
              │     └── xvfb-startup.service   (simple, always restart)
              │           Xvfb :0 -screen 0 1024x768x24
              │           ExecStartPost= polls /tmp/.X11-unix/X0 — blocks until display is live
              │
              └── game-unit-refresh.service      (oneshot, root)
                    Installs current game units from Git and daemon-reloads
                    └── game-refresh.service     (oneshot, bwinter_sc81)
                          Calls scripts/services/shared/refresh.sh:
                    - Updates game files via SteamCMD
                    - Fetches GAME_PASSWORD from Secret Manager
                    - Runs envsubst on server config template
                    - restores the tracked raw save files
                          └── game-startup.service   (simple, bwinter_sc81)
                                Barotrauma: ./DedicatedServer
                                VRising:    wine VRisingServer.exe (DISPLAY=:0, Wine 11+)
                                Valheim:    ./valheim_server.x86_64
```

---

## Shutdown Sequence

Triggered by any of:
- Admin panel "Trigger Shutdown" button → POST `/api/trigger-shutdown` → `systemctl restart game-shutdown.service`
- `idle_check.sh` after 60 min CPU at or below the idle threshold (22 / vCPU count %) → `systemctl restart game-shutdown.service`
- VM stop event (poweroff/halt/reboot) → `game-shutdown.service` via `[Install] WantedBy=poweroff.target`

`systemctl restart` on a oneshot that is still running stops it first. The idle check fires every
minute and a shutdown can take longer than that, so both the idle check and the admin panel look
at `systemctl is-active game-shutdown.service` and leave a shutdown that is `activating` alone,
rather than killing it partway through the save push. A failed shutdown is retried.

`game-shutdown.service` runs `scripts/services/shared/shutdown.sh` as `bwinter_sc81`.
`TimeoutStartSec=600` — VRising takes up to ~390s to save and exit cleanly; 300s was too short.

**Unified shutdown flow (all games):**
1. If RCON configured: `mcrcon` sends shutdown notice, waits for graceful exit
2. Otherwise: find and signal processes matching the manifest's `process_name` in their
   full command line, then wait for clean exit (up to 300s)
3. If `SAVE_BUCKET_BACKUP_ENABLED=1` (set in `Valheim/env-vars.sh`; `Barotrauma` and `VRising` set 0)
   and `save-backup.service` is installed: `sudo systemctl start --wait save-backup.service`
   uploads a `.tar.gz` of the save to the backup bucket. A failure is logged and shutdown continues.
4. Stage the raw save directory without creating archive artifacts inside it.
5. `git commit -m "Auto-save before shutdown <timestamp>"`
6. `git stash push` → `git pull --rebase` → `git push origin main` → `git stash pop`
   (stash is intentional — clears working-tree taint so rebase succeeds; do not simplify).
   A failed pull or push is retried once, then logged and given up on: staying up would only
   bill, and the save is committed on the VM's disk either way.
7. `sudo systemctl poweroff`

Because step 6 can leave the save on the VM's disk only, `make terraform-destroy-<GAME>` first
runs `scripts/tools/gcp/check_save_pushed.sh`. It refuses when the VM is running, or when origin
has no auto-save commit for that game newer than the VM's last start (`SKIP_SAVE_CHECK=1` overrides).

---

## Admin Panel Architecture

```
External browser
      │
      ▼
  :8080  Nginx  (basic auth via /etc/nginx/.htpasswd, derived from server-password at boot)
      │
      ├── /              →  /opt/baroboys/static/admin.html     (static)
      ├── /status.json   →  /opt/baroboys/static/status.json    (static, written by idle_check.sh)
      ├── /api/*         →  http://127.0.0.1:5000/api/*         (Flask proxy, prefix preserved)
      └── 404            →  /opt/baroboys/static/404.html
```

Flask (`admin_server.py`) routes:
- `GET /` → admin.html
- `GET /status.json` → `status.json` from `/opt/baroboys/static` (written by `idle_check.sh`)
- `GET /api/ping` → health check
- `POST /api/trigger-shutdown` → `systemctl restart game-shutdown.service`
- `POST /api/restart-game` → `systemctl restart game-startup.service`
- `GET /api/manifest` → the game manifest JSON
- `GET /api/join-code` → the current session's crossplay join code read from `game.log`
  (Valheim logs one at each start), or null; the Connect card shows it with a Copy button
- `GET /api/logs/<name>` → last 500 lines of a whitelisted log file
- `GET /api/directory` → Jinja template listing all routes

The admin panel auto-refreshes status every 5 seconds and streams the selected log.
UI theme: Bootstrap 5 + Bootswatch Cyborg (dark). See `docs/admin/style_guide.md`.

**Security model:** Flask runs as `bwinter_sc81` (not root). A sudoers drop-in
(`/etc/sudoers.d/bwinter`, mode 440, installed from `scripts/services/shared/sudoers-bwinter`)
grants passwordless sudo for the 14 `systemctl` and `install` command rules listed there; the
Flask routes use `systemctl restart game-shutdown.service` and `game-startup.service`.
`bwinter_sc81` is in the `adm` group for nginx log read access.

---

## Idle Check / Auto-Shutdown

`idle_check.sh` runs every minute via systemd timer:

1. Measures CPU with `mpstat 1 1` (1-second sample)
2. Reads the online vCPU count with `getconf _NPROCESSORS_ONLN` and computes the effective CPU threshold as `22 / vCPU_count` (11% on 2 vCPUs, 5.5% on 4 vCPUs)
3. Measures receive/transmit byte rates from `/proc/net/dev` since the previous check for visibility; network rates do not affect shutdown decisions yet
4. If CPU exceeds the effective threshold: clears idle flag, continues
5. If CPU is at or below the effective threshold: creates `/tmp/server_idle_since.flag` if not present; tracks elapsed minutes
6. Writes `/opt/baroboys/static/status.json` (served directly by Nginx, read by admin panel)
7. If idle ≥ 60 minutes: triggers `game-shutdown.service`

Status JSON fields:

| Field | Meaning |
|---|---|
| `timestamp_utc` | Time of the most recent idle check. |
| `game_name` | Display name from the active game manifest. |
| `cpu_percent` | Aggregate CPU usage measured during the one-second sample. |
| `vcpu_count` | Number of online vCPUs detected on the VM. |
| `cpu_threshold_percent` | Effective idle threshold, calculated as `22 / vcpu_count`. |
| `network_received_bytes_per_second` | Average inbound bytes per second since the previous idle check, excluding loopback. |
| `network_sent_bytes_per_second` | Average outbound bytes per second since the previous idle check, excluding loopback. |
| `mem_percent` | Percentage of VM memory currently in use. |
| `services_healthy` | Whether required systemd services are healthy. |
| `process_alive` | Whether the configured game process was found. |
| `process_rss_mb` | Resident memory used by the largest matching game process. |
| `process_ram_mb_min` | Manifest-provided minimum process memory used by startup checks. |
| `idle_flag_set` | Whether the current check is tracking a low-CPU period. |
| `idle_since` | UTC time when the current low-CPU period began, if any. |
| `idle_duration_minutes` | Minutes elapsed in the current low-CPU period. |

`/etc/baroboys/active-game` contains the running game name (written by each game's Packer image build).
Consumed by `shared/env-vars.sh` (sets `GAME_NAME`), `smoke_test/vm_checks.sh` (self-identification) and the local `smoke_test/run.sh` (cross-check).

---

## Secrets

Four secrets live in GCP Secret Manager. The VM fetches the first two at runtime as the
`vm-runtime` SA; the other two are read only by local operator scripts.

| Secret | Used by | Purpose |
|--------|---------|---------|
| `github-deploy-key` | `refresh_repo.sh` at every boot | ECDSA SSH key to clone/pull the repo and push saves to it |
| `server-password` | `shared/post-checkout.sh` (game config), `env-vars.sh` (RCON), `nginx/refresh.sh` (htpasswd) | Single password for game join, admin panel, and RCON |
| `duckdns-token` | `tools/duckdns/update_duckdns.sh`, called by `terraform/build.sh` after apply (local) | Updates `baroboys.duckdns.org` to the VM's IP |
| `discord-bot-token` | `tools/discord/register_commands.sh` (local, `make discord-register-commands`) | Registers Discord guild commands; not passed to Cloud Run (see `docs/setup/vm-control.md`) |

Admin panel auth: `nginx/refresh.sh` derives htpasswd format from `server-password` at boot
using `htpasswd -cbB` — no separate `nginx-htpasswd` secret needed.

The `.template` pattern exists because the game writes to `StreamingAssets/Settings/`
at runtime, so that directory is gitignored — files there can't be committed directly. Templates
in the repo root let config be version-controlled without committing live credentials; `envsubst`
regenerates the live files at each boot.

Password injection:
- **Barotrauma**: `Barotrauma/serversettings.xml.template` → `envsubst` → `serversettings.xml` (placeholder: `${GAME_PASSWORD}`)
- **VRising**: `VRising/ServerHostSettings.json.template` → `envsubst` → `StreamingAssets/Settings/ServerHostSettings.json` (gitignored, regenerated each boot)

VRising also ships a `VRising/ServerGameSettings.jsonc` file alongside its `.template` —
that's an annotated reference doc (every field with type/range/notes, JSON-with-Comments
convention from VS Code), **not loaded by the game**. The actual game settings template is
`ServerGameSettings.json.template`. Tuned settings as of 2026-05: 5x stack size, 40% cheaper
builds, no castle decay, no raids.

---

## IAM

One service account: `vm-runtime@europan-world.iam.gserviceaccount.com`

| Role | Purpose |
|------|---------|
| `roles/logging.logWriter` | Ops Agent log forwarding |
| `roles/monitoring.metricWriter` | Ops Agent metrics |
| `roles/secretmanager.secretAccessor` | Secret Manager reads (bound project-wide; the VM reads the first two secrets above) |

To grant someone the ability to start/stop the VM via GCP Console: `make iam-add-admin`
(grants `roles/compute.instanceAdmin.v1` to the provided email).

---

## Repository as State Store

The repo serves as a game-state database. Saves are committed and pushed on every clean shutdown.

| Game | Tracked paths | Format |
|------|--------------|--------|
| VRising | `VRising/Data/Saves/v4/$SAVE_NAME/AutoSave_*.save` (`SAVE_NAME="TestWorld-1"`) | Raw `.save` files tracked |
| Barotrauma | `Barotrauma/Multiplayer/Arkham Aquatics.save` and `Arkham Aquatics_CharacterData.xml` | Raw game files tracked; the `.save` file is itself gzip-compressed internally by Barotrauma |
| Valheim | `Valheim/worlds_local/$SAVE_NAME/` (`SAVE_NAME="Donaldsheim"`) | Raw save directory tracked |

The VM's `.gitconfig` identifies commits as `Game Server <bwinter.sc81+gameserver@gmail.com>`.

---

## File Paths Quick Reference

| What | Where |
|------|-------|
| Packer templates | `packer/base/`, `packer/game/` |
| Terraform config | `terraform/` |
| Bootstrap scripts | `bootstrap/` |
| Systemd unit files | `scripts/services/<component>/` |
| Infrastructure (OS dirs, perms) | `scripts/services/infrastructure/` |
| Shared game lifecycle | `scripts/services/shared/` (refresh.sh, startup.sh, shutdown.sh, env-vars.sh) |
| Per-game config | `scripts/services/<Game>/` (env-vars.sh) + `terraform/game/<Game>.tfvars.json` |
| Dependency installers | `scripts/dependencies/` |
| Admin Flask app | `scripts/services/admin_server/src/admin_server.py` |
| Admin static files | `scripts/services/admin_server/src/static/` |
| Nginx config | `scripts/dependencies/nginx/assets/nginx.conf` |
| Developer tools | `scripts/tools/` |
| VRising game config | `VRising/VRisingServer_Data/StreamingAssets/Settings/` |
| Barotrauma server config template | `Barotrauma/serversettings.xml.template` |
| Barotrauma local mod submarines | `Barotrauma/LocalMods/` |
| On-VM Flask install | `/opt/baroboys/admin_server.py` |
| On-VM static files | `/opt/baroboys/static/` |
| On-VM logs | `/var/log/baroboys/` |
| On-VM game logs | `/var/log/baroboys/game.log` (engine), `game_startup.log`, `game_refresh.log`, `game_shutdown.log`, and `game_unit_refresh.log` |
| Active game file | `/etc/baroboys/active-game` |
| E2E smoke test | `scripts/tools/smoke_test/` — `make smoke-test-VRising` |

---

## Wine / Xvfb: Build-Time Initialisation (VRising only)

VRising is a Windows binary. It runs under WineHQ stable (`/opt/wine-stable/bin/wine`), installed
from the WineHQ apt repo during the VRising Packer image build.

**The Wine prefix is initialised at build time, not runtime.** During the Packer build:
1. Xvfb is started (display `:0`, 1024×768×24)
2. `wineboot` initialises the prefix at `~/.wine` (`WINEARCH=win64`; Wine 11 defaults to `~/.wine`)
3. `winetricks corefonts tahoma` installs required fonts
4. The completed prefix is baked into the image

At VM boot, Wine simply uses the pre-built prefix — no initialisation needed at runtime.

**Wine 11 (Jan 2026):** The `wine64` binary was removed; the unified `wine` binary handles both
32-bit and 64-bit PE binaries based on the PE header. `WINEARCH=win64` still works as expected.

**Non-obvious traps (worth flagging because they don't surface as obvious errors):**
- **Init order is load-bearing.** `unset DISPLAY` → `wineboot` → `export DISPLAY=:0` → `winetricks`.
  If `DISPLAY` is set before `wineboot`, you get `start_rpcss Failed` followed by a `kernel32.dll`
  error that's hard to trace back to the cause.
- **`WINEARCH=win64` isn't decorative.** Without it, Wine builds a wow64 prefix whose 32-bit layer
  fragments the address space enough to fail VRising's ~6GB allocation. `WINEPREFIX` was removed
  (Wine 11 defaults to `~/.wine`), but `WINEARCH` must stay.
- **`winetricks` from GitHub source, not apt.** Debian's `winetricks` package depends on Debian's
  `wine` (8.x), which would shadow WineHQ's `wine` at `/opt/wine-stable/bin/`. The `apt_wine.sh`
  script `curl`s `winetricks` directly to `/usr/local/bin/`.

---

## Known Build Noise

These warnings appear in every Packer build and are **expected — not failures**:

| Warning | Source | Why |
|---------|--------|-----|
| `nodrv_CreateWindow` / `XDG_RUNTIME_DIR not set` | wineboot | Running Wine in a non-login Packer environment without a full session |
| `fixme:actctx:parse_depend_manifests Could not find dependent assembly Microsoft.Windows.Common-Controls` | wineboot | Missing Windows common controls manifest — harmless for a headless server |
| `err:vulkan:vulkan_init_once Failed to load libvulkan.so.1` | wineboot | No GPU on the build VM — expected |
| `ILocalize::AddFile() failed to load file` | SteamCMD | Localisation file missing — always present, never a failure |
| `setlocale` warnings | SteamCMD | Locale not fully configured in Packer environment |
| `fatal: Cannot rebase onto multiple branches` | refresh_repo.sh | Git tracking state ambiguous after fresh clone; fallback to `--no-rebase` handles it |

Anything **not** in this table during a build is worth investigating.
