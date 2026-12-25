# Security

This document describes the trust boundary between the guest and the
host: what the guest can cause the host to do, and what the host gives
the guest.

## Threat model

The guest belongs to the user, but it is the less trusted side. It runs
whatever the user installs from its repositories, the AUR, Flatpak and
the web. The host
must therefore remain safe if the guest is fully compromised, including
its root account and its kernel.

Three properties follow from this:

- The host never executes a command supplied by the guest.
- Every request the host accepts from the guest is listed in this
  document and has explicit limits.
- Any message from the guest that is not listed is ignored.

The Mac's own lock screen is the security boundary for physical access.
The full-screen window is not: the escape chord leaves it, and anyone at
an unlocked Mac can use macOS.

## Requests the host accepts from the guest

Requests arrive either on one of the agent's vsock ports or, from a
session helper through the agent, as bridge messages on the control
socket. None of them is authenticated, because the host cannot
distinguish a compromised guest from a legitimate one. Each is bounded
instead.

| Request | Who in the guest can send it | Limits on the host | Setting |
|---|---|---|---|
| Protocol version | The agent | Can only lower the version the host speaks. One per connection. | None |
| Setup and mount replies | Root | Match the current request and interpret only known setup states or share tags. | None |
| Camera frames | A process with access to the guest camera | One frame per request from a machine with [camera sharing](camera.md) enabled. | Off by default, saved per machine |
| USB transfers | Guest kernel | The helper takes exclusive control of the selected device. See [USB handoff](peripherals.md). | Manual per device |
| Clipboard contents | Any process that can set the Wayland selection | One copy is kept, up to 32 MiB. It reaches the pasteboard only when the user leaves the app. | `clipboard` |
| Listening ports | Root | Forwarded on the Mac's `127.0.0.1` only, for ports 1024 and above, to the guest's own address. At most 128 ports. | `forwardPorts` |
| Open a URL or reveal a path | Any process | `http` and `https` only. A path is revealed in the Finder and never opened, and only if it resolves inside a shared folder. One request per 300 ms. | `openOnMac` |
| Open a Mac application | Any process | Only applications on the user's allow list, by bundle identifier. A URL is passed only in a scheme that the application declares, and never `file`, `http` or `https`. | `openOnMac` |
| Show a notification | Any process on a session bus | Text only, truncated. Five in ten seconds. Shown only while Linux is not in front. Clicking it only brings Linux forward. | `noticesOnMac` |
| Control the Mac's media player | Any process on a session bus | Six fixed commands (play, pause, play/pause, stop, next, previous), sent only to Spotify or Music, and only to the one that last reported playing | `mediaInLinux`, on by default |
| Request Touch ID | Any process | See [Touch ID](#touch-id). One prompt at a time, only while Linux is in front. | `touchID`, on when Touch ID is set up |
| Request the disk key | The boot initramfs | See [Disk encryption](#disk-encryption) | None |

### Notes

**Port forwarding.** A forwarded port gives programs on this Mac access
to a service that the guest chose to listen with. gvproxy listens on
`127.0.0.1` only and never on the Mac's other addresses, so the service
is not exposed to the network through that forward.

**Bridged networking.** Selecting a bundled bridge or an existing socket_vmnet
bridge puts Linux on that network. Services bound to its LAN address may be reachable
from other machines. Underlay disables its localhost relays and waits for
an agent that supports this restriction before passing Ethernet traffic.
If the service stops, Underlay discards traffic during the outage and
retries the same socket path. A replacement must have the original socket
owner and service user ID. Underlay does not switch to a different
interface or enable port forwarding during recovery. The guest remains
responsible for its own firewall.

**Revealing files.** Revealing a file in the Finder executes nothing.
Opening it could run whatever the guest wrote into a share, so the host
does not open files.

**Clipboard.** The guest cannot write to the pasteboard while the user is
working in macOS. It can only determine what the user finds there after
leaving Linux. In the other direction, the Mac's clipboard is sent to the
guest only when the user switches to it.

**Media metadata.** Underlay shares the title, artist, album and playback
state of the current Music or Spotify track with Linux by default.
Turn off **Control Music and Spotify from Linux** in Settings → Integrations
to stop sharing this information and accepting playback commands.

## Requests the guest accepts from the host

The host sends the guest power-off requests, the clock, the notch
geometry, the battery state, the Mac's time zone and scrolling direction,
the first account, and sleep notifications.

The `underlay` command on the Mac runs commands in the guest as any of
its accounts. It reaches the agent through a socket in the app's
directory under the user's temporary directory, which has mode 0700, so
only the Mac's user can run it. The agent accepts commands from the
host's vsock address only.

## What the host gives the guest

**The kernel and guest kit.** The app supplies the kernel. Every guest
installs the matching modules and tools from the read-only kit share as
root before device discovery. The guest trusts the signed host bundle.

**The system itself.** The app downloads what it installs over HTTPS from
the distribution's own servers and checks it before use: Arch Linux ARM's
tarball against its detached signature, Fedora's image against a
checksum file signed with Fedora's release key, Ubuntu's against a
checksum file signed with Ubuntu's cloud image key. The keys are in
`guest/image`. Debian publishes its cloud images' checksums unsigned, so
a Debian image is only as trusted as the HTTPS connection to
`cloud.debian.org`. A disk image the user imports is not checked at all:
it is the user's.

**Shared folders.** Only the folders selected by the user are shared.
None are shared by default. Root in the guest can do in a writable share
whatever the Mac's user can do there, and no more, because `underlayd`
runs as that user. macOS still asks for consent before the first access
to Desktop, Documents or Downloads. Read-only shares are enforced by
`underlayd` and not by the guest.

The app asks the running VM to apply permission changes and removals.
The host refuses to switch a share while its filesystem session is
active or a request is in flight. Open files can therefore keep the
previous access in effect. Close them and retry, or stop the machine to
end access. A successful revocation removes the host directory from
the device. Data already copied into Linux remains there.

New live shares use empty devices with no host path until the Mac
authorizes a folder. The guest cannot select a Mac path or change
permissions by reporting that it mounted or unmounted a folder. A
failed remount leaves the host’s effective permissions in place.

**The first account.** The password entered in the first-run window
crosses to the guest once. It is held in memory by the app and by
`underlayd`, which drops it after sending and never logs it. The agent
writes it to a root-only file on a tmpfs for the first-boot service,
which reads it, deletes it and passes it to `chpasswd`. Only the hash
reaches the disk. The guest creates the account only if it has none.

## Touch ID

Underlay enables Touch ID for Linux authentication when a fingerprint
is enrolled on the Mac. An explicit choice in Settings → Permissions
takes precedence. This setting never saves a disk key.

When enabled, PAM's `sudo` and `polkit-1` services and the screen lockers'
ask the agent, which
asks the app, which performs a LocalAuthentication check restricted to
biometrics. The prompt on the Mac names the service and the account, and
appears only while Linux is in front.

- A successful check stands in for the Linux password in those services:
  `sudo`, polkit, and the screen lockers of GNOME, Plasma and Hyprland.
- Any other outcome leaves PAM asking for the password. The password is
  never removed from the PAM stack.
- A guest process that requests a check on its own gains only the prompt.
  The result is returned to the requesting process and is useful only to
  PAM.
- A screen locker is answered only for a user who is logged in, and the
  fingerprint is requested only once a key or a click arrives in Linux
  while it is in front.

## Disk encryption

The installer creates two LUKS2 slots. The recovery passphrase lives
in memory during setup. The app can save a separate random key in the
Mac's login keychain when the user chooses Touch ID. The first boot
uses the freshly generated key once. Later starts require a successful
LocalAuthentication biometric check in the app before it reads that
key, or the disk passphrase. The biometric check is enforced by the app.
Selecting **Use Disk Passphrase**, unavailable biometrics, or a missing
key leads to recovery. Cancelling either prompt ends the boot. There
are five unlock attempts per boot, including any rejected saved key.

Forgetting the saved key affects every copy with the same volume UUID.
The passphrase slot remains usable. Deleting a machine removes the saved
key only after the last known copy in the library is gone. If another
disk has unreadable metadata, Underlay keeps the key as a precaution.
Backups outside the library still require the recovery passphrase.

Only the installer and encrypted boots get a key port. The Mac listener
checks that the Unix peer is the local VMM process. The app checks the
control socket peer against the process it launched before exchanging
frames. It answers only for the current volume, process and attempt. The host
supplies the kernel and initramfs. The guest agent cannot forward an
unlock request over its desktop bridge. Disk messages are excluded from
bridge tracing.

The encrypted disk protects guest files at rest. The host remains
trusted. VM settings, saved display previews, installer logs, shared
Mac folders and the clean distribution cache are outside the volume.
Block discard keeps sparse disks small and can reveal allocation patterns.
Disk copies share the original keys. Losing the passphrase and the
saved key makes the contents inaccessible.

## Screen locking

A screen locker in the guest locks the guest's session and nothing on the
Mac. It asks for the Linux password.

Programs in the guest continue to run, and keep their network access,
while the Mac is locked.
