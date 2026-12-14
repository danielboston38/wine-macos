# Launcher Bare-Executable Lookup Implementation Plan

> **For agentic workers:** REQUIRED SUB-SKILL: Use superpowers:subagent-driven-development (recommended) or superpowers:executing-plans to implement this plan task-by-task. Steps use checkbox (`- [ ]`) syntax for tracking.

**Goal:** Resolve bare executable names (e.g. `wine steam.exe`, `wine fallout76`) inside the active `WINEPREFIX`'s `drive_c` from `scripts/launcher/wine`, and document symlinking `wineserver` in `README.md`.

**Architecture:** Add a self-contained Bash 3.2-compatible helper function in `scripts/launcher/wine` that checks whether `$1` is a bare, non-local, non-builtin executable name, searches non-`windows` paths under `$WINEPREFIX/drive_c` up to depth 6 using NUL-delimited `find`, and `cd`s into the matched executable's directory on a unique match. Cover every case with unit tests in `tests/test_bundle.sh` and update `README.md`.

**Tech Stack:** macOS Bash 3.2 (`/bin/bash`), `find`, `shellcheck`, existing shell test harness (`tests/assert.sh`, `tests/test_bundle.sh`).

**Spec:** `docs/superpowers/specs/2026-12-14-launcher-exe-lookup-design.md`

## Global Constraints

- Bash 3.2 compatible (`/bin/bash` on macOS: no `mapfile`/`readarray`, no `${var,,}`, no `declare -A`).
- Must pass `shellcheck -x` with zero warnings.
- Must handle spaces and parentheses in app bundle paths, `WINEPREFIX` paths, executable paths, and extra arguments.
- Search depth capped at 6 from `drive_c`, skipping `drive_c/windows` (case-insensitively).
- 0 matches must fall through to `"$WINE_ROOT/bin/wine" "$@"` with no extra output or directory change.
- Multiple matches must print all matches to stderr and exit 1 without launching Wine.

## Review Focus

- **Spaces, parentheses, and extra args:** `Program Files (x86)/Steam/steam.exe` invoked with extra arguments containing spaces (e.g. `wine steam.exe -arg "hello world"`) must preserve every argument and `cd` into the Steam folder.
- **Wine builtins and system tools:** `wine winecfg`, `wine cmd.exe /c echo hi`, and `wine reg add ...` must never trigger `drive_c` search or change CWD, even when a prefix exists or has a similarly named file in `Program Files`.
- **File already in CWD:** When `./game.exe` exists in the current directory and another `game.exe` exists in `Program Files`, `wine game.exe` must pass `game.exe` straight to Wine without `cd`ing into `Program Files`.
- **Nonexistent prefix / first boot:** Running `WINEPREFIX=/nonexistent/prefix wine wineboot` or `wine missing.exe` when `drive_c` does not exist yet must fall through cleanly to Wine with exit 0 from the mock binary and no `find` errors on stderr.
- **Ambiguous matches across folders:** When two games install `launcher.exe` in different directories under `drive_c`, `wine launcher.exe` must exit 1, print both paths to stderr, and not invoke Wine.

---

### Task 1: Add bare-executable prefix lookup to `scripts/launcher/wine`

**Files:**
- Modify: `scripts/launcher/wine`
- Test: `tests/test_bundle.sh`

**Interfaces:**
- Consumes: `WINE_ROOT` (set by `scripts/launcher/wine`), `WINEPREFIX` (optional env var, defaults to `$HOME/.wine`).
- Produces: Internal helpers `is_wine_builtin <name> <target> <prefix>` and `resolve_prefix_exe <arg> <prefix>` in `scripts/launcher/wine` (sets `RESOLVED_EXE` on a unique match; returns 0 when resolved, 1 when skipped/not found, 2 on ambiguous multiple matches after printing paths to stderr).

- [ ] **Step 1: Write failing unit tests in `tests/test_bundle.sh`**

Add a test block after the `wine-shell.command` tests in `tests/test_bundle.sh` using `$FAKE` (updating the fake `wine` binary in a separate test bundle or printing `pwd=$PWD args=$*` from a dedicated fake app `$TMP/My Apps/Lookup Wine.app` with fake `$WINE_ROOT/bin/winecfg` and `$WINE_ROOT/lib/wine/x86_64-windows/cmd.exe`). Assert:
1. Single match with `.exe` (case-insensitive): `WINEPREFIX="$PFX" "$LOOKUP_APP/Contents/MacOS/wine" fallout76.exe -fullscreen "a b"` runs with `pwd=$PFX_REAL/drive_c/Program Files (x86)/Steam/steamapps/common/Fallout76` and args `"$PFX_REAL/drive_c/Program Files (x86)/Steam/steamapps/common/Fallout76/Fallout76.exe" -fullscreen "a b"`.
2. Single match without `.exe`: `WINEPREFIX="$PFX" "$LOOKUP_APP/Contents/MacOS/wine" steam` resolves to `Program Files (x86)/Steam/steam.exe` and sets `pwd` to `.../Steam`.
3. Wine builtin untouched: `WINEPREFIX="$PFX" "$LOOKUP_APP/Contents/MacOS/wine" cmd.exe /c echo hi` and `winecfg` pass original args unchanged and keep caller's `pwd` (even if a decoy `winecfg.exe` exists under `Program Files`).
4. Local file in CWD takes precedence: running from a dir containing `./steam.exe` passes `steam.exe` unchanged and keeps caller's `pwd`.
5. Multiple matches fail loudly: two `launcher.exe` files in different subdirs cause exit code `1`, stderr mentions both paths, and fake `wine` is not invoked.
6. Zero matches and nonexistent `WINEPREFIX`: `wine missing.exe` and `WINEPREFIX="$TMP/no-such-prefix" wine wineboot` pass original args unchanged, keep caller's `pwd`, and emit no stderr errors.

