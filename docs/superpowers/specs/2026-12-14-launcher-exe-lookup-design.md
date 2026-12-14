# Launcher Bare-Executable Lookup Design

**Status:** Approved (short design for a small change)
**Date:** 2026-12-14

## Intent & Why

Running an installed Windows app or game inside a `WINEPREFIX` currently requires typing its full path (e.g. `WINEPREFIX=~/Games/wingames wine "$HOME/Games/wingames/drive_c/Program Files (x86)/Steam/steam.exe"`), because Wine only searches the current working directory and `C:\windows\system32`. Users expect `wine steam.exe` or `wine fallout76.exe` to find and launch executables installed in their active prefix automatically.

In addition, `README.md` only documents symlinking `wine` onto `PATH`, leaving `wineserver` missing for tools like `winetricks` and direct `wineserver` invocations outside `Wine.app`'s Terminal.

## Goals, Non-Goals & Anti-Goals

- **Goals:**
  - Let `wine <name>.exe` and `wine <name>` (e.g. `wine steam.exe`, `wine fallout76.exe`, `wine steam`) find and launch uniquely matching executables inside `$WINEPREFIX/drive_c` (defaulting to `$HOME/.wine`).
  - Set the working directory to the matched executable's install directory before launching so games find their local config and data files.
  - Document symlinking `wineserver` alongside `wine` in `README.md`.
- **Non-Goals:**
  - Managing or overriding `WINEPREFIX` defaults (handled by the user's shell environment).
  - Creating macOS `.app` wrappers or Spotlight entries.
- **Anti-Goals:**
  - Never intercept or alter behavior for Wine builtins (`winecfg`, `cmd.exe`, `reg`, `notepad`, `wineboot`, etc.), flags (`--version`), paths (`/`, `\`, `:`), files in the current directory, or nonexistent executables (0 matches must pass through to Wine unchanged).
  - Never silently pick an arbitrary executable when multiple matches exist.

## Approaches Considered

1. **Bare-name lookup in `scripts/launcher/wine` (Picked):** Search the active prefix's `drive_c` (excluding `windows/`) when given a bare executable name that isn't local or a Wine builtin. Works automatically for every installed app and game with zero per-game setup, and sets the game's working directory.
2. **Prefix Windows `PATH` registry entries (Rejected):** Requires manual setup for every new game folder and does not change the working directory to the game's folder.
3. **Per-app shell scripts/aliases (Rejected):** Requires manual setup per app and doesn't make `wine <exe>` itself work.

## Constraints

- Bash 3.2 compatible (macOS `/bin/bash` is Bash 3.2 — no `mapfile`/`readarray`, no `${var,,}`, no associative arrays).
- Must pass `shellcheck -x`.
- Must handle spaces, parentheses, and special characters in bundle paths, prefix paths, and executable arguments.
- Search must remain fast (<100 ms on a typical game prefix) by skipping `drive_c/windows` and capping search depth at 6 from `drive_c`.

## Design

1. **`scripts/launcher/wine`:**
   - Before `exec "$WINE_ROOT/bin/wine" "$@"`, check whether `$1` qualifies for prefix lookup:
     - Not empty, does not start with `-`, and contains none of `/`, `\`, `:`.
     - Not an existing file in the current working directory (`[ ! -f "$1" ]`).
     - Normalize lookup target: if `$1` ends with `.exe` (case-insensitive), target is `$1`; else if `$1` has no `.`, target is `$1.exe`; otherwise skip lookup.
     - Skip lookup if `$1` or `$target` matches a Wine builtin in `$WINE_ROOT/bin`, `$WINE_ROOT/lib/wine/x86_64-windows`, `$WINE_ROOT/lib/wine/i386-windows`, or `$prefix/drive_c/windows{,/system32,/syswow64}` (case-insensitively).
   - If `$prefix/drive_c` exists (where `prefix="${WINEPREFIX:-$HOME/.wine}"`), search non-`windows` top-level entries of `$prefix/drive_c` up to depth 6 (depth 5 inside each top-level subdir, plus top-level files) for `-type f -iname "$target"` using NUL-delimited output (`-print0`).
   - **1 match:** `cd "$(dirname "$match")"` and `exec "$WINE_ROOT/bin/wine" "$match" "${@:2}"`.
   - **2+ matches:** print an error listing all matching paths to stderr and `exit 1`.
   - **0 matches:** fall through to `exec "$WINE_ROOT/bin/wine" "$@"` unchanged.
2. **`README.md`:**
   - Add the `wineserver` symlink command next to the `wine` symlink command in the `Use` section, and note that `wine` resolves bare `.exe` names installed in the active prefix.
3. **Tests (`tests/test_bundle.sh`):**
   - Unit tests covering single match (case-insensitive, with and without `.exe`, CWD changed to exe dir, extra args preserved), builtins untouched (CWD not changed), local file in CWD preferred, multiple matches erroring with exit 1, and 0 matches / missing prefix falling through cleanly.
