#!/bin/bash
set -uo pipefail
TESTS_DIR="$(cd "$(dirname "$0")" && pwd -P)"
# shellcheck source=tests/assert.sh
. "$TESTS_DIR/assert.sh"
# shellcheck source=scripts/make-bundle.sh
. "$TESTS_DIR/../scripts/make-bundle.sh" || { echo "FAIL - cannot source make-bundle.sh"; exit 1; }

TMP=$(mktemp -d)
trap 'rm -rf "$TMP"' EXIT
echo 'int f(void) { return 1; }' > "$TMP/f.c"

# find_foreign_paths flags a Homebrew rpath
BAD="$TMP/Bad App.app"
mkdir -p "$BAD/Contents/Resources/wine/lib"
clang -arch x86_64 -dynamiclib -Wl,-rpath,/opt/homebrew/lib -install_name @rpath/libbad.dylib \
    -o "$BAD/Contents/Resources/wine/lib/libbad.dylib" "$TMP/f.c"
out=$(find_foreign_paths "$BAD"); rc=$?
assert_eq 1 "$rc" "find_foreign_paths fails on a Homebrew rpath"
assert_contains "$out" "libbad.dylib" "offending file named"

# ...and passes a clean one
GOOD="$TMP/Good App.app"
mkdir -p "$GOOD/Contents/Resources/wine/lib"
clang -arch x86_64 -dynamiclib -install_name @rpath/libgood.dylib \
    -o "$GOOD/Contents/Resources/wine/lib/libgood.dylib" "$TMP/f.c"
find_foreign_paths "$GOOD" >/dev/null; rc=$?
assert_eq 0 "$rc" "find_foreign_paths passes a clean app"

# strip_pe_debug removes debug info from both PE architectures
PE="$TMP/pe-root"
mkdir -p "$PE/lib/wine/x86_64-windows" "$PE/lib/wine/i386-windows"
x86_64-w64-mingw32-gcc -g -shared -o "$PE/lib/wine/x86_64-windows/f.dll" "$TMP/f.c"
i686-w64-mingw32-gcc -g -shared -o "$PE/lib/wine/i386-windows/f.dll" "$TMP/f.c"
assert_contains "$(x86_64-w64-mingw32-objdump -h "$PE/lib/wine/x86_64-windows/f.dll")" ".debug_info" "test DLL starts with debug info"
strip_pe_debug "$PE"
for a in x86_64 i386; do
    out=$(x86_64-w64-mingw32-objdump -h "$PE/lib/wine/$a-windows/f.dll" 2>&1)
    assert_eq 0 "$(echo "$out" | grep -c '\.debug_')" "$a DLL has no debug sections"
done

# launcher resolves its own location at run time (moved, renamed, spaces)
FAKE="$TMP/My Apps/Wine Devel.app"
mkdir -p "$FAKE/Contents/MacOS" "$FAKE/Contents/Resources/wine/bin"
cp "$TESTS_DIR/../scripts/launcher/wine" "$FAKE/Contents/MacOS/wine"
# shellcheck disable=SC2016  # expanded by the fake wine, not here
printf '#!/bin/bash\necho "root=$WINE_ROOT args=$*"\n' > "$FAKE/Contents/Resources/wine/bin/wine"
chmod +x "$FAKE/Contents/MacOS/wine" "$FAKE/Contents/Resources/wine/bin/wine"
out=$(env -i HOME="$HOME" PATH=/usr/bin:/bin "$FAKE/Contents/MacOS/wine" --version "a b")
assert_eq "root=$(cd "$FAKE" && pwd -P)/Contents/Resources/wine args=--version a b" "$out" \
    "launcher finds its own bundle and passes args through"

# launcher still finds its bundle when started through a symlink (e.g. /usr/local/bin/wine)
mkdir -p "$TMP/bin"
ln -s "$FAKE/Contents/MacOS/wine" "$TMP/bin/wine"
out=$(env -i HOME="$HOME" PATH=/usr/bin:/bin "$TMP/bin/wine" --version)
assert_eq "root=$(cd "$FAKE" && pwd -P)/Contents/Resources/wine args=--version" "$out" \
    "launcher works through a symlink"

