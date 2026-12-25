# WinUSB Support Design (XGecu T48)

**Status:** Approved
**Date:** 2026-12-23
**Branch:** `libusb-support`

## Intent & Why

Mark wants better USB support in Wine on macOS. The first real target is the XGecu T48 chip
programmer with its Windows program.

The vendor program talks to the T48 through Microsoft's WinUSB. Wine 11.22 has no `winusb.sys`, and every
function in its `winusb.dll` is a stub. Many other vendor-specific USB devices use WinUSB too, so a
real implementation is useful beyond this one device.

`minipro` already drives the T48 natively. This work is for Wine, not because the
T48 is unusable today. `minipro` is the reference when a result looks wrong.

## Goals, Non-Goals & Anti-Goals

**Goals**

- The vendor program finds the T48, connects, and reads a chip. The result matches a `minipro` read.
- The code is a normal Wine driver plus DLL, not special to the vendor program. Only the INF names the T48.
- A failed, timed-out or cancelled transfer returns an error. It never hangs.

**Non-goals (first version)**

- The other 15 WinUSB functions. They stay stubs until a program needs them.
- Isochronous transfers, alternate settings, class requests, power policy, composite devices.
- Installing vendor driver packages, including the vendor program's own INF (see "Driver setup").
- Devices that a macOS driver already owns.
- Sending the patch upstream. WineHQ does not accept LLM-generated code, so it ships in `patches/`.

**Anti-goals**

- Never report success for a transfer that did not finish. This tool writes to chips.
- Never keep the T48 claimed while no Windows program has it open.

## Approaches Considered

1. **Real `winusb.sys` + `winusb.dll` on top of `wineusb.sys` (picked).** Follows the Windows
   design. Device search, hotplug and async I/O come from Wine's existing code. Works for other
   WinUSB devices. Costs a new driver and fixes in `wineusb`.
2. **`winusb.dll` that calls libusb directly (rejected).** Faster to write. But it needs a faked
   device search in `setupapi`, and it opens the device a second time behind `wineusb`'s back.
3. **Skip Wine and use the native tools (rejected).** They work, but Wine's USB support stays as
   it is, and that is the point of the project.

## What the Vendor Program Needs

| Step | Behaviour |
|---|---|
| Search | `SetupDiGetClassDevs` for interface `{E7E8BA13-2A81-446E-A11E-72398FBDA82F}`, and device notifications for hotplug |
| Open | `CreateFile` with `FILE_FLAG_OVERLAPPED`, then `WinUsb_Initialize` |
| Policies | `PIPE_TRANSFER_TIMEOUT` and `AUTO_FLUSH` |
| Handshake | Write 8 bytes to pipe `01`, read up to 64 from `81` |
| Transfers | Synchronous and overlapped reads and writes, and `AbortPipe` |

If a device lacks an endpoint, the call fails with `ERROR_INVALID_PARAMETER`.

## Design

```
Windows program (32-bit)
   | WinUsb_*                      winusb.dll    thin wrapper, no USB logic
   | DeviceIoControl
winusb.sys (64-bit)                new           pipes, policies, timeouts, buffering
   | URBs
wineusb.sys / wineusb.so           fixed         claim, cancel, error paths
   | libusb
macOS
```

### 1. `wineusb.sys` fixes

- **Claim the interface.** Nothing calls `libusb_claim_interface` today. Claim on
  `URB_FUNCTION_SELECT_CONFIGURATION`. Release when the configuration is deselected (a NULL
  configuration descriptor) and when the device is destroyed. If the claim fails, fail the URB.
- **Do not hang when a submit fails.** When `libusb_submit_transfer` fails, the code logs an error
  but still returns `STATUS_PENDING`, so the request never completes. Free the transfer and return
  an error instead. All three submit paths have this bug.
- **Abort one pipe, not all.** `URB_FUNCTION_ABORT_PIPE` cancels every transfer on the device.
  Match the pipe handle, so an abort on `82` leaves `81` alone.
- **Support cancelling one request.** Queued requests have no cancel routine. Add one that calls
  `libusb_cancel_transfer`. Timeouts and closing programs depend on it.

### 2. `winusb.sys` (new driver)

- **Start:** read the device and configuration descriptors. Read `DeviceInterfaceGUIDs` from the
  device's registry key, then register and enable each interface.
- **Open and close:** opening selects the configuration, which claims the interface. Closing
  deselects it. Only one program can have the device open, as with WinUSB on Windows. Between runs the T48 is free for `minipro` and the Mac app.
- **Transfers:** one private ioctl each for read, write, abort, flush and set-policy. Read and write
  use direct I/O, so the DLL makes no copy that must outlive an async call. The request header holds
  only fixed-size integers, so 32-bit and 64-bit programs send the same bytes.
- **Timeouts:** one timer per request, when the pipe has a timeout. On expiry, cancel that request
  and return `STATUS_IO_TIMEOUT`, which programs see as `ERROR_SEM_TIMEOUT`.
- **Read buffering:** USB devices send whole packets. If a program asks for less than a full packet,
  libusb reports an overflow and data can be lost. So round each read up to the packet size in a
  driver buffer and copy out what was asked for. With `AUTO_FLUSH` on, drop the rest. With it off,
  keep the rest for the next read. `FlushPipe` empties what was kept.
