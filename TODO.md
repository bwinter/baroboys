# Backlog

---

## Active

### Near-term
- **[HUMAN-GATED 2026-12-23] Deploy vm-control: `make vm-control-deploy`.** Two things wait on
  it. The operator check on the public `/v1` start route (`abf0b43`, `verify_operator_request` in
  `cloud_run/vm_control/app.py`): until deployed, anyone who learns the service URL can start a
  game VM (`[VERIFIED]` live policy on 2026-12-23: `allUsers` holds `roles/run.invoker`). And the
  plain "no game server is set up right now" Discord reply (`3d0e6f9`). Brendan 2026-12-23:
  «That would be nice». DONE WHEN a bare `curl <service-url>/v1/instances` returns 401,
  `make vm-control-invoke ACTION=status` still works for the deploying account, and Discord
  `/status` answers. Asked 2026-12-23 whether he runs it or baroboys:claude does.
  [read at 3d0e6f9]
- **[HUMAN-GATED 2026-12-23] Destroy the stopped Valheim VM: `make terraform-destroy-Valheim`.**
  Brendan 2026-12-23: the resting state is destroyed («I was thinking we should destroy it»).
  The VM has sat stopped since 2026-11-22 at $3.32 a month for its disk (`[VERIFIED]` billing
  export, 2026-11-23..12-22). Its last save is on origin: `scripts/tools/gcp/check_save_pushed.sh
  Valheim` passed on 2026-12-23 (auto-save `0d834b5`, 35 seconds before the VM stopped). Asked
  2026-12-23 whether he runs it or baroboys:claude does. [read at 3d0e6f9]
- **[HUMAN-GATED 2026-12-23] The first Discord command after a quiet spell often fails: pick the
  fix.** Brendan 2026-12-23: «The first message often errors.» Discord allows 3 seconds for the
  first reply. On a cold start the service's imports alone took 2.8 s locally with compiled
  bytecode (`python -X importtime`: Flask, gRPC and the Google client stack are most of it),
  before the container start and the Cloud Tasks call. `[SYNTHESIS]`: the request log holds
  nothing from the last 45 days to confirm it; CPU boost is already on. Options: (a) reply to
  Discord before queueing the work, which needs `--no-cpu-throttling` so the queueing still runs
  after the reply (an instance is then billed for its ~15 idle minutes after each use, inside the
  free tier at this volume); (b) a Cloud Scheduler ping of `/health` every 10 minutes to keep one
  instance warm ($0, one new always-on resource); (c) leave it. Lean: (a). Either fix needs a
  deploy and a test from Discord. Asked 2026-12-23. [read at 3d0e6f9]
- **First live boot after the 2026-12-23 changes: check them on the VM.** None of these has run
  on a VM yet; each was verified against stubs. The idle check and admin panel leaving a running
  shutdown alone (`3138b4a`); the shutdown's push retry and power-off (`3b69d6b`); no password in
  `/var/log/baroboys/*.log` after a boot and a shutdown (`e0d7e5c`; `nginx/refresh.sh` was checked
  by reading only); `game-refresh` at 900 seconds. Owner: baroboys:claude at the next session
  with a VM up (execution): grep the logs for the password, and read `game_shutdown.log` for
  "Save pushed to origin". Two one-line changes ride the same boot: `make admin-logs-<GAME>` and
  `docs/usage/troubleshooting.md` read `journalctl`, but these units log to files
  (`StandardOutput=append:`), so the journal holds only systemd's own lines; and Flask binds
  `0.0.0.0:5000` where `127.0.0.1` is all Nginx needs. [read at 3d0e6f9]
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
  loses "Git as backup" simplicity. Measured 2026-12-23: the pack is 728 MiB, and
  `make clean-git` no longer shrinks what grows. `bfg_pre_cleanup.sh` matches
  `AutoSave_.*\.save\.gz` but not Valheim's `worlds_local/` files or VRising's raw `.save`
  files, while its `\.json$|\.xml$` patterns match every JSON and XML file by basename (HEAD is
  protected, their history is not). [read at 3d0e6f9]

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
