# Architecture

This document describes how Underlay is put together: the processes
involved, where their code lives, and how each subsystem works. The
reasons behind the larger choices are in [design.md](design.md).

## Contents

- [Overview](#overview)
- [Repository layout](#repository-layout)
- [The guest](#the-guest)
- [Display](#display)
- [Input](#input)
- [Sound](#sound)
- [Power, sleep and the clock](#power-sleep-and-the-clock)
- [Shared folders](#shared-folders)
- [Host and guest integration](#host-and-guest-integration)
- [Disk encryption](#disk-encryption)
- [Machines and the first run](#machines-and-the-first-run)
- [Guest package updates](#guest-package-updates)
- [Files on the Mac](#files-on-the-mac)

## Overview

Underlay consists of three parts.

| Component | Language | Role |
|---|---|---|
| The app | Swift | Owns the windows, captures input, reads the Mac's hardware state and presents the settings and first-run interface. |
| `underlayd` | Rust | The virtual machine monitor. It links libkrun, exposes each host resource as a virtio device and relays messages between the app and the guest. |
| The guest | Linux | Stock Arch Linux ARM with a patched kernel, a settings package and `underlay-agent`, a small daemon that handles what no virtio device covers. |

```mermaid
flowchart LR
    subgraph macOS
        app["Underlay.app<br/>windows, input, settings"]
        vmm["underlayd<br/>libkrun, virglrenderer, KosmicKrisp"]
        net["gvproxy<br/>user-mode networking"]
    end
    subgraph Guest["Arch Linux ARM guest"]
        kernel["linux-underlay<br/>virtio drivers"]
        agent["underlay-agent"]
        desktop["Wayland desktop"]
    end
    app -- "control socket" --> vmm
    vmm -- "IOSurfaces over Mach" --> app
    vmm -- "virtio" --> kernel
    vmm -- "vsock" --> agent
    vmm -- "unixgram" --> net
    desktop --> kernel
```

The app starts `underlayd` and `gvproxy` as child processes. It talks to
`underlayd` over a Unix control socket and receives frames from it as
IOSurfaces over a Mach service. `underlayd` talks to the guest through
virtio devices and, for everything else, through vsock connections to
`underlay-agent`.

## Repository layout

Rust code for both the host and the guest lives in one Cargo workspace
under `crates/`. The guest crates are built for
`aarch64-unknown-linux-gnu`. Code built with other toolchains has its own
top-level directory.

| Path | Contents |
|---|---|
| `crates/underlayd` | The VMM: libkrun setup, device wiring, the control socket, port forwarding and disk key handling |
| `crates/underlay-proto` | The wire types shared by the app, `underlayd` and the agent |
| `crates/underlay-agent` | The guest agent, which also provides the `mac-open` command |
| `crates/underlay-cli` | The `underlay` command for the Mac's terminal |
| `crates/underlay-bench` | The measurement harness |
| `host/` | The Swift app |
| `guest/kernel` | The `linux-underlay` package: Arch Linux ARM's kernel recipe with Underlay's configuration and patches |
| `guest/underlay-agent` | The package for the agent, its systemd service and its initcpio hook |
| `guest/underlay-guest` | The package that holds the guest's configuration |
| `guest/image` | The image builder, which installs Arch Linux ARM, or another distribution's own image, onto a disk from inside a VM |
| `guest/kit` | The guest kit: shared tools, kernel modules and early boot updates |
| `patches/` | The patch series for libkrun, virglrenderer and Mesa, described in [patches.md](patches.md) |
| `vendor/build.sh` | Fetches those projects at pinned commits, applies the patches and builds them into `target/vendor/` |
| `dist/` | Entitlements, code signing, and the scripts that build the image, the app bundle, the disk image and a release |
| `site/` | The project's website |

## The guest

Underlay builds Arch Linux ARM from its signed tarball and Fedora,
Ubuntu and Debian from their cloud images. A user can also import a copy
of an arm64 Linux disk. Each distribution manages its user packages.

### Boot

The app unpacks the same kernel for every VM and launches `underlayd`
with `--kernel Image --cmdline ...`. The builder records the root device,
file system, subvolume and security module in `machine.conf`. The app
persists these arguments in `machine.json`. A disk without boot metadata
is left untouched. The old Arch EFI format has no automatic migration.

The read-only `underlay-kit` share carries the matching modules, guest
agent, settings and optional camera driver. Before udev loads modules,
`underlay-kit.service` checks the kit version and installs any changes.
The installer also labels files and loads the rules in `guest/kit/underlay.cil`
on SELinux systems.

### Disk

New Arch machines use ext4 on the entire sparse disk. Other images keep
their existing partition layout. When the Mac enlarges the disk, the kit
grows the last partition if necessary and extends the root filesystem.

### Additional disks

**Resources → Additional disks** attaches up to eight more disk images
to a machine. **New Disk…** writes an empty qcow2 image (version 3, 64 KiB
clusters) in the machine's `disks` folder or wherever the user saves
it. **Add Existing…** takes a qcow2 or raw image already on the Mac.
The app checks the image once, when it is attached. It refuses a qcow2
image that refers to another file (a backing file or an external data
file) or is encrypted. It stores the image's format in `machine.json`
and passes it to `underlayd` explicitly at each boot
(`--data-disk NAME=FORMAT:PATH`, or `--data-disk-ro`). The image is never
probed again. A guest could rewrite a raw image as a qcow2 header that
names a file on the Mac, so libkrun is never asked to guess
(see `krun_add_disk2`).

`underlayd` adds each disk after the root disk, so Linux sees them as
`/dev/vdb` onwards. Each disk's name is its virtio serial, so its stable
path is `/dev/disk/by-id/virtio-NAME`. Nothing in the guest partitions
or mounts these disks. Before attaching each disk, `underlayd` locks
the image: shared for a read-only disk, exclusive for a writable one. Two
machines can therefore share an image only if both use it read-only.
Snapshots cover the machine's own disk only. A duplicated machine gets
copies of the images in its folder and shares any others. Deleting a
machine deletes the images in its folder and keeps the others.

## Display

Each display assigned to Linux gets a virtio-gpu scanout. The app opens
one window per scanout and passes a `--display` argument for each to
`underlayd`.

⌃⌥⌘W changes all Linux windows between full screen and windowed mode.
The same views keep their scanouts, surfaces and input translators.
The app restores each window’s placement, updates the notch information
and reattaches display links without changing guest display modes.

A return from macOS restores the covering windows on the current Space.
If the key window is still invisible after 400 ms, the app retries.
After another 800 ms it tries a titled window. If that also fails, it
releases input and hides the desktop. Each return has its own identifier.
Leaving Linux, switching modes or starting a new return cancels stale work.

A fully covered scanout still drains the display channel so the library
can show a current preview. Underlay skips layer updates and display link
work for that scanout, then presents its latest complete frame on return.

### Rendering

The guest renders with Vulkan through Venus. On the host, virglrenderer
runs the Venus commands on KosmicKrisp, Mesa's Vulkan driver for Metal.
OpenGL clients in the guest use Zink on top of Venus. There is no
software rendering path.

### Presentation

The guest's scanout buffer is shared memory that only `underlayd` can
see. For each frame, `underlayd` copies the damaged region into an
IOSurface with a GPU blit and sends the app a small Mach message that
names the surface. The app assigns the surface to a Core Animation layer.
The app does no rendering of its own.

A whole frame replaces a single background layer. For small changes the
app adds 256-pixel tiles above that layer, all backed by the newest complete
surface. When the tiles cover more than a quarter of the grid the newest
surface becomes the background. This bounds display references to two
surfaces per scanout. Once the first frame is in place, an empty damage
report leaves those layers untouched. The app still acknowledges the frame.

### Pacing

The guest kernel fences each flush of its primary plane and completes the
page flip when the host signals the fence. `underlayd` releases the fence
on the vsync timeline of the display, which the app reports from a
display link. Each output adjusts how early it releases the next frame
to reduce replacements within a single refresh. The app pauses the
display link after five idle ticks. Pacing is described in detail in
[design.md](design.md#frame-pacing-is-driven-by-the-macs-display).

### Cursor

When the compositor uses the virtio-gpu cursor plane, `underlayd` forwards
the cursor image and its position to a separate layer in the app. A
compositor may also redraw the desktop during pointer motion. A software
cursor travels as part of the frame.

### The notch

In full screen the window covers the panel, including the area either side of
the MacBook's notch, so the guest has every pixel. The rectangle hidden
by the notch is published by the agent on the system bus so that a
desktop can keep it clear:

```sh
busctl get-property org.underlay.Host /org/underlay/Host org.underlay.Host1 Notches
# a(uuuuu) 1 0 1327 0 370 64
```

Each entry is a scanout number followed by x, y, width and height in
pixels. Scanout *n* is the output the guest names `Virtual-(n+1)`. The
property emits `PropertiesChanged` when a display changes, and a display
without a notch is omitted.

### Frame statistics

⌃⌥⌘F shows an overlay (`Stutter.swift`) with:

- the frames displayed and the frames the guest drew in the last second
- a bar per frame for the last three seconds
- the median, 99th percentile and worst frame time
- the time from the guest's flush to the display, broken down by stage
- a count of hitches by cause

A hitch is a gap of more than two and a half vsync periods between frames
that were otherwise arriving at the full rate. Each hitch is attributed
to one of three causes, and only attributed hitches are counted:

| Cause | Meaning |
|---|---|
| `shader` | A draw call waited for the GPU driver to compile a pipeline |
| `host` | The frame arrived more than one vsync before it was shown, or the guest was released late |
| `guest` | The guest took too long to render while the trackpad or a scroll wheel was in use |

Unattributed gaps are reported separately as pauses. Every gap is written
to the app's log with its cause and the timing of the five preceding
frames.

## Input

### Keyboard

Every key event is delivered to the guest, including Command-Q. With the
Accessibility permission, an event tap also captures system shortcuts
such as Command-Tab, Command-Space and Mission Control, and delivers them
to the guest. Without the permission, macOS keeps those shortcuts.

Media keys are sent as the XF86 keys a Linux laptop's keyboard produces.
Brightness and keyboard backlight keys remain with macOS.

The app reserves the Control-Option-Command chords listed in the
[README](../README.md#usage), plus ⌃⌥⌘T, which starts and stops a frame
trace for the benchmarking harness.
The event tap and registered shortcut both route ⌃⌥⌘H through the desktop
switcher. Pointer capture requires a visible key window on the current Space.
The diagnostic report keeps up to 48 recent desktop events in memory.
It excludes key values, window titles and notification text.

### Trackpad and mouse

In windowed mode macOS keeps the pointer. The guest receives absolute
coordinates inside each Linux window.

In full screen with Linux in front, the guest owns the pointer. The trackpad's
touches are forwarded as a multitouch touchpad of the same physical size
(named "Underlay Touchpad"), and the guest's libinput interprets them.
`underlay-guest` configures the touchpad with Apple's defaults:
two-finger click as right click, natural scrolling, and
disable-while-typing.

Other pointing devices appear as a relative mouse named "Underlay Mouse".
Its motion is sent as macOS moves the pointer, with macOS's acceleration,
one point to one of the guest's scaled pixels, so the pointer goes as far
as it would on macOS. The agent gives the mouse libinput's flat profile in
each desktop, so the guest does not accelerate it a second time.

The Mac's own cursor is hidden and detached from the mouse while the app
is in front. When the app loses focus, macOS regains the pointer at the
position of the guest's cursor.

## Sound

The guest has a virtio-snd card with one playback stream and one capture
stream. Playback goes to the Mac's default output device, so the Mac's
volume and output selection apply. Capture uses the Mac's default input
and holds the microphone only while something in the guest is recording.

The base image has no sound server. PipeWire with WirePlumber, installed
by the desktop setup, detects the card as a stereo sink and source.

## Power, sleep and the clock

### Battery

The app reads the Mac's battery state on every power-source change and
every 30 seconds. The agent writes it into the `AC` and `BAT0` power
supplies of the kernel's `underlay_power` module, so UPower and desktop
panels show the charge, the power draw and the time remaining.

### Suspend

The guest cannot perform a real suspend, because libkrun cannot restore
virtio devices afterwards. Suspend is therefore implemented by logind
with its final step replaced: `systemd-suspend.service` runs
`underlay-agent suspend`, which notifies the host and returns when the
host reports the wake.

- Suspend in Linux or Underlay hides the desktop until Resume. macOS
  stays awake. If the Mac sleeps in the meantime, waking it leaves Linux
  suspended. The helper also exits if its agent connection closes.
- A sleep started on the Mac is delayed for up to eight seconds while the
  agent asks logind to suspend, so that screen lockers run first.

### Clock and time zone

The guest's clock stops while the Mac sleeps. `underlayd` sends the Mac's
time to the agent when it connects and after each wake. The agent also
applies the Mac's time zone through systemd-timedated.

### Shutdown

Quitting the app asks the agent to power the guest off, bypassing
shutdown inhibitors. The app waits up to 15 seconds before stopping the
VM. A guest without the agent receives a power-button press instead.

If `underlayd` exits without the guest having powered off, the app shows
the end of `underlayd`'s log and offers to start the guest again.

## Shared folders

Select a machine in the library and choose **Sharing**. Click the folder
icon to reveal its location in Finder. The guest toolbar and Mac status
menu open **Sharing** for the running machine.
Edits are saved to that machine even while another guest runs. For the
running machine, the app tracks requested and effective access separately.

At boot, `underlay-shares.service` mounts virtio-fs devices tagged
`mac-NAME` at `/mnt/mac/NAME`. With `--live-shares`, the daemon also
reserves four empty devices for additions. Each takes at most one new
directory per boot. A retired name or a fifth new directory waits
until restart, when the saved list becomes the boot configuration.

The app serializes changes over `share-live-v1`. Mac paths stay on the
host. The daemon asks agent version 11 or later over `share-agent-v1`
to check a new mount point or unmount the exact existing device. The
agent runs a short-lived systemd service in the system mount namespace.
An open file or working directory can block the unmount. The daemon
also checks the host filesystem worker has finished its requests and
received FUSE_DESTROY before replacing the backend. A second mount can
keep the old backend busy even after the first unmount succeeds.

After a change the daemon updates the CLI and Finder mappings. Linux
can retry a failed mount using the per-boot mapping under
`/run/underlay-shares`. A missing mount does not imply host access has
ended. The app can query the daemon directly after a lost reply. Older
guests and older libkrun builds use the saved list at the next boot.

Run `python3 tests/live_shares.py BASE.img Image KIT` to exercise a
disposable copy, including busy mounts, manual remounts, failure recovery,
slot exhaustion and a second boot.

Shares use libkrun's simplified permission model. Files keep the modes
they have on the Mac, and every file is owned by UID and GID 1000 in the
guest, which is the first account. The owner can be changed with
`underlayd --share-owner UID:GID`.

A libkrun patch lets the guest cache file attributes for one second and
keep cached pages of unchanged files. The effect on common operations,
measured against unpatched libkrun:

| Operation | Patched | Unpatched |
|---|---|---|
| Open, read and close a small file | 66 µs | 205 µs |
| `find` over 5,000 cached files | 7 ms | 300 ms |
| `git status` in a repository | 1 ms | 78 ms |
| Create 5,000 files | 0.84 s | 1.35 s |

Large files are written at about 2 GB/s and read at about 4 GB/s in both
configurations. The cost of the cache is that a change made on the Mac
can take up to one second to appear in Linux.

## Host and guest integration

**Settings → Integrations** controls these features for all machines. [security.md](security.md) lists what the host accepts
from the guest for each of them.

### Port forwarding

The agent reads `/proc/net/tcp` and `/proc/net/tcp6` once a second and
reports the listening ports numbered 1024 and above. `underlayd` asks
gvproxy to listen on the same port on the Mac's `127.0.0.1` and to
forward connections to the guest. The forward is removed when the
listener goes away.

A program that listens only on the guest's loopback address is reached
through a relay port that the agent opens. A port that is already in use
on the Mac is left alone.

Agent protocol 10 waits for the VMM to request `forward-v1` before it
opens relays. When gvproxy restarts, the VMM replays its last snapshot
on a separate worker. The agent sends a datagram to the private gateway
to register an otherwise idle guest.

When an administrator has configured a [socket_vmnet bridge](https://github.com/lima-vm/socket_vmnet)
named `socket_vmnet.bridged.en0` or similar in `/var/run`, the Homebrew
run directory or `/usr/local/var/run`, Resources offers that interface.
Bridging bypasses gvproxy. Linux gets its own LAN address, services
listening on that interface are reachable from the LAN and localhost
forwarding is off. The VMM waits for agent protocol 10 before connecting
the guest to the LAN. Update older guests on the shared network first.
Restart the VM after restarting the external bridge.

### The `underlay` command

`underlay` runs a command in the running guest from the Mac's terminal.
The agent listens on a vsock port, which libkrun exposes to the host as a
Unix socket in the app's temporary directory. The agent starts the
command with `systemd-run` as the first account, in its login shell, with
access to the session bus and the Wayland display when a session exists.

| Invocation | Result |
|---|---|
| `underlay` | A login shell |
| `underlay CMD ARGS` | Runs the command with a terminal and returns its exit status |
| `underlay -u NAME CMD` | Runs the command as another account |
| `... \| underlay CMD` | Standard input and output are passed through |

When run from inside a shared folder, the command starts in the
corresponding directory under `/mnt/mac`.

### `mac-open`

`mac-open` is the agent's binary under another name. It asks the host to
open something on the Mac.

| Invocation | Result |
|---|---|
| `mac-open https://example.org` | Opens the URL in the Mac's default browser |
| `mac-open PATH` | Reveals a file or folder of a shared folder in the Finder |
| `mac-open --app ID` | Opens a Mac application from the allowed list |
| `mac-open --apps` | Prints the allowed applications |

### Mac applications in the Linux launcher

The settings hold a list of Mac applications that Linux is allowed to
open. The agent writes a desktop entry for each into
`/usr/local/share/applications`, so every desktop's launcher lists them.
Each entry runs `mac-open --app ID` and is registered as the handler for
the application's own URL schemes.

### Notifications and media

Messages between the app and a Linux session travel as bridge messages: a
topic and a payload that `underlayd` relays without interpreting. The
agent runs a helper as the user of each graphical session.

- **Notifications.** The helper monitors the session bus for
  `org.freedesktop.Notifications.Notify` calls. The app shows each as a
  Mac notification while Linux is not in front. A random identifier per
  VM boot prevents an old banner from opening an unrelated session.
- **Media.** While Spotify or Music is playing on the Mac, the helper
  registers `org.mpris.MediaPlayer2.underlay` with the current track.
  Playback commands from media keys, panels or `playerctl` are passed
  back to the Mac's player. This integration defaults to on. The host
  listens for playback notifications. On guest startup it queries a
  running player only if macOS already allows Automation for that app.
  Otherwise the next playback notification supplies the track. A playback
  command may trigger the first Automation prompt for that player.

### Clipboard

The Mac's pasteboard and the guest's Wayland selection are synchronised
when the user switches sides. The Mac's contents are sent to the guest
when the app comes to the front, and the guest's most recent copy is
placed on the pasteboard when the app goes to the back. Text and PNG
images are supported, up to 32 MiB.

In the guest, the helper uses the data-control protocol (the `ext` or
`wlr` variant). Compositors that implement it, including Hyprland, sway,
niri and KWin, need no configuration. GNOME does not implement it. There
the helper is an X client of Xwayland instead: Mutter keeps the X
selection and the Wayland one the same, and an X client can watch, read
and own the selection without a window or focus. Large copies move in
pieces with ICCCM's `INCR`.

### Touch ID

Linux follows Touch ID enrollment on the Mac until the user changes
the setting. The app checks enrollment again when it becomes active.
When enabled, the agent adds one line ahead of the password
line in `/etc/pam.d/sudo`, `/etc/pam.d/polkit-1` and the services screen
lockers use (`gdm-password` for GNOME, `kde` for Plasma, `hyprlock`):

```
auth sufficient pam_exec.so quiet /usr/lib/underlay/underlay-agent touch
```

The command asks the agent, the agent asks the app, and the app requests
a fingerprint with LocalAuthentication while Linux is in front. A
successful check satisfies PAM. Any other outcome falls through to the
Linux password, which is never removed from the stack.

A locker's service is answered only for a user who has a session, so
logging in still takes the password. A locker can start asking the moment
it locks, which is when the person leaves, so its request waits in the app
until a key or a click arrives in Linux, and only then is the fingerprint
requested. Dismissing the prompt leaves the password.

### Scrolling direction

The agent applies the Mac's natural-scrolling setting to the guest:
through the compositor's socket in Hyprland and sway, and through the
session bus in KWin and GNOME.

## Disk encryption

A fresh installation can use a whole-disk LUKS2 volume. The app supplies
a clean base to a second, offline builder VM over a read-only share.
`guest/image/encrypt.sh` rejects a nonblank target, formats the new disk,
verifies both key slots and copies the files into an ext4 filesystem.
The copy preserves capabilities and labels. Fedora's subvolumes become
directories. Underlay retains the security module arguments and replaces
partition-specific arguments with the encrypted mapping. The first
account and desktop are created after unlock. Imported disks skip this
step. Existing machines are never converted.

The installer receives a fresh 64-byte random key and a separate recovery
passphrase over a pipe. The daemon supplies them to the installer through
the disk-key port. The app checks completion, LUKS version and UUID before
publishing the disk. Failed builds discard the partial output.

Subsequent boots pass the app's `unlock.img` to the same kernel. The
initramfs checks the LUKS UUID, requests a credential over vsock and
opens `/dev/mapper/root`. A cancelled prompt, unavailable key service or
five rejected credentials powers the VM off. The unlock listener closes
on success. The initramfs trusts the app for the expected UUID. See the
[security notes](security.md#disk-encryption) for key handling and scope.

## Machines and the first run

### Machines

A machine is one Linux installation. Its directory holds the disk image
and `machine.json`, which stores the name, the distribution, the desktop,
the kernel arguments of a machine that boots directly, processor count,
memory, disk size and shared folders. The library, the app's window,
lists the machines and creates, starts, renames, duplicates and deletes
them. Each machine has Overview, Sharing, Resources, Displays and Snapshots
tabs. A Settings menu at the foot of the sidebar opens app preferences.

`LibraryModel` owns one `AppPreferences` instance even with an empty library.
It keeps the running `SettingsModel` wired to the guest when a different
machine is selected. That machine has its own editor. Opening app settings
preserves the selection, while a guest toolbar action targets the running
machine. The restart banner compares saved settings with the booted
configuration and identifies the affected machine and sections.

A duplicate is an APFS clone and takes no additional space until the two
diverge. A snapshot is an APFS clone of the disk as well, kept in the
machine's `snapshots` directory, taken and restored while the machine is
off. One machine runs at a time: starting another powers the running one
off and opens the app again on the new one.

The app opens on the library and starts a machine when asked to. A new
machine uses the same distribution picker as first run. Browsing leaves
a running machine alone. After confirmation, Underlay powers it off and
reopens with just the selected distribution or image path. Account and
disk credentials are collected after this handoff. The library shows disk
preparation progress and then the live console until the requested
session or login screen appears.
See the [first-run review](first-run.md) for recovery and verification. Closing a
window leaves Underlay in the menu bar and preserves the machine's state.
Powering off from Linux, the menu bar or the library reopens the library.
Quit and ⌃⌥⌘Q shut Linux down and exit Underlay.

| Setting | Default |
|---|---|
| `cpus` | All of the Mac's cores but two |
| `memoryMiB` | Half of the Mac's memory |
| `diskGiB` | 128. The disk can be enlarged but not shrunk. |
| `encryptedVolume` | LUKS UUID, present only for encrypted disks. |
| `nested` | Off. Exposes KVM on supported Macs. |

These values are read when the guest starts. The Resources tab
indicates when a change requires a restart.

The balloon reports free 2 MiB blocks. The VMM asks libkrun to replace
their backing pages, returning memory to macOS. For diagnostic comparisons
`underlayd --no-reclaim-memory` uses libkrun's original page reporting.

Nested virtualization starts Linux at EL2 for KVM. The app checks support
through Hypervisor.framework. A machine moved to an unsupported Mac can
have nesting disabled in Resources.

### Building the disk

The app bundle contains an image builder: a kernel and an initramfs that
run `guest/image/build-image.sh` in a temporary VM. On the first run, the
builder:

1. formats the empty disk as ext4
2. downloads the current Arch Linux ARM tarball and verifies its
   signature against the key in `guest/image/archlinuxarm.asc`
3. removes the distribution kernel and installs the guest kit
4. writes `machine.conf` with the whole-disk root arguments

For another distribution the builder runs `guest/image/import-image.sh`
instead, which:

1. downloads the distribution's cloud image and its checksum file
2. verifies the checksum file's signature against the keys in
   `guest/image/keys` (Fedora and Ubuntu sign theirs; Debian's is
   unsigned and is trusted to HTTPS), and the image against the checksum
3. writes the image to the disk with `qemu-img`
4. finds the root file system, installs the guest kit into it, removes
   the distribution's kernels and cloud-init's first-boot work
5. relabels the files it wrote where the system uses SELinux
6. writes `machine.conf`: the system's name and the kernel arguments

A disk image of the user's goes through steps 3 to 6.

The builder keeps a base image per distribution and clones it for each
new machine. After a month it tries to refresh the image. A cached
base saves the image download. Installing desktop packages still needs a network.

### First-run window

The library checks macOS Accessibility, microphone and camera access
before creating, importing or duplicating a machine. Each grant requires
a user action. Revocation leaves existing disks accessible and blocks
new provisioning. The app checks again before writing the disk.
Camera sharing is off by default. Each machine has a separate switch in Sharing.

The user selects a distribution, desktop or console, account, login mode
and disk protection. Once Linux starts, the library shows its console
until the session is ready. Imports keep their existing accounts and skip
desktop provisioning.

The app sends account details to the agent in memory. The guest reads
them from a root-only file on tmpfs and removes the file. If no account
arrives, the guest asks for one on its console. For a desktop install,
`firstboot` records the desktop and username in
`/var/lib/underlay/pending-desktop` before marking the account created.
The pending file permits another attempt on reboot. It is removed when
`setup-desktop` succeeds.

### Desktop setup

`firstboot` runs `/usr/lib/underlay/setup-desktop` with the chosen
desktop. On Arch it installs the following from Arch's repositories:

| Choice | Installed |
|---|---|
| Every choice | PipeWire with WirePlumber, NetworkManager, rtkit, fonts and Chromium |
| KDE Plasma | Plasma and its companions, started from the login shell on the first console |
| Hyprland | Hyprland with a complete starting configuration, started the same way |
| GNOME | GNOME with GDM, because GNOME Shell requires a session that logind classifies as graphical |
| None | Nothing further |

On the other distributions it installs the distribution's own desktop
groups and a browser: `@gnome-desktop` or `@kde-desktop` on Fedora,
followed by the switch to the Workstation or KDE edition;
`ubuntu-desktop-minimal` or `kubuntu-desktop` on Ubuntu; `gnome-core` or
`kde-plasma-desktop` on Debian. Hyprland is offered on Arch only.

A starting configuration is written to the account's home directory only
where the desktop's defaults do not suit the machine. Existing files are
never overwritten, and package updates do not touch them.

Plasma and GNOME start with their idle timers disabled, because time
spent in macOS would otherwise count as idle time in the guest.

## Guest package updates

All distributions take the app's kit at boot. An interrupted update
leaves the previous version marker in place so the next boot retries.

## Files on the Mac

| Path | Contents |
|---|---|
| `~/Library/Application Support/Underlay/machines/ID/disk.img` | A machine's disk |
| `~/Library/Application Support/Underlay/machines/ID/machine.json` | A machine's settings |
| `~/Library/Application Support/Underlay/machines/ID/disks/` | Additional disk images made for a machine |
| `~/Library/Application Support/Underlay/base-DISTRO.img` | The base image that new machines are cloned from |
| `~/Library/Logs/Underlay/underlayd.log` | The VMM's log |
| `~/Library/Logs/Underlay/console.log` | The guest's serial console |
| `~/Library/Logs/Underlay/image-build.log` | The image builder's console |

Application-wide settings are stored in the app's user defaults.
