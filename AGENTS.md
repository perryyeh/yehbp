# YehBP maintenance notes

- Keep the README install command as a simple pipe: `curl -fsSL <install.sh> | sudo bash` (no process substitution or extra parameters).
- Versioning (format & `VERSION == APP_VERSION` sync, README numeric menu sync, and shell/Python syntax checks are enforced by `.github/workflows/ci.yml` and `tests/test_repository_consistency.py`):
  - Bump both `VERSION` and `APP_VERSION` only when a change affects YehBP behavior (including mixed changes); doc/comment-only edits (including `AGENTS.md`) do not bump.
  - Use local date `YYYY.MM.DD.NN`: increment `.NN` if already today, otherwise reset to `.01`.
  - When adding, removing, renumbering, renaming, reordering, or changing a user-facing menu item, update the README menu table in the same change.
- Put larger helper scripts/templates under `assets/<feature>/` and download/render them from `install.sh` instead of embedding large heredocs.
- Public repository: keep private homelab deployment differences, live IPs/paths, node-specific state, and operational notes in Obsidian, never here. Stale Obsidian/Hermes notes must not override repo-local code/docs for public behavior.
- Dockcheck:
  - Keep the separate manual image-check/update action alongside status/install/delete/component upgrade; do not reintroduce Watchtower menu entries.
  - Install Dockcheck directly from `https://raw.githubusercontent.com/mag37/dockcheck/main/dockcheck.sh` (no vendored fallback).
  - Manual image-check/update locates the install via systemd `ExecStart` on systemd hosts, or executable `_auto_update/docker-auto-update.sh` under discovered dockerapps directories on OpenWrt (prompt when multiple exist).
  - The auto-update wrapper must resolve config relative to its own directory, not hardcoded paths.
- Self-upgrade overwrites `/usr/local/bin/yehbp` without creating `.bak-*` files, and ignores remote versions not strictly greater than the local version.
- Docker app installers use replacement semantics: if the target app directory already exists under dockerapps, move/replace it consistently with other installers; do not silently merge or preserve state unless requested.
- Verify repo-only changes locally (`python3 -m unittest discover -s tests`); do not use `n350`, `r76s`, or other remote hosts for testing unless explicitly requested.
- Read `assets/iptv/AGENTS.md` before changing `assets/iptv/`; do not duplicate it here.
