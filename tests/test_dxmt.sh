#!/bin/bash
set -uo pipefail
TESTS_DIR="$(cd "$(dirname "$0")" && pwd -P)"
# shellcheck source=tests/assert.sh
. "$TESTS_DIR/assert.sh"
# shellcheck source=scripts/install-dxmt.sh
. "$TESTS_DIR/../scripts/install-dxmt.sh" || { echo "FAIL - cannot source install-dxmt.sh"; exit 1; }

TMP=$(mktemp -d)
trap 'rm -rf "$TMP"' EXIT
PREFIX="$TMP/my prefix"
APP="$TMP/Wine-11.22.app"
WINE_ROOT="$APP/Contents/Resources/wine"

# check_prefix rejects a directory that is not a booted prefix
mkdir -p "$PREFIX"
err=$( (check_prefix "$PREFIX") 2>&1 ); rc=$?
assert_eq 1 "$rc" "check_prefix rejects an empty directory"
assert_contains "$err" "wineboot" "rejection says how to create the prefix"
mkdir -p "$PREFIX/drive_c/windows/system32" "$PREFIX/drive_c/windows/syswow64"
( check_prefix "$PREFIX" ) 2>/dev/null; rc=$?
assert_eq 0 "$rc" "check_prefix accepts a booted prefix"

# resolve_wine_root handles app launcher and symlinks
mkdir -p "$APP/Contents/MacOS" \
    "$WINE_ROOT/lib/wine/x86_64-unix" \
    "$WINE_ROOT/lib/wine/x86_64-windows" \
    "$WINE_ROOT/lib/wine/i386-windows"
touch "$APP/Contents/MacOS/wine"
ln -s "$APP/Contents/MacOS/wine" "$TMP/wine-link"
got=$(resolve_wine_root "$TMP/wine-link")
assert_eq "$(cd "$WINE_ROOT" && pwd -P)" "$got" "resolve_wine_root follows symlink to app Resources/wine"

# seed original Wine DLLs
for dll in d3d10core d3d11 dxgi; do
    echo "orig64 $dll" > "$WINE_ROOT/lib/wine/x86_64-windows/$dll.dll"
    echo "orig32 $dll" > "$WINE_ROOT/lib/wine/i386-windows/$dll.dll"
done

# build fake DXMT release archive
REL="$TMP/rel/v0.81"
mkdir -p "$REL/x86_64-unix" "$REL/x86_64-windows" "$REL/i386-windows"
echo "dxmt-so" > "$REL/x86_64-unix/winemetal.so"
for dll in d3d10core d3d11 dxgi winemetal; do
    echo "dxmt64 $dll" > "$REL/x86_64-windows/$dll.dll"
    echo "dxmt32 $dll" > "$REL/i386-windows/$dll.dll"
done
for dll in nvapi64 nvngx; do
    echo "dxmt64 $dll" > "$REL/x86_64-windows/$dll.dll"
done
tar -czf "$TMP/dxmt.tar.gz" -C "$TMP/rel" v0.81

# stub sign_macho for plain test files
sign_macho() { echo "signed:$1" >> "$TMP/signed"; }

( copy_dxmt "$TMP/dxmt.tar.gz" "$WINE_ROOT" "$PREFIX" ) 2>/dev/null; rc=$?
assert_eq 0 "$rc" "copy_dxmt succeeds"
assert_eq "dxmt-so" "$(cat "$WINE_ROOT/lib/wine/x86_64-unix/winemetal.so")" "winemetal.so installed in x86_64-unix"
assert_eq "signed:$WINE_ROOT/lib/wine/x86_64-unix/winemetal.so" "$(cat "$TMP/signed")" "winemetal.so is signed"
assert_eq "dxmt64 d3d11" "$(cat "$WINE_ROOT/lib/wine/x86_64-windows/d3d11.dll")" "64-bit d3d11 in Wine app"
assert_eq "dxmt64 d3d11" "$(cat "$PREFIX/drive_c/windows/system32/d3d11.dll")" "64-bit d3d11 in system32"
assert_eq "dxmt32 dxgi" "$(cat "$WINE_ROOT/lib/wine/i386-windows/dxgi.dll")" "32-bit dxgi in Wine app"
assert_eq "dxmt32 winemetal" "$(cat "$PREFIX/drive_c/windows/syswow64/winemetal.dll")" "32-bit winemetal in syswow64"
assert_eq "dxmt64 nvapi64" "$(cat "$PREFIX/drive_c/windows/system32/nvapi64.dll")" "64-bit nvapi64 in system32"
assert_eq "orig64 dxgi" "$(cat "$WINE_ROOT/lib/wine/.dxmt-backup/x86_64-windows/dxgi.dll")" "original Wine dxgi backed up"