# wine-shell.command exports WINE, WINE_BIN, WINESERVER, and WINESERVER_BIN for winetricks
cp "$TESTS_DIR/../scripts/launcher/wine-shell.command" "$FAKE/Contents/Resources/wine-shell.command"
chmod +x "$FAKE/Contents/Resources/wine-shell.command"
cat <<'EOF' > "$TMP/fake-shell"
#!/bin/bash
printf 'WINE=%s\nWINE_BIN=%s\nWINESERVER=%s\nWINESERVER_BIN=%s\n' \
    "$WINE" "$WINE_BIN" "$WINESERVER" "$WINESERVER_BIN"
EOF
chmod +x "$TMP/fake-shell"
FAKE_REAL="$(cd "$FAKE" && pwd -P)"
out=$(env -i HOME="$HOME" PATH=/usr/bin:/bin SHELL="$TMP/fake-shell" "$FAKE/Contents/Resources/wine-shell.command")
assert_contains "$out" "WINE=$FAKE_REAL/Contents/MacOS/wine" "wine-shell exports WINE launcher"
assert_contains "$out" "WINE_BIN=$FAKE_REAL/Contents/Resources/wine/bin/wine" "wine-shell exports WINE_BIN Mach-O"
assert_contains "$out" "WINESERVER=$FAKE_REAL/Contents/Resources/wine/bin/wineserver" "wine-shell exports WINESERVER"
assert_contains "$out" "WINESERVER_BIN=$FAKE_REAL/Contents/Resources/wine/bin/wineserver" "wine-shell exports WINESERVER_BIN"

# launcher resolves bare executable names in the active WINEPREFIX
LOOKUP="$TMP/My Apps/Lookup Wine.app"
mkdir -p "$LOOKUP/Contents/MacOS" \
    "$LOOKUP/Contents/Resources/wine/bin" \
    "$LOOKUP/Contents/Resources/wine/lib/wine/x86_64-windows"
cp "$TESTS_DIR/../scripts/launcher/wine" "$LOOKUP/Contents/MacOS/wine"
cat <<'EOF' > "$LOOKUP/Contents/Resources/wine/bin/wine"
#!/bin/bash
printf 'pwd=%s\n' "$(pwd -P)"
for a in "$@"; do
    printf 'arg=<%s>\n' "$a"
done
EOF
chmod +x "$LOOKUP/Contents/MacOS/wine" "$LOOKUP/Contents/Resources/wine/bin/wine"
ln -s wine "$LOOKUP/Contents/Resources/wine/bin/winecfg"
: > "$LOOKUP/Contents/Resources/wine/lib/wine/x86_64-windows/cmd.exe"

PFX="$TMP/My Prefix"
mkdir -p \
    "$PFX/drive_c/windows/system32" \
    "$PFX/drive_c/Program Files (x86)/Steam/steamapps/common/Fallout76" \
    "$PFX/drive_c/Program Files/GameA" \
    "$PFX/drive_c/Program Files/GameB"
: > "$PFX/drive_c/Program Files (x86)/Steam/steam.exe"
: > "$PFX/drive_c/Program Files (x86)/Steam/steamapps/common/Fallout76/Fallout76.exe"
: > "$PFX/drive_c/Program Files/GameA/winecfg.exe"
: > "$PFX/drive_c/Program Files/GameA/launcher.exe"
: > "$PFX/drive_c/Program Files/GameB/launcher.exe"
PFX_REAL="$(cd "$PFX" && pwd -P)"
CALLER_DIR="$TMP/caller"
mkdir -p "$CALLER_DIR"
CALLER_REAL="$(cd "$CALLER_DIR" && pwd -P)"

