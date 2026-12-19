# Peripherals

## Gamepads

Connect or pair the controller with macOS, then bring a Linux desktop
window to the front. Underlay automatically forwards up to four controllers
that macOS exposes through the GameController extended gamepad profile.
Each appears in Linux as **Underlay Gamepad**. No USB handoff or Terminal
command is needed.

Switching to a Mac app or Underlay settings releases held buttons and
centres the sticks in Linux. The virtual controllers stay connected. When
you return to the Linux desktop, Underlay sends their current state.
Unplugging a controller removes its virtual device and leaves the other
players in their slots.

Underlay forwards the D-pad, both sticks and their clicks, analogue
triggers, shoulder and face buttons, and the menu, options and home
buttons available through macOS. Rumble, motion sensors, touch surfaces
and device-specific controls are unsupported.

If no controller appears, check that the guest has an updated
`underlay-agent` and that `/dev/uinput` exists. Check
`journalctl -u underlay-agent` for device creation errors.
With a cached Debian guest that includes Python 3, run
`python3 tests/platform.py --gamepads --agent PATH_TO_LINUX_AGENT`
to check virtual devices, buttons, axes, neutral reports and reconnects.
The Swift tests use a controller snapshot. Physical controllers and games
still need separate verification.

## USB device handoff (experimental)

Start the machine with the updated host and guest agent. Only give a trusted
guest devices it should control completely. Avoid the keyboard or mouse you
need to control the Mac. For a drive, unmount its Mac volumes first and leave
it plugged in. **Linux can write to the drive and may mount it automatically.**

In Underlay’s macOS menu, open **USB Devices** and select the device by name,
vendor, product and port. If using an adapter, select the drive, not the
adapter. A standard Mac user can attach with an administrator’s approval
without running Underlay as administrator or using sudo. A checkmark means
the helper captured the device and dropped its privileges, not that Linux
mounted a filesystem. Check `lsusb` or `journalctl -k` for enumeration and
`lsblk` for disks. To return a device, eject any volumes in Linux, then select
the checked device or **Take Back All Devices**. Disconnecting a device
does not unmount filesystems.

Alternatively, if you have sudo access, open **Sharing**, select **Find USB
Devices** and **Copy Attach Command**. Inspect the command before running it
in Mac Terminal. The helper stays in the foreground and shows diagnostics.
Eject any guest volumes before pressing Control-C to release the device.
Unplugging or stopping the VM also ends the connection. Refresh the list and
copy a fresh command after reconnecting a device or starting another session.

The helper supports control, bulk and interrupt transfers. A USB serial
adapter with a matching Linux driver is a useful first test. Isochronous
transfers, including most cameras and USB audio interfaces, are unsupported.
A guest still needs its device driver. On older images check
`journalctl -u underlay-agent` and the availability of `vhci-hcd`. The shipped
kernel configuration enables both USB/IP core and VHCI as modules.

### Security keys

USB FIDO keys using HID reports over interrupt endpoints fit the transfer
types implemented here. Underlay's kernel enables `USB_HID`, `HID_GENERIC` and
`HIDRAW`. A key must be visible to the helper, macOS must permit exclusive
capture and the guest distribution must grant the signed-in user access to
the appropriate hidraw node. The same requirements apply to composite keys.
The **whole device** goes to Linux, including any OTP, smart-card or keyboard
interfaces. Mac apps lose access while the device is attached. Built-in Touch
ID and platform passkeys remain separate.

FIDO registration and sign-in on hardware have not been verified. A dedicated
CTAPHID bridge could restrict access to the FIDO interface and avoid handing
over the rest of the device. It would need separate authorization, cancellation
and disconnect handling, plus a guest UHID endpoint.

### Implementation and test boundaries

The helper and protocol are adapted from Michael Kuehl's
[USB implementation](https://github.com/ratchethq/underlay/tree/475bbc57e11d3d73f985c09cf8cf49f4aecad624)
under GPL-3.0-only. Underlay creates a new local socket per boot under its
private network directory. The agent accepts offers from the host CID on
vsock port 1104, loads VHCI on demand and delegates the stream to the kernel.
No USB/IP TCP listener, persistent administrator service or new app entitlement
is required.

The command identifies the USB registry entry and the running VM process.
The helper checks the socket peer’s user and process ID, waits for kernel
enumeration and requires exclusive capture. The helper
drops privileges before decoding guest transfers. It bounds pending transfers
and buffers, checks control packet lengths and rejects invalid endpoints.
Review the command before running it in Terminal. The menu launches the same
helper after administrator approval, using `launchctl asuser` for access to
USB interfaces in the Mac login session and `SUDO_UID` to name the account it
must drop to. Releasing an attached device uses that account’s permissions,
not administrator privileges. Treat processes running as your Mac user as
trusted.

Run `swift test --package-path host` and `cargo test -p underlay-proto usb`.
On Linux run `cargo test -p underlay-agent usb`. On a Mac with a cached
Debian base, use `python3 tests/platform.py --agent PATH_TO_LINUX_AGENT`
to simulate USB enumeration and port release twice. That test exercises the
guest and transport without capturing a physical device. Before promoting this beyond
experimental, test exclusive capture after dropping privileges, simultaneous
identical adapters, cable removal during I/O, failed guest enumeration,
Control-C, menu authorization and detach, and shutdown followed by immediate
use on the Mac. These hardware checks are outstanding. A signed helper with
per-device approval and live release in Sharing remains the long-term option.

## Sound

libkrun patch 0025 reports failed prepare and start requests to Linux and
keeps the previous stream state so Linux can retry. A worker checks active
streams once per second and reopens stale Core Audio endpoints when the
default device changes or callbacks stop. Patch 0023 supplies the timed wait
on macOS. Idle audio needs no polling.

Patch 0026 checks microphone permission before recording and while capture
is active. Linux cannot prompt. Grant access using **Allow** in Underlay.
Revocation releases the input queue on the next worker check. If Linux
keeps the stream open, granting access again allows recording to resume.

After fetching libkrun with `vendor/build.sh`, run `tests/audio.sh` for
the simulated tests. It applies the series in a disposable source copy and
omits two obsolete upstream test modules that reference removed backends.
The hardware playback test stays disabled.

Test actual Bluetooth route changes, sleep and wake, microphone denial and
recovery separately. Measure callback latency and underruns under guest load
before moving queue handling to a worker with bounded preallocated buffers.
