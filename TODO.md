# Backlog

---

## Active

### Near-term
- **[HUMAN-GATED 2026-12-23] Deploy the vm-control fix: `make vm-control-deploy`.** The live Cloud
  Run service is public (it has to be, for Discord) and, until this deploy, its running revision
  checks nothing on `/v1/instances` and `/v1/instances/<game>/start`: anyone who learns the
  service URL can start a game VM (`[VERIFIED]` live policy on 2026-12-23: `allUsers` holds
  `roles/run.invoker`). The repo has the check since `abf0b43` (`verify_operator_request` in
  `cloud_run/vm_control/app.py`; behaviour in `docs/setup/vm-control.md`). DONE WHEN a bare
  `curl <service-url>/v1/instances` returns 401 and `make vm-control-invoke ACTION=status` still
  works for the deploying account. Asked 2026-12-23 in the review report. [read at 01922c8]
- **[HUMAN-GATED 2026-12-23] Resting state: is the game VM meant to sit stopped, or destroyed?**
  `docs/design.md` § Cost Philosophy says destroyed between sessions. Since Discord `/start` it
  has sat stopped (TERMINATED since 2026-11-22), which keeps `/start` working and costs the boot
  disk: $3.32 of the $4.61 billed over 2026-11-23..12-22 (`[VERIFIED]` billing export; the budget
  is $5/mo; the rest was image storage $0.83 and secret versions $0.46, which no tool prunes).
  Two tools assume destroyed: `make clean` deletes every stopped VM (`review_and_cleanup.sh`,
  "Deleting all stopped VMs") and a smoke test destroys the game's VM when it finishes; after
  either, `/start` answers "not deployed" until the next `make terraform-apply-<GAME>`. On
  "stopped": make `make clean` skip the game VMs and say so in `docs/design.md`. On "destroyed":
  nothing to build, `make destroy` after sessions. Asked 2026-12-23 in the review report.
  [read at 01922c8]
- **[HUMAN-GATED 2026-12-23] A failed save push at shutdown: stay up, or power off?**
  `scripts/services/shared/shutdown.sh` runs under `set -e`, so when `git pull --rebase` or
  `git push` fails it exits before `systemctl poweroff`. The VM then stays up and billing, and the
  idle check re-runs the whole shutdown about every minute (for Valheim, one more bucket archive
  each time) until someone notices; the 3h uptime alert is the backstop. By then the save is
  committed on the VM's disk. Powering off anyway would push it at the next shutdown, but a
  destroy or `make clean` before that loses the commit (the bucket archive lasts 3 days).
  `[SYNTHESIS]` from reading the script; no failed push has been observed. On "power off": log
  the failed pull or push and still reach poweroff. Asked 2026-12-23 in the review report.
  [read at 01922c8]
- **Keep the server password out of the log files (`set -x`).** Scripts that run with `set -x`
  trace the secret into files the admin panel serves: `scripts/dependencies/nginx/refresh.sh`
  (the `htpasswd` command line, into `admin_server.log` and the Packer build output);
  `shared/post-checkout.sh` and `Valheim/env-vars.sh` (`GAME_PASSWORD=`, then through
  `shared/startup.sh` the whole `LAUNCH_CMD` with `-password`, into `game_refresh.log`,
  `game_startup.log` and `game.log`); `VRising/env-vars.sh` and `shared/shutdown.sh`
  (`RCON_PASSWORD=` and the `mcrcon -p` line, into `game_shutdown.log`). Readers of those logs
  already hold the password, so the exposure is a pasted excerpt. Owner: baroboys:claude at its
  next wake (execution). First step, startable without a VM: turn xtrace off around those lines,
  restoring it with an `if` (a bare `[[ ... ]] && set -x` as the last line of a sourced file
  fails the caller under `set -e`), and check with a stub `gcloud` on `PATH` that a fake secret
  never reaches stderr. DONE WHEN a boot and a shutdown on a live VM leave no password in
  `/var/log/baroboys/*.log`. Two one-line changes from the same review ride that live boot:
  `make admin-logs-<GAME>` and `docs/usage/troubleshooting.md` read `journalctl`, but these
  units log to files (`StandardOutput=append:`), so the journal holds only systemd's own lines;
  and Flask binds `0.0.0.0:5000` where `127.0.0.1` is all Nginx needs. [read at 01922c8]
- **Project rename** — "baroboys" → something generic. Image/tag prefixes already stripped as prep.
- [Games](todo/games.md) — Zomboid, Valheim, template-based onboarding
- [Testing](todo/testing.md) — smoke tests, CI tiers, manual QA
- [Admin & UX](todo/admin.md) — Cloud Run URL, multi-game awareness, game manifest
- **Add whole-save bucket staging** — optionally let each game prepare a complete save directory
  before the common backup code creates one archive object.
- **Add save snapshot retention** — regularly preserve clean, cohesive per-game save directories
  (including Valheim auto-backup generations) as recovery points, with an explicit retention policy.
- **Validate bucket backup independently** — test archive creation/upload after raw Git save handling
  is stable; bucket restore is intentionally not part of the current workflow.

### Medium-term

- **Save files to GCS** — reduce repo bloat. `gsutil cp` instead of git commit. Trade-off:
  loses "Git as backup" simplicity.

- **Refactor games into subdir** — move `Barotrauma/` and `VRising/` under `games/`.
  GAME_DIR change cascades automatically (all paths derive from it). Low risk.

- **Tech-specific plugins / skills audit** — investigate whether installable plugins or skills
  exist that codify best practices for the techs this repo uses. Would help ensure form is good
  (e.g. catch the Packer-timeout gotcha structurally rather than via memory entry). Three-step
  approach:
  1. Build the tech list — Packer, Terraform, GCE/gcloud, systemd, Bash, Flask, Nginx, SteamCMD,
     Wine/Xvfb, direnv, Debian. (Plus our own: Make, Python.)
  2. For each: check Anthropic marketplaces + Claude Code plugin directory + web search for
     existing plugins/skills. Where one exists, evaluate fit + cost (token weight, scope) per
     project-scope curation rules in CLAUDE.md.
  3. Where none exists but the gotchas are real (Packer timeouts, Terraform state lock recovery,
     gcloud auth quirks, systemd unit ordering), draft a local skill from training data + repo
     experience — then refine via search as a correction pass rather than building from scratch.

### Brendan Notes

- Can `python3 -c` be swapped with bash native jq etc?
- Larger Saves

---

## Future / Big Ideas

These are interesting but not current priority.

- **devbox dev environment** — pins terraform, packer, gcloud, python3 via Nix-backed devbox.
  Learning/demo item — not a current pain point.
- Nix for environment management (replace/augment direnv)
- Claude API integration — AI-assisted ops from admin console
- Productize game management — web UI for picking/loading games; metadata-driven setup pipeline
- React frontend for admin panel
- Go for backend services
- Additional games beyond Zomboid/Valheim

---

## Done

Completed work lives in `git log`, `docs/architecture.md`, and inline comments.
Near-term items are removed from this list once their rationale is captured in docs.
