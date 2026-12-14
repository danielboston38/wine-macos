#!/bin/bash
# Usage: scripts/install-dxmt.sh [--uninstall] <prefix>
# Installs DXMT (Direct3D 10/11 -> Metal) into the Wine app and an existing
# Wine prefix, backing up Wine's original DLLs so --uninstall can restore them.
# WINE names the launcher to use (default: wine on PATH).

# shellcheck source=scripts/fetch.sh
. "$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd -P)/fetch.sh"

DXMT_VERSION=v0.81
DXMT_URL="https://github.com/3Shain/dxmt/releases/download/$DXMT_VERSION/dxmt-$DXMT_VERSION.tar.gz"
DXMT_SHA256=476e59eccd974c3dc74510ea8a9d8d923684414ff1a67c3c76d919cc05eccbe3
DXMT_REPLACED_DLLS="d3d10core d3d11 dxgi"
DXMT_EXTRA_DLLS_BOTH="winemetal"
DXMT_EXTRA_DLLS_64="nvapi64 nvngx"
DXMT_OVERRIDE_DLLS="d3d10core d3d11 dxgi winemetal"

# check_prefix <prefix>: die unless prefix is a booted 64-bit Wine prefix.
check_prefix() {
    local prefix=$1
    [ -d "$prefix/drive_c/windows/system32" ] && [ -d "$prefix/drive_c/windows/syswow64" ] \
        || die "not a Wine prefix: $prefix (create it first: WINEPREFIX=$prefix wine wineboot)"
}

# resolve_wine_root <wine_bin>: print the Resources/wine (or stage) root for wine_bin.
resolve_wine_root() {
    local self=$1 target dir root
    [ -e "$self" ] || die "wine launcher not found: $self"
    while [ -L "$self" ]; do
        target=$(readlink "$self")
        case $target in
            /*) self=$target ;;
            *) self="$(dirname "$self")/$target" ;;
        esac
    done
    dir=$(cd "$(dirname "$self")" 2>/dev/null && pwd -P) || die "cannot resolve $self"
    case "$dir" in
        */Contents/MacOS)
            root="$(cd "$dir/../Resources/wine" 2>/dev/null && pwd -P)" \
                || die "no Contents/Resources/wine beside $self"
            ;;
        */bin)
            root="$(cd "$dir/.." 2>/dev/null && pwd -P)" \
                || die "cannot resolve Wine root from $self"
            ;;
        *)
            die "cannot locate Wine root from $self (expected .../Contents/MacOS/wine or .../bin/wine)"
            ;;
    esac
    [ -d "$root/lib/wine/x86_64-unix" ] \
        && [ -d "$root/lib/wine/x86_64-windows" ] \
        && [ -d "$root/lib/wine/i386-windows" ] \
        || die "not a Wine installation: $root"
    echo "$root"
}

# check_winemac_support <wine_root>: ensure winemac.so exports macdrv_functions for DXMT.
check_winemac_support() {
    local winemac="$1/lib/wine/x86_64-unix/winemac.so" syms
    [ -f "$winemac" ] || die "winemac.so not found in $1"
    syms=$(nm -gU "$winemac" 2>/dev/null) || die "cannot inspect $winemac"
    grep -q ' _macdrv_functions$' <<< "$syms" \
        || die "winemac.so does not export macdrv_functions; rebuild Wine with patches/0005-winemac-* first"
}

sign_macho() {
    codesign --force -s "${SIGN_IDENTITY:--}" "$1" 2>/dev/null \
        || die "cannot sign $1"
}

# backup_wine_dlls <wine_root>: save Wine's original DLLs once so uninstall can restore them.
backup_wine_dlls() {
    local root=$1 backup="$1/lib/wine/.dxmt-backup" dll
    mkdir -p "$backup/x86_64-windows" "$backup/i386-windows"
    for dll in $DXMT_REPLACED_DLLS; do
        if [ ! -f "$backup/x86_64-windows/$dll.dll" ] && [ -f "$root/lib/wine/x86_64-windows/$dll.dll" ]; then
            cp -p "$root/lib/wine/x86_64-windows/$dll.dll" "$backup/x86_64-windows/$dll.dll"
        fi
        if [ ! -f "$backup/i386-windows/$dll.dll" ] && [ -f "$root/lib/wine/i386-windows/$dll.dll" ]; then
            cp -p "$root/lib/wine/i386-windows/$dll.dll" "$backup/i386-windows/$dll.dll"
        fi
    done
}