- [ ] **Step 2: Run tests to verify they fail**

Run: `./tests/test_bundle.sh`
Expected: Existing 12 assertions pass; new lookup assertions FAIL.

- [ ] **Step 3: Implement bare-executable lookup in `scripts/launcher/wine`**

In `scripts/launcher/wine` (keeping Bash 3.2 compatibility):
- Add `is_wine_builtin()`: checks `$WINE_ROOT/bin/<name>` / `<target>`, `$WINE_ROOT/lib/wine/{x86_64,i386}-windows/<target>` (case-insensitive via `find ... -maxdepth 1 -iname`), and `$prefix/drive_c/windows{,/system32,/syswow64}` (case-insensitive via `find ... -maxdepth 1 -iname`).
- Add `resolve_prefix_exe()`:
  - Return 1 immediately if `$1` is empty, starts with `-`, contains `/`, `\`, or `:`, or `[ -f "$1" ]`.
  - Compute `target`: if `$1` matches `*.[Ee][Xx][Ee]`, `target=$1`; else if `$1` has no `.`, `target="$1.exe"`; else return 1.
  - If `is_wine_builtin "$1" "$target" "$prefix"`, return 1.
  - If `[ ! -d "$prefix/drive_c" ]`, return 1.
  - Collect matches into a Bash array `matches=()`: check top-level files of `$prefix/drive_c` and run `find` (`-maxdepth 5 -type f -iname "$target" -print0`) on every top-level directory of `$prefix/drive_c` whose lowercased basename (`tr '[:upper:]' '[:lower:]'`) is not `windows`.
  - If `${#matches[@]} -eq 1`: set `RESOLVED_EXE="${matches[0]}"` and return 0.
  - If `${#matches[@]} -gt 1`: print `"wine: multiple executables match '$1':"` and each path to stderr and return 2.
  - Otherwise return 1.
- In the `if [ $# -gt 0 ]; then` block: invoke `resolve_prefix_exe "$1" "${WINEPREFIX:-$HOME/.wine}"` (guarded against `set -e` using `rc=0; resolve_prefix_exe ... || rc=$?`).
  - `rc=0`: `cd "$(dirname "$RESOLVED_EXE")"` and `exec "$WINE_ROOT/bin/wine" "$RESOLVED_EXE" "${@:2}"`.
  - `rc=2`: `exit 1`.
  - `rc=1`: `exec "$WINE_ROOT/bin/wine" "$@"`.

- [ ] **Step 4: Run tests and `shellcheck` to verify pass**

Run: `./tests/test_bundle.sh && shellcheck -x scripts/launcher/wine scripts/launcher/wine-shell.command tests/test_bundle.sh`
Expected: All assertions pass (`ok - ...`) and `shellcheck -x` exits 0 with no output.

- [ ] **Step 5: Commit**

Commit `scripts/launcher/wine` and `tests/test_bundle.sh` (only if user wants commits; otherwise leave ready for review/commit).

---

### Task 2: Document `wineserver` symlink and bare-name lookup in `README.md`

**Files:**
- Modify: `README.md:65-75`

**Interfaces:**
- Consumes: `scripts/launcher/wine` behavior from Task 1, `/Applications/Wine-11.22.app/Contents/Resources/wine/bin/wineserver`.
- Produces: Updated `Use` instructions in `README.md`.

- [ ] **Step 1: Update `README.md` `Use` section**

Update lines 65–75 of `README.md` to:
- Show symlinking both `wine` and `wineserver` into `/usr/local/bin` (noting `wineserver` is needed by `winetricks` and direct `wineserver` commands outside `Wine.app`'s Terminal).
- Add one short sentence noting that bare executable names like `wine steam.exe` or `wine fallout76` are automatically looked up in the active `WINEPREFIX`'s `drive_c`.

- [ ] **Step 2: Verify `README.md` diff and full unit test suite**

Run: `git diff README.md && ./tests/test_bundle.sh && ./tests/test_dxvk.sh`
Expected: Clean concise diff in `README.md`; all bundle and DXVK unit tests pass.