- **Unplug:** complete all pending requests with an error and disable the interface.

### 3. `winusb.dll`

Implements `Initialize`, `Free`, `SetPipePolicy`, `FlushPipe`, `AbortPipe`, `ReadPipe` and
`WritePipe`.

- With an `OVERLAPPED`, pass it to `DeviceIoControl` and return `ERROR_IO_PENDING` as Windows does.
- Without one, wait on a private event, because the vendor program opens the device in overlapped mode.
- `SetPipePolicy` accepts `PIPE_TRANSFER_TIMEOUT` and `AUTO_FLUSH`. Any other policy logs a `FIXME`
  and fails, so a gap is visible.

### 4. Driver setup

`winusb.sys` carries its own `winusb.inf`, installed into each prefix like `wineusb.inf`. It
matches:

- `USB\MS_COMP_WINUSB`, the standard ID for WinUSB devices. `wineusb` does not report it yet, so
  this line does nothing until a later version.
- `USB\VID_A466&PID_0A53`, the T48, with the interface GUID above.

The vendor program's own INF is not used. It installs Microsoft's WDF co-installer DLLs, which we do not want
loaded into Wine's driver process. The user does not install the vendor's driver.

### 5. Packaging

- One new patch: `patches/0006-winusb-...patch`. It includes the regenerated `configure`, because a
  new module must be listed there.
- `apply_patches` in `scripts/build-wine.sh` tells the user to reset the source with
  `git checkout -- .`. That does not remove files a patch created, and this is the first patch that
  creates some. Update the reset instructions to cover them.
- Extend the build check so a build without `winusb.sys` fails.
- README: add the patch to the list, and a short "USB devices" section with the limits.

## Testing

| # | Test | Needs the T48 | Proves |
|---|---|---|---|
| 1 | Build and unit tests; `winusb.sys` is in the app and `winusb.inf` in a new prefix | no | packaging |
| 2 | The vendor program starts, searches, and reports no programmer | no | DLL loads, search works |
| 3 | `minipro` sees the T48 | yes | hardware and cable are good |
| 4 | Test program, no chip in the socket: search, open, handshake | yes | claim and transfers work |
| 5 | Same program: read with nothing to receive (must time out at 5 s), then `AbortPipe` on a pending read, sync and overlapped | yes | no hangs |
| 6 | Unplug during a pending read, plug in again | yes | hotplug |
| 7 | The vendor program shows the T48 as connected | yes | Goal, part 1 |
| 8 | The vendor program reads a chip; compare with a `minipro` read of the same chip | yes | Goal, part 2 |

Results, 2026-12-24 (T48 firmware 00.1.39):

| # | Result |
|---|---|
| 1 | Pass. |
| 2 | Pass. Seen by unplugging the T48 while the vendor program was open, not by starting without it. |
| 3 | Pass, also while Wine is running and no Windows program has the T48 open. |
| 4 | Pass, 32-bit and 64-bit. |
| 5 | Pass for a timeout and an overlapped abort. The synchronous abort ran on the fake T48 only. |
| 6 | Pass with the vendor program open and idle. Unplugging during a pending read ran on the fake T48 only. |
| 7 | Pass. |
| 8 | Pass. A W27C512 holding 64 KB of random data: three reads with the vendor program and three with `minipro` all equal the original file. |

Also tested once: erasing a W27C512 and writing a 16 KB ROM to it. A native `minipro` read shows the ROM,
and `FF` in the rest of the chip. Firmware updates through Wine are untested.

The missing claim is a confirmed fault: libusb's macOS code (`ep_to_pipeRef` in `darwin_usb.c`)
only finds endpoints on claimed interfaces, so a transfer fails with `LIBUSB_ERROR_NOT_FOUND`.

Before the T48 is plugged in, the same test program runs against a fake libusb that imitates a T48.
This covers driver matching, timeouts, abort and unplug without hardware.

The test program is 32-bit and 64-bit. It lives in `tests/`, so it can be run again after a Wine
update. It only reads and does the handshake.

**Chip safety:** use a chip that does not matter. No write or erase until test 8 passes several
times. Never run the vendor program's firmware update through Wine: a failed update could disable the T48.

## Risks

- **Opening the device.** `wineusb` opens every USB device when it appears, before any claim. This
  may stop `minipro` from using the T48 while Wine runs. Check it during test 4. If it does, open
  the device on first use instead.
- **Driver matching.** Wine has not been tested here with a USB function driver on `wineusb`. If the
  INF does not match, tests 4 onward are blocked, so do this part early.
- **Unknown vendor checks.** The vendor program may check the driver or firmware in ways not yet found.

## Order of Work

1. `wineusb` fixes.
2. `winusb.sys` and INF, up to "the device interface exists".
3. Transfers, then timeouts, abort and buffering.
4. `winusb.dll` and the test program.
5. Patch file, build script, README.
6. Tests 3 to 8 with the T48.

Steps 1 to 5 do not need the T48.

## Left to the Builder

Names of ioctls and structures, locking inside `winusb.sys`, and the layout of the test program.