# copy_dxmt <tarball> <wine_root> <prefix>: unpack DXMT and install unix + PE DLLs.
copy_dxmt() {
    local tarball=$1 root=$2 prefix=$3 tmp dir dll
    tmp=$(mktemp -d)
    tar -xzf "$tarball" -C "$tmp" || { rm -rf "$tmp"; die "cannot unpack $tarball"; }
    dir=$(find "$tmp" -mindepth 1 -maxdepth 1 -type d | head -1)

    if [ ! -f "$dir/x86_64-unix/winemetal.so" ]; then
        rm -rf "$tmp"
        die "winemetal.so missing from $tarball"
    fi

    backup_wine_dlls "$root"

    cp "$dir/x86_64-unix/winemetal.so" "$root/lib/wine/x86_64-unix/winemetal.so" \
        || { rm -rf "$tmp"; die "cannot install winemetal.so"; }
    sign_macho "$root/lib/wine/x86_64-unix/winemetal.so"

    for dll in $DXMT_REPLACED_DLLS $DXMT_EXTRA_DLLS_BOTH; do
        if ! cp "$dir/x86_64-windows/$dll.dll" "$root/lib/wine/x86_64-windows/" \
            || ! cp "$dir/x86_64-windows/$dll.dll" "$prefix/drive_c/windows/system32/" \
            || ! cp "$dir/i386-windows/$dll.dll" "$root/lib/wine/i386-windows/" \
            || ! cp "$dir/i386-windows/$dll.dll" "$prefix/drive_c/windows/syswow64/"; then
            rm -rf "$tmp"
            die "$dll.dll missing from $tarball"
        fi
    done

    for dll in $DXMT_EXTRA_DLLS_64; do
        if [ -f "$dir/x86_64-windows/$dll.dll" ]; then
            if ! cp "$dir/x86_64-windows/$dll.dll" "$root/lib/wine/x86_64-windows/" \
                || ! cp "$dir/x86_64-windows/$dll.dll" "$prefix/drive_c/windows/system32/"; then
                rm -rf "$tmp"
                die "cannot install $dll.dll"
            fi
        fi
    done

    rm -rf "$tmp"
}

run_wine() { WINEPREFIX=$1 "$WINE" "${@:2}"; }

# set_overrides <prefix>: force Wine to use the installed DXMT builtin DLLs
# (replacing any leftover DXVK native overrides).
set_overrides() {
    local prefix=$1 dll
    for dll in $DXMT_OVERRIDE_DLLS; do
        run_wine "$prefix" reg add 'HKEY_CURRENT_USER\Software\Wine\DllOverrides' \
            /v "$dll" /t REG_SZ /d builtin /f >/dev/null \
            || die "cannot set DLL override for $dll"
    done
}

# uninstall_dxmt <wine_root> <prefix>: restore Wine's original DLLs and clear overrides.
uninstall_dxmt() {
    local root=$1 prefix=$2 backup="$1/lib/wine/.dxmt-backup" dll
    if [ -d "$backup" ]; then
        for dll in $DXMT_REPLACED_DLLS; do
            if [ -f "$backup/x86_64-windows/$dll.dll" ]; then
                cp -p "$backup/x86_64-windows/$dll.dll" "$root/lib/wine/x86_64-windows/$dll.dll"
                cp -p "$backup/x86_64-windows/$dll.dll" "$prefix/drive_c/windows/system32/$dll.dll"
            fi
            if [ -f "$backup/i386-windows/$dll.dll" ]; then
                cp -p "$backup/i386-windows/$dll.dll" "$root/lib/wine/i386-windows/$dll.dll"
                cp -p "$backup/i386-windows/$dll.dll" "$prefix/drive_c/windows/syswow64/$dll.dll"
            fi
        done
        rm -rf "$backup"
    fi

    rm -f "$root/lib/wine/x86_64-unix/winemetal.so"
    for dll in $DXMT_EXTRA_DLLS_BOTH; do
        rm -f "$root/lib/wine/x86_64-windows/$dll.dll" \
              "$root/lib/wine/i386-windows/$dll.dll" \
              "$prefix/drive_c/windows/system32/$dll.dll" \
              "$prefix/drive_c/windows/syswow64/$dll.dll"
    done
    for dll in $DXMT_EXTRA_DLLS_64; do
        rm -f "$root/lib/wine/x86_64-windows/$dll.dll" \
              "$prefix/drive_c/windows/system32/$dll.dll"
    done

    for dll in $DXMT_OVERRIDE_DLLS; do
        run_wine "$prefix" reg delete 'HKEY_CURRENT_USER\Software\Wine\DllOverrides' \
            /v "$dll" /f >/dev/null 2>&1 || true
    done
}

main() {
    local uninstall=0 prefix wine_root tarball
    if [ "${1:-}" = "--uninstall" ]; then
        uninstall=1
        shift
    fi
    [ $# -eq 1 ] || die "usage: scripts/install-dxmt.sh [--uninstall] <prefix>"
    prefix=$(cd "$1" 2>/dev/null && pwd -P) || die "no such directory: $1"
    check_prefix "$prefix"
    WINE=${WINE:-$(command -v wine)} \
        || die "wine not on PATH; set WINE=/Applications/Wine-11.22.app/Contents/MacOS/wine"
    wine_root=$(resolve_wine_root "$WINE")

    if [ "$uninstall" = 1 ]; then
        uninstall_dxmt "$wine_root" "$prefix"
        log "DXMT uninstalled from $wine_root and $prefix"
        return 0
    fi

    check_winemac_support "$wine_root"
    tarball="$WORK_DIR/downloads/dxmt-$DXMT_VERSION.tar.gz"
    fetch_source "$DXMT_URL" "$DXMT_SHA256" "$tarball"
    copy_dxmt "$tarball" "$wine_root" "$prefix"
    set_overrides "$prefix"
    log "DXMT $DXMT_VERSION installed in $wine_root and $prefix"
}

if [ "${BASH_SOURCE[0]}" = "$0" ]; then
    set -euo pipefail
    main "$@"
fi
