# wine-macos

Build scripts that turn an upstream [Wine](https://www.winehq.org) release into a
self-contained `Wine.app` for macOS on Apple Silicon. Wine gets only the fixes in
[`patches/`](#patches).

The app holds Wine and every library it needs, so it does not need Homebrew at run time.
It runs 64-bit and 32-bit Windows programs. Wine is built for Intel (x86_64), so it runs
through Rosetta 2.

## Prerequisites

- An Apple Silicon Mac with macOS 12 or later.
- Rosetta 2: `softwareupdate --install-rosetta`
- Xcode Command Line Tools: `xcode-select --install`
- Homebrew build tools: `brew install mingw-w64 bison ninja cmake pkg-config`
- A clone of upstream Wine with its tags at `~/build/wine` (or set `WINE_GIT`):

  ```sh
  git clone https://gitlab.winehq.org/wine/wine.git ~/build/wine
  ```

`./build.sh` checks all of these and lists everything that is missing.

## Build

```sh
./build.sh wine-11.22
```

The result is `dist/Wine-11.22.app`. The first build downloads and compiles the
dependencies (pinned in `deps/manifest.sh`, with checksums), then compiles Wine. That takes
a while. Later builds reuse the dependencies and the configured Wine build tree, so they
compile only what changed. `./build.sh wine-11.22 --clean` configures and compiles Wine
again from scratch, but keeps the dependencies.

Any Wine tag works. To list them in version order, newest last:

```sh
git -C ~/build/wine tag -l 'wine-[0-9]*.*' --sort=v:refname | tail
```

Run `git -C ~/build/wine fetch --tags` to get new releases.

## Install

Drag `dist/Wine-11.22.app` into `/Applications`. The app is signed ad hoc, not by a
registered Apple developer. A copy that you built yourself opens without warnings.

## Use

Double-click `Wine.app` to open a Terminal window where `wine` is ready to use:

```sh
wine winecfg
wine ~/Downloads/setup.exe
```

From any other shell, call the launcher inside the app:

```sh
/Applications/Wine-11.22.app/Contents/MacOS/wine notepad
```

To type plain `wine` and `wineserver` in any shell, link both onto your PATH:

```sh
ln -s /Applications/Wine-11.22.app/Contents/MacOS/wine /usr/local/bin/wine
ln -s /Applications/Wine-11.22.app/Contents/Resources/wine/bin/wineserver /usr/local/bin/wineserver
```

If you run `winetricks`, either use the Terminal opened by double-clicking `Wine.app` (which exports `WINE`, `WINE_BIN`, and `WINESERVER` automatically) or pass `WINE_BIN=/Applications/Wine-11.22.app/Contents/Resources/wine/bin/wine` so `winetricks` inspects the Mach-O binary rather than the launcher script.

When you pass a bare executable name (such as `wine steam.exe` or `wine fallout76`), the launcher searches installed apps in your active `WINEPREFIX`'s `drive_c`, switches to the app's directory, and runs it. Wine builtins (`winecfg`, `cmd.exe`, `reg`, etc.) and files in your current directory are left untouched.

Always start Wine through this launcher, never through `Contents/Resources/wine/bin/wine`.
Wine loads FreeType (fonts), GnuTLS (secure connections) and MoltenVK (Vulkan) by file name
only. The launcher tells macOS to look for those files inside the app. Without it, text,
HTTPS and Vulkan can quietly fail.

When Wine sets up a new prefix (`~/.wine` by default), it asks whether to download
Wine Mono (.NET) and Wine Gecko (HTML). Programs that need them will not work without them.

## Direct3D 10 and 11 (DXMT and DXVK)

Wine's own Direct3D runs on OpenGL. For better speed and compatibility in Direct3D 10 and 11
games on Apple Silicon, choose either **DXMT** (recommended — Direct3D directly to Metal) or
**DXVK-macOS** (Direct3D to Vulkan via MoltenVK):

### DXMT (Direct3D 10/11 -> Metal)

[DXMT](https://github.com/3Shain/dxmt) translates D3D10/D3D11 directly to Metal via
`winemetal.so`, avoiding MoltenVK translation overhead and supporting modern D3D11 features:

```sh
WINEPREFIX=~/Games/myprefix wine wineboot     # once, if the prefix is new
WINE=/Applications/Wine-11.22.app/Contents/MacOS/wine scripts/install-dxmt.sh ~/Games/myprefix
```

The script downloads a pinned release, verifies its checksum, backs up Wine's original
`d3d10core`/`d3d11`/`dxgi` DLLs, installs `winemetal.so` and the DXMT DLLs into the app and
prefix, and sets the DLL overrides. Leave out `WINE=` if `wine` is on your PATH. Optional HUD
and MetalFX/NVEXT environment variables:

```sh
MTL_HUD_ENABLED=1 wine MyGame.exe     # show Apple's Metal Performance HUD
DXMT_ENABLE_NVEXT=1 wine MyGame.exe   # enable MetalFX DLSS / NVAPI extensions
```

To uninstall DXMT and restore Wine's original Direct3D DLLs (for example before switching to
DXVK or back to Wine's builtin OpenGL backend):

```sh
scripts/install-dxmt.sh --uninstall ~/Games/myprefix
```

(Prefix with `WINE=/Applications/Wine-11.22.app/Contents/MacOS/wine` if `wine` is not on your PATH.)

### DXVK-macOS (Direct3D 10/11 -> Vulkan -> MoltenVK)

[DXVK-macOS](https://github.com/Gcenx/DXVK-macOS) translates Direct3D to Vulkan, which runs on
the MoltenVK inside the app:

```sh
WINEPREFIX=~/Games/myprefix wine wineboot     # once, if the prefix is new
WINE=/Applications/Wine-11.22.app/Contents/MacOS/wine scripts/install-dxvk.sh ~/Games/myprefix
```

The script downloads a pinned release, checks its checksum, copies the DLLs into the prefix
and sets the DLL overrides. Leave out `WINE=` if `wine` is on your PATH. To go back to Wine's
own Direct3D, delete the `d3d11` and `d3d10core` overrides in `winecfg` (Libraries tab).

## USB devices

Programs that use Microsoft's WinUSB can talk to their device through the bundled libusb.
Wine knows one such device so far: the XGecu T48 chip programmer. To add
another, add its hardware ID and interface GUID to `winusb.inf` in patch `0006`.

- Do not install the vendor's own USB driver. Wine sets up its driver in
  each new prefix.
- Devices that a macOS driver already uses (such as keyboards, disks and most serial adapters)
  do not work this way.
- Wine claims the device only while a Windows program has it open.
- Bulk transfers work. Interrupt transfers are untested. Isochronous transfers, alternate
  settings and the less common WinUSB functions are not supported.

## Patches

The build applies every `patches/*.patch` to the Wine source, in name order, before it
compiles. Remove a patch when the Wine release you build includes it.

- `0001-win32u-...`: lets one process draw into a window that belongs to another process.
  Without it, Steam and other apps built on Chromium (CEF) show a black window.
- `0002-ntdll-...`: restores the Windows TEB `%gs` base in `sigsys_handler()` on macOS before
  entering the syscall dispatcher. Without it, games that execute direct `syscall` instructions
  (such as Fallout 76) fault inside `ntdll` and get `STATUS_ACCESS_VIOLATION`.
- `0003-ntdll-...`: resolves `GLOBALROOT\` and `Global\` namespace symlinks in
  `get_dos_prefix_len()` and canonicalizes the DOS prefix to `\??\`. Without it, `NtCreateFile`
  fails on paths like `\??\GLOBALROOT\??\C:\...` (used by Fallout 76's self-loader).
- `0004-ntdll-...`: recovers from Rosetta 2 self-modifying-code `SIGBUS` write faults on RWX
  pages in `virtual_handle_fault()` and invalidates stale cross-page translations. Without it,
  games that decrypt code on-demand across 4KB page boundaries (such as Fallout 76) hit an
  unexpected write Access Violation on `PAGE_EXECUTE_READWRITE` pages.
- `0005-winemac-...`: exports `macdrv_functions` from `winemac.so` (and
  `use_window_client_surface` from `win32u.so`) so DXMT's `winemetal.so` can create and track
  `WineMetalView` / `CAMetalLayer` views on Wine 11's `client_surface` windowing model.
- `0006-winusb-...`: adds a WinUSB driver (`winusb.sys`), implements the main `winusb.dll`
  functions, and fixes `wineusb.sys` so that it claims devices and can cancel single
  transfers. Without it, programs that use WinUSB cannot talk to their device. See
  [USB devices](#usb-devices).

If you change the patches after a build, reset the Wine source first. The build stops
and prints the command to do this.

## Tests

```sh
tests/run.sh                        # fast unit tests
DEPS_IT=1   tests/run.sh deps       # build the dependencies and check them
WINE_IT=1   tests/run.sh wine       # build Wine and check it
BUNDLE_IT=1 tests/run.sh bundle     # assemble the app and check it
USB_IT=1    tests/run.sh usb        # test WinUSB in the built app, with a simulated T48
E2E=1       tests/run.sh e2e        # full build, then run 64- and 32-bit programs
```

## Not yet

- Prebuilt downloads on GitHub Releases.
- A Homebrew cask in `danielboston38/homebrew-tap`.
- Developer ID signing and notarization. `SIGN_IDENTITY` is ready for that; the default is
  ad hoc. Until then, a downloaded copy is quarantined by macOS, and the user must clear the
  quarantine flag before it opens.