# re-running copy_dxmt preserves the original Wine backup (idempotent)
( copy_dxmt "$TMP/dxmt.tar.gz" "$WINE_ROOT" "$PREFIX" ) 2>/dev/null; rc=$?
assert_eq 0 "$rc" "re-running copy_dxmt succeeds"
assert_eq "orig64 dxgi" "$(cat "$WINE_ROOT/lib/wine/.dxmt-backup/x86_64-windows/dxgi.dll")" "re-install keeps original Wine backup"

# set_overrides sets all DXMT DLLs to builtin
run_wine() { echo "$1|${*:2}" >> "$TMP/calls"; }
( set_overrides "$PREFIX" ) 2>/dev/null
assert_eq 4 "$(grep -c "^$PREFIX|reg add .*DllOverrides /v \(d3d10core\|d3d11\|dxgi\|winemetal\) /t REG_SZ /d builtin /f$" "$TMP/calls")" "overrides set to builtin for all 4 DLLs"

# uninstall_dxmt restores Wine originals, removes DXMT files, and deletes overrides
: > "$TMP/calls"
( uninstall_dxmt "$WINE_ROOT" "$PREFIX" ) 2>/dev/null; rc=$?
assert_eq 0 "$rc" "uninstall_dxmt succeeds"
assert_eq "orig64 dxgi" "$(cat "$WINE_ROOT/lib/wine/x86_64-windows/dxgi.dll")" "original 64-bit dxgi restored in app"
assert_eq "orig32 d3d11" "$(cat "$PREFIX/drive_c/windows/syswow64/d3d11.dll")" "original 32-bit d3d11 restored in syswow64"
assert_eq 0 "$( [ -e "$WINE_ROOT/lib/wine/x86_64-unix/winemetal.so" ] && echo 1 || echo 0 )" "winemetal.so removed"
assert_eq 0 "$( [ -e "$PREFIX/drive_c/windows/system32/winemetal.dll" ] && echo 1 || echo 0 )" "winemetal.dll removed from system32"
assert_eq 0 "$( [ -e "$PREFIX/drive_c/windows/system32/nvapi64.dll" ] && echo 1 || echo 0 )" "nvapi64.dll removed from system32"
assert_eq 0 "$( [ -d "$WINE_ROOT/lib/wine/.dxmt-backup" ] && echo 1 || echo 0 )" "backup directory cleaned up"
assert_eq 4 "$(grep -c "^$PREFIX|reg delete .*DllOverrides /v \(d3d10core\|d3d11\|dxgi\|winemetal\) /f$" "$TMP/calls")" "overrides deleted for all 4 DLLs"

# copy_dxmt fails on an incomplete release
rm "$REL/i386-windows/dxgi.dll"
tar -czf "$TMP/broken.tar.gz" -C "$TMP/rel" v0.81
err=$( (copy_dxmt "$TMP/broken.tar.gz" "$WINE_ROOT" "$PREFIX") 2>&1 ); rc=$?
assert_eq 1 "$rc" "copy_dxmt fails on an incomplete release"
assert_contains "$err" "dxgi.dll missing" "missing DLL named"

finish_tests