# 1. Single match with .exe (case-insensitive) changes CWD and preserves args with spaces
out=$(cd "$CALLER_DIR" && env -i HOME="$HOME" PATH=/usr/bin:/bin WINEPREFIX="$PFX" \
    "$LOOKUP/Contents/MacOS/wine" fallout76.exe -fullscreen "a b")
assert_contains "$out" "pwd=$PFX_REAL/drive_c/Program Files (x86)/Steam/steamapps/common/Fallout76" \
    "lookup changes CWD to matched exe directory"
assert_contains "$out" "arg=<$PFX_REAL/drive_c/Program Files (x86)/Steam/steamapps/common/Fallout76/Fallout76.exe>" \
    "lookup resolves bare .exe case-insensitively"
assert_contains "$out" "arg=<-fullscreen>" "lookup passes flag arg"
assert_contains "$out" "arg=<a b>" "lookup preserves arg with spaces"

# 2. Single match without .exe suffix
out=$(cd "$CALLER_DIR" && env -i HOME="$HOME" PATH=/usr/bin:/bin WINEPREFIX="$PFX" \
    "$LOOKUP/Contents/MacOS/wine" steam)
assert_contains "$out" "pwd=$PFX_REAL/drive_c/Program Files (x86)/Steam" \
    "lookup without .exe changes CWD to Steam dir"
assert_contains "$out" "arg=<$PFX_REAL/drive_c/Program Files (x86)/Steam/steam.exe>" \
    "lookup resolves bare name without .exe"

# 3. Wine builtins stay untouched (even with decoy in Program Files)
out=$(cd "$CALLER_DIR" && env -i HOME="$HOME" PATH=/usr/bin:/bin WINEPREFIX="$PFX" \
    "$LOOKUP/Contents/MacOS/wine" cmd.exe /c echo hi)
assert_contains "$out" "pwd=$CALLER_REAL" "builtin cmd.exe keeps caller CWD"
assert_contains "$out" "arg=<cmd.exe>" "builtin cmd.exe passed verbatim"
out=$(cd "$CALLER_DIR" && env -i HOME="$HOME" PATH=/usr/bin:/bin WINEPREFIX="$PFX" \
    "$LOOKUP/Contents/MacOS/wine" winecfg)
assert_contains "$out" "pwd=$CALLER_REAL" "builtin winecfg keeps caller CWD despite decoy"
assert_contains "$out" "arg=<winecfg>" "builtin winecfg passed verbatim"

# 4. File in CWD takes precedence over prefix match (with or without .exe)
LOCAL_DIR="$TMP/local-cwd"
mkdir -p "$LOCAL_DIR"
LOCAL_REAL="$(cd "$LOCAL_DIR" && pwd -P)"
: > "$LOCAL_DIR/steam.exe"
out=$(cd "$LOCAL_DIR" && env -i HOME="$HOME" PATH=/usr/bin:/bin WINEPREFIX="$PFX" \
    "$LOOKUP/Contents/MacOS/wine" steam.exe)
assert_contains "$out" "pwd=$LOCAL_REAL" "local file in CWD keeps caller CWD"
assert_contains "$out" "arg=<steam.exe>" "local file in CWD is not overridden by prefix"
out=$(cd "$LOCAL_DIR" && env -i HOME="$HOME" PATH=/usr/bin:/bin WINEPREFIX="$PFX" \
    "$LOOKUP/Contents/MacOS/wine" steam)
assert_contains "$out" "pwd=$LOCAL_REAL" "local .exe in CWD wins for bare name without .exe"
assert_contains "$out" "arg=<steam>" "bare name with local .exe in CWD passed verbatim"

# 4b. Symlinked top-level directory inside drive_c is searched
EXT_GAMES="$TMP/ExternalGames"
mkdir -p "$EXT_GAMES/Sub"
: > "$EXT_GAMES/Sub/ExtGame.exe"
ln -s "$EXT_GAMES" "$PFX/drive_c/Games"
EXT_REAL="$(cd "$EXT_GAMES" && pwd -P)"
out=$(cd "$CALLER_DIR" && env -i HOME="$HOME" PATH=/usr/bin:/bin WINEPREFIX="$PFX" \
    "$LOOKUP/Contents/MacOS/wine" extgame)
