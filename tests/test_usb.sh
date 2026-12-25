#!/bin/bash
# USB_IT=1: run the WinUSB tests in a copy of the built app whose libusb is
#           replaced by a fake one with a virtual XGecu T48.
# USB_HW=1: run the harmless ones against a real T48, with the real libusb.
# USB_CASES="find ..." limits which cases run, USB_ARCHS="i686" the programs.
# Each run has its own app copy and prefix, so runs can go in parallel.
set -uo pipefail
TESTS_DIR="$(cd "$(dirname "$0")" && pwd -P)"
# shellcheck source=tests/assert.sh
. "$TESTS_DIR/assert.sh"
# shellcheck source=scripts/lib.sh
. "$TESTS_DIR/../scripts/lib.sh"

APP="$TESTS_DIR/../dist/Wine-11.22.app"
FAKE_CASES="find open_close busy exclusive short_write handshake loopback write_const overlapped short_read_keep short_read_flush
    flush_pipe bad_pipe bad_policy timeout timeout_other_pipe abort abort_sync unplug crash"
HW_CASES="find open_close exclusive handshake timeout abort"

TMP=$(mktemp -d)
TMP=$(cd "$TMP" && pwd -P)
cleanup() {
    [ -d "$TMP/prefix" ] && WINEPREFIX="$TMP/prefix" "$TMP/Wine.app/Contents/Resources/wine/bin/wineserver" -k
    rm -rf "$TMP"
}
trap cleanup EXIT

if [ ! -e "$DEPS_PREFIX/include/libusb-1.0/libusb.h" ]; then
    echo "skip - libusb is not built (run ./build.sh first)"
    exit 0
fi

usb_cc() { clang -arch x86_64 -Wall -Werror -I"$DEPS_PREFIX/include/libusb-1.0" "$@"; }

FAKE="$TMP/libusb-1.0.0.dylib"
usb_cc -dynamiclib -install_name @rpath/libusb-1.0.0.dylib -compatibility_version 7 -current_version 7 \
    -o "$FAKE" "$TESTS_DIR/usb/fake_libusb.c" || { echo "FAIL - build fake libusb"; exit 1; }
usb_cc -Wl,-rpath,"$TMP" -o "$TMP/fake_check" "$TESTS_DIR/usb/fake_check.c" "$FAKE" \
    || { echo "FAIL - build fake_check"; exit 1; }
assert_eq "unclaimed=-5 read=100 same=1" "$("$TMP/fake_check")" "fake libusb refuses unclaimed transfers and loops back"

# run_case <arch> <case>
run_case() {
    local out
    out=$(perl -e 'alarm 60; exec @ARGV' "$TMP/Wine.app/Contents/MacOS/wine" "$TMP/winusb_test-$1.exe" "$2" \
        2>>"$TMP/wine.log" | tr -d '\r')
    assert_eq "ok - $2" "$out" "$1 $2"
}

if [ "${USB_IT:-}" = 1 ] || [ "${USB_HW:-}" = 1 ]; then
    for arch in ${USB_ARCHS:-i686 x86_64}; do
        "$arch-w64-mingw32-gcc" -Wall -Werror -O1 -o "$TMP/winusb_test-$arch.exe" \
            "$TESTS_DIR/usb/winusb_test.c" -lwinusb -lsetupapi || { echo "FAIL - build winusb_test"; exit 1; }
    done
    /bin/cp -cR "$APP" "$TMP/Wine.app"
    cases=$HW_CASES
    if [ "${USB_HW:-}" != 1 ]; then
        cases=$FAKE_CASES
        lib="$TMP/Wine.app/Contents/Resources/wine/lib/libusb-1.0.0.dylib"
        cp "$FAKE" "$lib"
        codesign -f -s - "$lib" 2>/dev/null
        export FAKE_USB_LOG="$TMP/usb.log"
    fi
    export WINEPREFIX="$TMP/prefix" WINEDLLOVERRIDES="mscoree,mshtml=" WINEDEBUG="${WINEDEBUG:--all}"
    "$TMP/Wine.app/Contents/MacOS/wine" wineboot -i >/dev/null 2>"$TMP/wine.log"
    for arch in ${USB_ARCHS:-i686 x86_64}; do
        for c in ${USB_CASES:-$cases}; do run_case "$arch" "$c"; done
    done
    [ -z "${USB_LOG:-}" ] || cp "$TMP/wine.log" "$USB_LOG"
fi

finish_tests
