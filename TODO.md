# Backlog

---

## Active

### Near-term
- **[HUMAN-GATED 2026-12-23] Try `/status` in Discord after a quiet spell.** The fix for the
  first command failing is deployed (`0517a3c`: the reply goes out before the work is queued,
  the Google client imports are lazy, the service runs with `--no-cpu-throttling`). The cause was
  inferred from import timings, not observed (the request log held nothing from the last 45
  days), so only a real command after 15 or more idle minutes shows whether the reply now lands
  inside Discord's 3 seconds. Expected reply while no VM exists: "No game server is set up right
  now…". If it still fails cold, the next lever is a Cloud Scheduler ping of `/health` every 10
  minutes to keep one instance warm ($0, one new always-on resource). Asked 2026-12-23.
  [read at 0517a3c]
- **[HUMAN-GATED 2026-12-25] Delete the server's old account SSH key**, at
  https://github.com/settings/keys, the one with fingerprint
  `SHA256:Soem9KIMGz06A5KWBCYT+tettCi7lEKIHVphLULcVfc`. The server now has a repo-only deploy key
  (secret `github-deploy-key` version 5); it was tested from the Mini for pull, dry-run push and
  refusal on another repo. Then disable secret version 4, which still holds the old private key.
  Asked through bastion 2026-12-25. [read at 4210281]
- **First live boot after the 2026-12-23 changes: check them on the VM.** None of these has run
  on a VM yet; each was verified against stubs. The idle check and admin panel leaving a running
  shutdown alone (`3138b4a`); the shutdown's push retry and power-off (`3b69d6b`); no password in
  `/var/log/baroboys/*.log` after a boot and a shutdown (`e0d7e5c`; `nginx/refresh.sh` was checked
  by reading only); `game-refresh` at 900 seconds; the admin page's Copy
  buttons over plain HTTP, its offline state after a shutdown, and Valheim's join-code row
  (`f2f4e2f`; seen in Chrome against the dev server only). Owner: baroboys:claude at the next session
  with a VM up (execution): grep the logs for the password, and read `game_shutdown.log` for
  "Save pushed to origin", which is also the first real push with the new deploy key (the boot's
  pull is in `refresh_repo.log`). Two one-line changes ride the same boot: `make admin-logs-<GAME>` and
  `docs/usage/troubleshooting.md` read `journalctl`, but these units log to files
  (`StandardOutput=append:`), so the journal holds only systemd's own lines; and Flask binds
  `0.0.0.0:5000` where `127.0.0.1` is all Nginx needs. [read at f2f4e2f]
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

---

## Current reign — the 1st Day (mutable status field; replace wholesale at the next rotation)

**1st Day — live.** First of its line, set up 2026-12-25; no handover yet.
MODE: work from the Near-term list above.
SPOKES: none yet.
ERRORS: none yet.
STANDING-PRIORITY: none set.
CERTIFY: not yet run.
TRANSFER: the open items above, each in its own section.
SEAM: hand over when the successor has finished certify in both directions and nothing is half done (no image build, deploy or live server in progress).