assert_contains "$out" "pwd=$EXT_REAL/Sub" "symlinked top-level drive_c dir changes CWD"
assert_contains "$out" "arg=<$PFX_REAL/drive_c/Games/Sub/ExtGame.exe>" \
    "symlinked top-level drive_c dir resolves executable"

# 5. Multiple matches exit 1 and list all matches without invoking wine
out=$(cd "$CALLER_DIR" && env -i HOME="$HOME" PATH=/usr/bin:/bin WINEPREFIX="$PFX" \
    "$LOOKUP/Contents/MacOS/wine" launcher.exe 2>&1); rc=$?
assert_eq 1 "$rc" "ambiguous lookup exits 1"
assert_contains "$out" "GameA/launcher.exe" "ambiguous error lists first match"
assert_contains "$out" "GameB/launcher.exe" "ambiguous error lists second match"

# 6. Zero matches, nonexistent WINEPREFIX, and unset HOME fall through cleanly
out=$(cd "$CALLER_DIR" && env -i HOME="$HOME" PATH=/usr/bin:/bin WINEPREFIX="$PFX" \
    "$LOOKUP/Contents/MacOS/wine" missing.exe 2>&1); rc=$?
assert_eq 0 "$rc" "missing exe falls through to wine"
assert_contains "$out" "pwd=$CALLER_REAL" "missing exe keeps caller CWD"
assert_contains "$out" "arg=<missing.exe>" "missing exe passed verbatim"
out=$(cd "$CALLER_DIR" && env -i HOME="$HOME" PATH=/usr/bin:/bin WINEPREFIX="$TMP/no-such-prefix" \
    "$LOOKUP/Contents/MacOS/wine" wineboot 2>&1); rc=$?
assert_eq 0 "$rc" "nonexistent prefix falls through cleanly"
assert_contains "$out" "arg=<wineboot>" "nonexistent prefix passes arg verbatim"
out=$(cd "$CALLER_DIR" && env -i PATH=/usr/bin:/bin \
    "$LOOKUP/Contents/MacOS/wine" --version 2>&1); rc=$?
assert_eq 0 "$rc" "unset HOME and WINEPREFIX does not crash on flags"
assert_contains "$out" "arg=<--version>" "unset HOME passes --version verbatim"

# integration: real bundle from Task 4's stage
if [ "${BUNDLE_IT:-}" = 1 ]; then
    if ! app=$("$TESTS_DIR/../scripts/make-bundle.sh" wine-11.22 "$WORK_DIR/stage/wine-11.22" 2>"$TMP/bundle.log" | tail -1); then
        tail -40 "$TMP/bundle.log"; echo "FAIL - make-bundle.sh"; exit 1
    fi
    assert_eq "$DIST_DIR/Wine-11.22.app" "$app" "app path printed last"
    find_foreign_paths "$app"; rc=$?
    assert_eq 0 "$rc" "no foreign paths in the app"
    codesign --verify --deep --strict "$app"; rc=$?
    assert_eq 0 "$rc" "codesign verifies"
    assert_eq 0 "$(x86_64-w64-mingw32-objdump -h "$app/Contents/Resources/wine/lib/wine/x86_64-windows/kernel32.dll" | grep -c '\.debug_')" \
        "bundled kernel32.dll has no debug sections"
    assert_eq 11.22 "$(plutil -extract CFBundleShortVersionString raw "$app/Contents/Info.plist")" "version in Info.plist"
    MOVED="$TMP/My Apps/Wine Devel.app"
    rm -rf "$MOVED"
    cp -R "$app" "$MOVED"
    out=$(env -i HOME="$HOME" PATH=/usr/bin:/bin "$MOVED/Contents/MacOS/wine" --version 2>&1)
    assert_eq wine-11.22 "$out" "moved and renamed app runs wine --version"
fi

finish_tests
