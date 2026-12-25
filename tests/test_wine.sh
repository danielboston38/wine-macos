#!/bin/bash
set -uo pipefail
TESTS_DIR="$(cd "$(dirname "$0")" && pwd -P)"
# shellcheck source=tests/assert.sh
. "$TESTS_DIR/assert.sh"
# shellcheck source=scripts/build-wine.sh
. "$TESTS_DIR/../scripts/build-wine.sh" || { echo "FAIL - cannot source build-wine.sh"; exit 1; }

# validate_tag fails fast on an unknown tag
start=$(date +%s)
err=$( (validate_tag wine-11.99) 2>&1 ); rc=$?
assert_eq 1 "$rc" "validate_tag rejects wine-11.99"
assert_contains "$err" "unknown Wine tag" "unknown tag message"
assert_eq 1 "$([ $(( $(date +%s) - start )) -lt 5 ] && echo 1)" "rejection takes under 5 s"
( validate_tag wine-11.22 ) 2>/dev/null; rc=$?
assert_eq 0 "$rc" "validate_tag accepts wine-11.22"

# check_wine_config
( check_wine_config "$TESTS_DIR/fixtures/config_ok.h" ) 2>/dev/null; rc=$?
assert_eq 0 "$rc" "complete config.h passes"
err=$( (check_wine_config "$TESTS_DIR/fixtures/config_missing_gnutls.h") 2>&1 ); rc=$?
assert_eq 1 "$rc" "config.h without GnuTLS fails"
assert_contains "$err" "GnuTLS" "missing GnuTLS named"
err=$( (check_wine_config "$TESTS_DIR/fixtures/config_system_vulkan.h") 2>&1 ); rc=$?
assert_eq 1 "$rc" "config.h with a system Vulkan loader fails"
assert_contains "$err" "MoltenVK" "wrong Vulkan library named"

# check_wine_usb
( check_wine_usb "$TESTS_DIR/fixtures/config_usb_ok.log" ) 2>/dev/null; rc=$?
assert_eq 0 "$rc" "config.log with libusb passes"
err=$( (check_wine_usb "$TESTS_DIR/fixtures/config_usb_missing.log") 2>&1 ); rc=$?
assert_eq 1 "$rc" "config.log without libusb fails"
assert_contains "$err" "libusb" "missing libusb named"

# configure_wine forces the bundled MoltenVK over a system Vulkan loader
TMP_ARGS=$(mktemp -d)
run_x86() { printf '%s\n' "$@" > "$TMP_ARGS/args"; }
check_wine_config() { :; }
check_wine_usb() { :; }
mkdir -p "$TMP_ARGS/build"
( configure_wine "$TMP_ARGS/src" "$TMP_ARGS/build" "$TMP_ARGS/stage" ) 2>/dev/null
assert_eq 1 "$(grep -cx 'ac_cv_lib_soname_vulkan=' "$TMP_ARGS/args")" "configure skips the system Vulkan loader"
rm -rf "$TMP_ARGS"
unset -f run_x86 check_wine_config check_wine_usb
# shellcheck source=scripts/build-wine.sh
. "$TESTS_DIR/../scripts/build-wine.sh"

# configure_wine runs configure only when the build dir has no config.status
TMP=$(mktemp -d)
trap 'rm -rf "$TMP"' EXIT
run_x86() { echo "configure-ran" >> "$TMP/calls"; }
check_wine_config() { :; }
check_wine_usb() { :; }
mkdir -p "$TMP/build"
( configure_wine "$TMP/src" "$TMP/build" "$TMP/stage" ) 2>/dev/null
assert_eq 1 "$(grep -c configure-ran "$TMP/calls" 2>/dev/null)" "configure runs in a fresh build dir"
touch "$TMP/build/config.status"
( configure_wine "$TMP/src" "$TMP/build" "$TMP/stage" ) 2>/dev/null
assert_eq 1 "$(grep -c configure-ran "$TMP/calls")" "configure is skipped when config.status exists"
echo stale > "$TMP/build/deps-manifest.sha256"
( configure_wine "$TMP/src" "$TMP/build" "$TMP/stage" ) 2>/dev/null
assert_eq 2 "$(grep -c configure-ran "$TMP/calls")" "configure reruns when deps/manifest.sh changed"
unset -f run_x86 check_wine_config check_wine_usb
# shellcheck source=scripts/build-wine.sh
. "$TESTS_DIR/../scripts/build-wine.sh"

