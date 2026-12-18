<p align="center">
  <img src="site/media/icon.png" width="128" alt="">
</p>

<h1 align="center">Underlay</h1>

<p align="center">
  Linux on an Apple silicon Mac, full screen, as a single Mac app.
</p>

Underlay runs Arch Linux, Fedora, Ubuntu or Debian in a virtual machine
and gives it the whole display, the keyboard and the trackpad. Linux renders on the Mac's
GPU at the panel's refresh rate. macOS keeps running underneath and
provides the drivers, the GPU and power management, and it is one
keystroke away.

Before creating or importing a machine, grant Underlay **Accessibility**,
**Microphone** and **Camera** access in macOS. Camera sharing stays off
until you enable it for a machine. If you revoke a permission,
existing machines remain available. Restore access in **Settings → Permissions**
before creating another machine.

On first run, hold **Control–Option–Command** and press **H**. Release
the keys to continue. This shortcut switches between Linux and macOS.
To practice again, open **Settings → Shortcuts → Practice Switching**.

Choose a distribution and desktop, then create a Linux account. Underlay
downloads the image, prepares the disk and shows the live Linux console
during installation. Click the preview to open Linux.

To add another machine, click **+** beside **Machines** or choose
**File → New Machine** (⌘N). You can browse distributions while Linux
runs. Underlay asks before powering off the running machine.

## Library and settings

Select a machine to see its current resources and sharing status in
**Overview**. **Sharing** controls folders, the camera and USB devices.
**Resources** covers processors, memory, disk, additional disks,
networking and nested virtualization. **Displays** sets a layout for this machine. **Snapshots**
saves and restores its disk while the machine is off.

Open **Settings** at the bottom of the sidebar for preferences that apply
across machines. Choose **Permissions**
for Mac access and Touch ID in Linux, **Integrations** for the clipboard,
Mac apps and port forwarding, or **Display Defaults** for the shared layout.
A restart prompt names the affected machine and the changes still pending.

To troubleshoot graphics or startup problems, open **Settings → General**
and choose **Review** under **Diagnostics**. You can inspect the report
before saving it locally. Underlay never sends it automatically.

If you’ve set up Touch ID on the Mac, Linux uses it by default for
administrator requests and screen unlock. You can still use your Linux
password. Saving a disk unlock key in Keychain is a separate choice.

By default, Linux displays the current Music or Spotify track and can
control playback. macOS may ask for permission the first time you use
a playback control. Turn this off in **Settings → Integrations**.

Nested virtualization is off by default because it can slow down Linux
even when no inner VM is running. To use KVM on a supported Mac, turn
on **Resources → Nested virtualization** and restart the machine.

## Features

