# Known Issues

Known platform constraints intentionally not being addressed. Design decisions and non-obvious
gotchas live in `docs/architecture.md` and inline comments in the relevant files.

---

## Accepted / Won't Fix

These are known but intentionally not being addressed.

| Issue | File | Reason |
|-------|------|--------|
| `idle_check.sh` uses GNU `date -d` and `stat -c` (fails on macOS) | `scripts/services/idle_check/src/idle_check.sh` (`boot_unix=`, `IDLE_SINCE_ISO=`) | Production is Linux; local dev never runs idle_check |
| `bfg_cleanup.sh` requires bash 4+ and uses BSD `stat` | `scripts/tools/clean_git/bfg_cleanup.sh` (`mapfile`, `stat -f`) | macOS-only local tool; bash 4 installed via brew |