# apply_patches applies patches/*.patch once, in order, and fails loudly
TMP_P=$(mktemp -d)
git -C "$TMP_P" init -q src
printf 'a\n' > "$TMP_P/src/f"
git -C "$TMP_P/src" add f && git -C "$TMP_P/src" -c user.name=t -c user.email=t@t commit -qm init
mkdir "$TMP_P/patches"
# two patches, the second on top of the first: a -> b -> c
printf 'b\n' > "$TMP_P/src/f"; git -C "$TMP_P/src" diff > "$TMP_P/patches/0001-b.patch"
git -C "$TMP_P/src" -c user.name=t -c user.email=t@t commit -qam b
printf 'c\n' > "$TMP_P/src/f"; git -C "$TMP_P/src" diff > "$TMP_P/patches/0002-c.patch"
git -C "$TMP_P/src" checkout -q f && git -C "$TMP_P/src" reset -q --hard HEAD~1
( apply_patches "$TMP_P/src" "$TMP_P/patches" ) 2>/dev/null; rc=$?
assert_eq 0 "$rc" "apply_patches succeeds on a clean checkout"
assert_eq c "$(cat "$TMP_P/src/f")" "patches applied in order"
( apply_patches "$TMP_P/src" "$TMP_P/patches" ) 2>/dev/null; rc=$?
assert_eq 0 "$rc" "apply_patches is a no-op when already applied"
assert_eq c "$(cat "$TMP_P/src/f")" "second run changes nothing"
assert_eq "" "$(git -C "$TMP_P/src" status --porcelain --untracked-files=all -- . ':!f')" "no stray files in the checkout"
git clone -q "$TMP_P/src" "$TMP_P/other"
printf 'x\n' > "$TMP_P/other/f"
err=$( (apply_patches "$TMP_P/other" "$TMP_P/patches") 2>&1 ); rc=$?
assert_eq 1 "$rc" "apply_patches fails when a patch does not apply"
assert_contains "$err" "0001-b.patch" "failing patch named"
printf 'changed\n' >> "$TMP_P/patches/0002-c.patch"
err=$( (apply_patches "$TMP_P/src" "$TMP_P/patches") 2>&1 ); rc=$?
assert_eq 1 "$rc" "apply_patches refuses when the patches changed since they were applied"
assert_contains "$err" "changed" "says the patches changed"
# the reset command it prints must also undo a patch that creates a file
git -C "$TMP_P/src" checkout -q -- . && rm "$TMP_P/src/.git/wine-macos-patches"
mkdir "$TMP_P/create"
printf 'new\n' > "$TMP_P/src/new"
git -C "$TMP_P/src" add new && git -C "$TMP_P/src" diff --cached > "$TMP_P/create/0001-new.patch"
git -C "$TMP_P/src" rm -qf new
( apply_patches "$TMP_P/src" "$TMP_P/create" ) 2>/dev/null
printf '\n' >> "$TMP_P/create/0001-new.patch"
err=$( (apply_patches "$TMP_P/src" "$TMP_P/create") 2>&1 )
bash -c "${err##*reset it first: }" >/dev/null 2>&1
err=$( (apply_patches "$TMP_P/src" "$TMP_P/create") 2>&1 ); rc=$?
assert_eq "0" "$rc" "the printed reset command undoes a patch that creates a file"
rm -rf "$TMP_P"

# integration: real Wine build (slow)
if [ "${WINE_IT:-}" = 1 ]; then
    LOG="$WORK_DIR/build-wine-test.log"
    if ! stage=$("$TESTS_DIR/../scripts/build-wine.sh" wine-11.22 2>"$LOG" | tail -1); then
        tail -40 "$LOG"; echo "FAIL - build-wine.sh"; exit 1
    fi
    assert_eq "$WORK_DIR/stage/wine-11.22" "$stage" "stage path printed last"
    assert_eq x86_64 "$(lipo -archs "$stage/bin/wine")" "bin/wine is x86_64"
    assert_file "$stage/lib/wine/i386-windows/kernel32.dll"
    assert_file "$stage/lib/wine/x86_64-windows/kernel32.dll"
    assert_file "$stage/lib/wine/x86_64-windows/winusb.sys"
    assert_file "$stage/lib/wine/i386-windows/winusb.dll"
    assert_eq 0 "$(find "$stage" -name '*.a' | wc -l | tr -d ' ')" "no import libraries installed"
    assert_eq 1 "$([ ! -e "$stage/include" ] && echo 1)" "no headers installed"
    assert_eq wine-11.22 "$(DYLD_FALLBACK_LIBRARY_PATH="$DEPS_PREFIX/lib" "$stage/bin/wine" --version)" "wine --version"
fi

finish_tests