| Area | What Underlay provides |
|---|---|
| Display | A Wayland desktop at the panel's native resolution and 120 Hz, paced by the Mac's vsync. External displays are supported. |
| Graphics | Vulkan 1.4 on the Mac's GPU through Venus and KosmicKrisp, and OpenGL 4.6 through Zink. |
| Input | Every key reaches Linux, including system shortcuts and media keys. The trackpad is passed through as a multitouch touchpad, so scrolling, tapping and gestures are handled by libinput. |
| Distributions | Arch Linux, Fedora 45, Ubuntu 26.04 LTS and Debian 13, each installed from the distribution's own image and checked against its signature. A Linux disk image you already have can be imported. |
| Boot | Direct kernel boot on every distribution. Encrypted disks unlock before Linux starts its services. |
| Hardware | Sound, the microphone, networking, the battery, the lid, sleep, the clock and the time zone. |
| Storage | A sparse disk that grows on demand. New installations can use LUKS2 with a passphrase and optional Touch ID. Up to eight additional qcow2 or raw disks, either new or existing images, which Linux sees at `/dev/disk/by-id/virtio-NAME`. |
| Shared folders | Edit access under Sharing while Linux runs. Close files in Linux and retry if a folder is busy. Add up to four new folders per boot. Restart for additional folders or to reuse a removed name. |
| Camera and microphone | Set [camera sharing](docs/camera.md) per machine, even while it’s off. Microphone permission applies to all machines. Manage macOS access in **Settings → Permissions**. |
| Virtualization | Enable KVM under Resources for any distribution on supported Macs. |
| Clipboard | One clipboard for text and images, synchronised when switching between Linux and macOS. |
| Gamepads | Use up to four [Mac controllers](docs/peripherals.md) while Linux has focus. |
| Networking | Forward Linux ports to `localhost` on the Mac or use an existing [socket_vmnet bridge](docs/architecture.md#port-forwarding). |
| Command line | `underlay CMD` runs a command in Linux from the Mac's terminal. `mac-open` in Linux opens a URL, a shared file or a Mac application. |
| Desktop integration | Mac applications in the Linux launcher, Linux notifications on the Mac, the Mac's media player exposed over MPRIS, and Touch ID for `sudo`, polkit and the lock screen. |
| Machines | Keep multiple installations and run one at a time. Choose GNOME, KDE Plasma or a console on any distribution. Arch Linux also offers Hyprland. |

### Known limitations

- [USB sharing](docs/peripherals.md) requires an explicit Terminal command. USB audio and video transfers are unsupported.
- Video decoding is not hardware accelerated.
- Machines made with the old Arch EFI boot path require their original version of Underlay.

## Requirements

- A Mac with Apple silicon
- macOS 26 or later
- A network connection for the first run, which downloads between 1 and 3 GB
  depending on the desktop chosen

## Installation

1. Download `Underlay.dmg` from the
   [latest release](https://github.com/seg6/underlay/releases/latest).
2. Drag Underlay to the Applications folder and open it.
3. macOS blocks the first launch. Allow it from Terminal:

   ```sh
   xattr -dr com.apple.quarantine /Applications/Underlay.app
   ```

   Or open System Settings, go to Privacy & Security and choose Open Anyway.
4. Follow the first-run window. Setup takes a few minutes, most of it
   downloading packages.

## Usage

Press **⌃⌥⌘W** to switch between full screen and resizable windows while
Linux is running. All Linux displays switch together. Your apps stay open
and each window returns to its previous size and position.

In full screen, push the pointer against the middle of the top edge and
choose **Exit Full Screen**. In a window, choose **Enter Full Screen** in
the toolbar. You can also use the Underlay menu bar icon on the Mac.

Underlay sends keys to Linux and reserves these Control-Option-Command shortcuts.

| Shortcut | Action |
|---|---|
| ⌃⌥⌘H | Switch between Linux and macOS |
| ⌃⌥⌘W | Enter or exit full screen |
| ⌃⌥⌘, | Open Underlay's settings |
| ⌃⌥⌘S | Suspend Linux and switch to macOS |
| ⌃⌥⌘R | Restart Linux |
| ⌃⌥⌘Q | Shut Linux down and quit |
| ⌃⌥⌘D | Switch the display under the pointer between systems in full screen with multiple displays |
| ⌃⌥⌘F | Show or hide frame statistics |

Hold Control–Option–Command in Linux to see the keys for switching to
macOS, changing window mode, opening Settings, suspending, restarting
and powering off.
Open **Settings → Shortcuts** for the full list.

Closing a window leaves Underlay in the menu bar. Choose **Open Linux**
to return to a running machine. **Suspend** in Linux or Underlay pauses
the Linux desktop and leaves macOS awake. Choose **Resume Linux** or
press ⌃⌥⌘H to return. Linux system services can still run while suspended.
**Power Off** returns to the library. **Power Off Linux and Quit** exits Underlay.

During your first installation, you can add the `underlay` command to
Terminal on the Mac. You can also install it later in **Settings → General
→ Terminal**. Underlay creates a link at `/usr/local/bin/underlay` and
leaves existing files alone. Once Linux is running, try these commands in
Terminal.

```sh
underlay                  # a login shell in Linux
underlay make -j8         # run one command; the exit status is the command's
tar c . | underlay tar x  # pipes work in both directions
```

To protect a new machine, choose **Encrypt** under **Disk encryption** during setup. Keep
the disk passphrase safe. Changing your Linux password does not change it.
Encryption is available for all four distributions during creation.
Imported and existing disks are left as they are. [What encryption covers](docs/security.md#disk-encryption).

The guest is an ordinary installation of its distribution, updated with
`pacman`, `dnf` or `apt` as usual. Underlay supplies and updates the kernel,
its modules and the guest tools for every distribution.

## Building from source

Building needs Xcode's command-line tools, Rust and a few Homebrew
packages on the Mac, and an Arch Linux ARM machine for the guest kernel
and packages. [docs/building.md](docs/building.md) has the full
instructions.

```sh
vendor/build.sh     # libkrun, virglrenderer and KosmicKrisp with this project's patches
dist/dev-build.sh   # underlayd and the app
```

## Documentation

| Document | Contents |
|---|---|
| [Architecture](docs/architecture.md) | The components, the repository layout and how each subsystem works |
| [Building](docs/building.md) | Building the host, the guest packages, the disk image and the app bundle |
| [Design decisions](docs/design.md) | The significant technical choices and the alternatives that were considered |
| [Security](docs/security.md) | The trust boundary between the guest and the host |
| [Patches](docs/patches.md) | The patches carried on libkrun, virglrenderer, Mesa and the Linux kernel |
| [Benchmarking](docs/benchmarking.md) | The measurement harness and its suites |

## Support

Underlay is free. If it is useful to you, you can support its development on
[Ko-fi](https://ko-fi.com/seg6_).

## Licence

Underlay is licensed under the GNU General Public License, version 3. See
[LICENSE](LICENSE).

The patch series modify other projects and remain under those projects'
licences: `patches/libkrun` is Apache-2.0, `patches/mesa` and
`patches/virglrenderer` are MIT, and the kernel patches in `guest/kernel`
are GPL-2.0.

Underlay is an independent project. It is not affiliated with Arch Linux,
Arch Linux ARM, Fedora, Red Hat, Ubuntu, Canonical, Debian or Apple. Their
names are their owners' trademarks and are used here to say what the app
installs.
