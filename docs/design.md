# Design decisions

This document records the technical decisions that shaped Underlay where
there was a real alternative. Each entry gives the context, the decision,
the alternatives that were considered, and the conditions under which the
decision should be reconsidered.

Measurements were taken on a 14-inch MacBook Pro with an M4 Pro, using
the harness described in [benchmarking.md](benchmarking.md).

## Contents

**Platform**

1. [One direct boot path](#one-direct-boot-path)
2. [Distribution images and guest kit](#distribution-images-and-guest-kit)
3. [The platform exposes standard Linux interfaces only](#the-platform-exposes-standard-linux-interfaces-only)
4. [The VMM is built on libkrun 1.19](#the-vmm-is-built-on-libkrun-119)
5. [A guest agent handles what no device covers](#a-guest-agent-handles-what-no-device-covers)
6. [The desktop is installed at first run](#the-desktop-is-installed-at-first-run)
7. [What Underlay changes in a desktop](#what-underlay-changes-in-a-desktop)

**Graphics**

8. [Vulkan through Venus and KosmicKrisp](#vulkan-through-venus-and-kosmickrisp)
9. [Frames reach the app as IOSurfaces](#frames-reach-the-app-as-iosurfaces)
10. [Frame pacing is driven by the Mac's display](#frame-pacing-is-driven-by-the-macs-display)
11. [Built-in and external displays are both supported](#built-in-and-external-displays-are-both-supported)

**Input**

12. [The trackpad is passed through raw](#the-trackpad-is-passed-through-raw)
13. [The host draws the guest's cursor](#the-host-draws-the-guests-cursor)
14. [Media keys go to the guest](#media-keys-go-to-the-guest)

**Integration**

15. [The clipboard is synchronised on switching](#the-clipboard-is-synchronised-on-switching)
16. [Suspend goes through logind](#suspend-goes-through-logind)
17. [Idle timing belongs to the Mac](#idle-timing-belongs-to-the-mac)

**Project**

18. [One Cargo workspace for host and guest](#one-cargo-workspace-for-host-and-guest)
19. [The harness uses public tools only](#the-harness-uses-public-tools-only)

---

## One direct boot path

The app supplies the patched arm64 kernel and its matching modules for
every distribution. Underlay builds libkrun without firmware. This avoids
a second boot path and a stall seen when the old Arch firmware started at
EL2. On the same Mac, the same Arch kernel booted directly and created a
KVM VM with a 36-bit IPA. Nesting remains optional.

The cost is that Arch kernel updates now arrive with the app. Existing EFI
disks have no direct boot metadata. Keep their original app to run them.

## Distribution images and guest kit

Arch comes from the signed Linux ARM tarball. Fedora, Ubuntu and Debian
use their cloud images. Every builder reports the kernel arguments for
its disk and installs the kit. The kit supplies modules and guest services
early in boot, including during an app update. Distributions keep their
own package managers, repositories and desktop choices. This avoids a
separate boot loader, kernel packaging and update stack per distribution.

## The platform exposes standard Linux interfaces only

**Context.** A desktop shell is installed on top of the guest. Adding
shell-specific integration would tie the platform to one shell.

**Decision.** The platform offers what any Linux laptop offers, and
nothing in it names a shell:

| Capability | Interface |
|---|---|
| Battery and mains power | `power_supply`, read by UPower |
| Lid | `SW_LID` |
| Touch ID | PAM, ahead of the password in `sudo`, `polkit-1` and the screen lockers' services |
| Notifications | `org.freedesktop.Notifications` |
| The Mac's media player | MPRIS |
| Mac applications | Desktop entries |
| The notch's rectangle | A D-Bus property on `org.underlay.Host`, because Linux has no standard device for it |

**Consequences.** Any desktop runs unchanged. Benchmarks are taken on
Hyprland without a shell, so a shell's cost is not attributed to the
platform.

**Reconsider if** a shell needs something from the host that neither a
standard device nor a generic D-Bus property can carry.

## The VMM is built on libkrun 1.19

**Context.** libkrun's `main` branch is version 2.0. It has a new builder
API that its own README describes as unstable, no virtio-snd, no bundled
EDK2, and a display path that is only reachable through vhost-user, which
is Linux-only.

**Decision.** Underlay builds on the `stable-1.19.x` branch with a patch
series, described in [patches.md](patches.md). That branch has the
display, input and sound support the project needs, although each
required work: the display backend copied every frame through the CPU and
had no fence, `SET_SCANOUT_BLOB` was not handled, and sound had only a
PipeWire backend.

**Reconsider when** 2.0 is released, or when its display API gains a
handle type that a macOS backend can present without a copy.

## A guest agent handles what no device covers

**Context.** Two things the guest must be told have no standard device.

- *Shutdown.* The power key is the only signal available, and desktops
  intercept it to show a dialog or to suspend.
- *The clock.* The guest's counter stops while the Mac sleeps, so the
  guest wakes with a clock that is behind until NTP corrects it.

**Decision.** `underlay-agent`, a small daemon in the guest, connects to
the host over vsock. It powers the guest off regardless of inhibitors and
sets the clock when it connects and after each wake. It is also where the
rest of the host and guest integration lives.

**Alternatives.**

- *The QEMU guest agent* needs a virtio-serial port, which libkrun does
  not provide, and a far larger protocol.
- *No agent*, relying on NTP and the power key, leaves both problems in
  place.

**Consequences.** A guest without the agent still works. The power key is
pressed for shutdown, and integration features are unavailable.

**Reconsider if** a function of the agent gains a standard device.

## The desktop is installed at first run

**Context.** A plain Arch console is the correct base image but a poor
first experience. Sound needs a server, and a desktop's network settings
need NetworkManager.

**Decision.** The image contains no desktop. The first run asks which
desktop to install (GNOME, KDE Plasma or none, and Hyprland on Arch),
and the guest installs it from its distribution's repositories on its
first boot, together with a sound server, NetworkManager, fonts and a
browser.

**Alternatives.** Including one desktop in the image would make the
choice for everyone and would age with the image. Including three would
triple its size.

**Consequences.**

- What is installed is current. The cost is a download of one to two
  gigabytes and a few minutes, once.
- Each desktop receives a starting configuration only where its defaults
  do not suit the machine. Hyprland receives a complete one, because it
  ships without a bar, a launcher or usable key bindings. Plasma and
  GNOME receive trackpad settings. The files are written once, never over
  an existing file, and are not touched by updates.
- Plasma and Hyprland start from the login shell on the first console,
  without a display manager. GNOME uses GDM, because GNOME Shell requires
  a session that logind classifies as graphical.
- `setup-desktop` is a convenience. Removing it changes nothing else in
  the platform.

## What Underlay changes in a desktop

**Context.** Underlay runs any desktop, including one on a disk brought
from elsewhere, and some of what it does changes what those desktops
meet: displays move between Linux and macOS, the mouse's motion arrives
already accelerated by macOS, and the person spends time in macOS that
the desktop sees as idleness. Each desktop has its own settings and its
own internals for these, and code that reaches into them breaks with the
desktop's next release.

**Decision.** In order of preference:

1. What Linux is told about the machine is fixed at the device: a
   display's physical size in its EDID, the Mac's battery as a power
   supply, page flips paced by the Mac's display.
2. What follows from Underlay's own behaviour is handled by the agent
   through interfaces desktops share (an idle inhibitor while Linux does
   not have the input, logind for suspend), so a brought disk is covered
   as well as one the app set up.
3. Where no shared interface exists, the agent speaks to a desktop
   directly, only to undo what Underlay itself caused, and leaves
   anything else alone: libinput's flat profile for the mouse, a Plasma
   panel moved to a screen there is when none is on one.
4. Settings that follow the Mac (scrolling, the time zone) are applied
   the same way, and each can be switched off in the app.
5. Preferences are the person's. A desktop the app sets up gets a
   starting configuration, written once; a brought disk keeps its own,
   and what it lacks (a Mesa too old for Venus) is said in the app, not
   changed on the disk.

**Alternatives.** Patching the desktops would mean carrying our own
packages of each for every distribution. Doing nothing leaves people to
find the setting each time (a missing panel, a locked screen on return).

**Consequences.** The direct cases (3) are tied to a desktop's internals
and are checked when a desktop's new release is tested.

**Reconsider if** a desktop gains a shared interface for one of them, or
fixes the behaviour itself.

---

## Vulkan through Venus and KosmicKrisp

**Context.** The guest needs Vulkan, OpenGL for compositors and most
clients, and dma-buf to share buffers between clients, the compositor and
the display. Both Vulkan drivers available on macOS, MoltenVK and
KosmicKrisp, can run Venus. Neither supports fd or dma-buf external
memory, DRM format modifiers or transform feedback. Both support
`VK_EXT_external_memory_host`.

**Decision.**

- *Renderer.* Upstream virglrenderer, with the render server in thread
  mode so that it stays in one process. It provides Vulkan 1.4 and
  already backs host-visible memory with shared memory imported as host
  memory, which the VMM can map into the guest.
- *dma-buf.* Emulated on top of that shared memory. The renderer
  advertises the fd, dma-buf, foreign-queue and modifier extensions to
  the guest, with `DRM_FORMAT_MOD_LINEAR` as the only modifier. Linear
  buffers are also what the host needs to display a guest buffer without
  conversion.
- *OpenGL.* Zink on Venus. Without transform feedback, Mesa limits Zink
  to GL 2.1 and GLES 2.0, which Hyprland cannot run on. The guest sets
  Mesa's version overrides to GL 4.6 and GLES 3.2.

**Alternatives.** The virglrenderer fork that libkrun 1.19 was written
against limits the guest to a Vulkan 1.3 device without
`VK_KHR_maintenance5`, which Zink requires.

**Consequences.**

- KosmicKrisp rejects colour attachments on linear images, because it
  implements input attachments with array views, which Metal does not
  allow on linear textures. It is patched to allow colour attachments and
  reject input attachments instead.
- Hyprland runs at 2560×1440, a GLES client renders at 120 frames per
  second, and the VMM uses about 2% of one core with the desktop idle.
- There is no software rendering fallback.

**Reconsider if** KosmicKrisp gains dma-buf or modifier support, if a
client needs input attachments on shared buffers, or if the version
override breaks an application that depends on transform feedback.

## Frames reach the app as IOSurfaces

**Context.** The app owns the windows and `underlayd` owns the VM, so
every frame crosses a process boundary. The guest's scanout buffer is
shared memory that only `underlayd` can see, and an IOSurface cannot be
created over existing memory with public API.

**Decision.** `underlayd` blits each frame into an IOSurface and sends it
to the app, which assigns it to a Core Animation layer. IOSurfaces travel
as Mach ports, so the app registers a Mach service and passes its name to
`underlayd`. Surfaces are sent once per display mode, and each frame is a
small message that names one of them.

**Alternatives.**

| Option | Outcome |
|---|---|
| `underlayd` draws into a `CAMetalLayer` hosted by the app through `CALayerHost` | Rejected: private API |
| The guest renders directly into IOSurface memory | Deferred: requires virglrenderer to allocate scanout blobs from IOSurfaces |
| Copy rows on the CPU into a `CGImage` | Rejected: 111% of one core at 120 frames per second |
| GPU blit into an IOSurface | Chosen: 43 to 56% of one core, nearly all of it the guest's own rendering. The present holds the GPU worker for about 0.7 ms at 3024×1964. |

**Refinements.**

- *Damage.* Each frame carries the region that changed. `underlayd`
  copies only that region, so a blinking cursor costs a few pixels. A
  kernel patch keeps the damage intact across page flips.
- *Tiles.* In an earlier test, a 40-pixel animation used 0.8 ms of GPU
  time per frame on a single full-screen layer and 0.14 ms with tiles.
  For small updates the app overlays 256-pixel tiles on a static background.
  When the compositor reports full-screen damage, the app replaces the
  background directly, avoiding a layer update for every tile.
- *Direct scanout.* The kernel offers ARGB and ABGR formats on the
  primary plane, so a compositor can place a full-screen client's buffer
  on it directly. `underlayd` converts channel order with a compute
  kernel. Full-screen Chromium running the WebGL Aquarium at 120 frames
  per second then uses 46 to 49% of the GPU instead of 52 to 54%.
- *Shader cache.* Metal compiles each shader the first time it is used,
  which stalls a frame for 10 to 50 ms. KosmicKrisp logs every shader it
  compiles, and `underlayd` compiles the whole log on background threads
  at start: 206 shaders in 36 ms when they are already cached. A shader
  that has never been seen still stalls once.

**Reconsider** the zero-copy path if the blit becomes visible in the
`frames` suite.

## Frame pacing is driven by the Mac's display

**Context.** A compositor draws when its page flip completes. The
virtio-gpu driver completes flips on its own vblank timer, which runs at
the guest's notion of 120 Hz. Its phase drifts against the Mac's vsync by
a full period roughly every five minutes. Depending on the phase at boot,
between 97 and 120 of every 120 frames were displayed. The rest were
replaced before any vsync showed them.

**Decision.** The Mac's display paces the guest.

1. The guest kernel fences every flush of its primary plane and completes
   the page flip when the host signals the fence.
2. libkrun holds that fence while the display backend has a pending
   frame for the output.
3. The app supplies vsync times from the display link. `underlayd`
   uses them to schedule the release, or releases on the app's report
   when the timeline has gone idle.

A fast guest can finish a second frame before the refresh that was
meant to show the first. Count changes to a visible marker at each
refresh to detect both replacements and repeated content. See the
[Wayland tests](../tests/graphics/README.md#sustained-scrolling).

**Tuning.** Releasing the guest exactly at the vsync left it too little
time. Its round trip takes about 5 ms, and it missed up to 71 vsyncs in
30 seconds. Releasing 2 ms before the vsync that shows the current frame
produced 119.9 frames per second with no missed vsyncs. Leads of 3 and
4 ms were no better.

When two consecutive frames return in under 2.5 ms, the VMM shortens
that output's head start to 0.5 ms. It goes back to 2 ms when a frame
takes at least half a refresh period, or when the output or timeline
resets. A single quick frame after a slow one leaves the timing alone.
The decision uses existing release and arrival timestamps. It adds
no polling, interpolation or texture reads.

**Consequences.** A frame that the app never reports is released after
50 ms, so a hidden window slows the guest to 20 frames per second and
does not stop it. A guest without the kernel parameter, or
`underlayd --pace guest`, uses the guest's timer as before.

**Reconsider if** the latency suite shows that the extra hop costs more
than it gains.

## Built-in and external displays are both supported

**Context.** A MacBook is used with its lid closed and an external
monitor about as often as with the lid open. Supporting only the built-in
panel would postpone the everyday desk setup. Supporting only an external
monitor would postpone the notch and ProMotion.

**Decision.** Both are supported by the same display path, for as many
displays as are connected. Each display belongs to Linux or to macOS, as
chosen in the settings or with Ctrl-Option-Cmd-D for the display the
pointer is on; one seen for the first time is Linux's unless the settings
say otherwise. A display is known by its own identity, not by its place
in the list macOS gives, and keeps the guest output it had, so a layout
made for it in the guest holds when it comes back. The guest is started
with eight outputs and sees a display come or go as a hot-plug; each is
paced at its own refresh rate. With the lid closed, the guest's lid
switch reports closed and logind is configured to ignore it while docked.

Being in Linux or on macOS is a separate matter from whose the displays
are, and only asking for Linux changes it: a display connected while on
macOS shows nothing of Linux until then. Asked for with every display
given to macOS, Linux takes the one the pointer is on. With a single
display connected there is no choice to make: it shows Linux, and the
settings offer none.

With displays of both, the two systems are side by side. The guest's
cursor stops at the edge of its outputs; pushed on against an edge that
has a display of macOS's beyond it in the Mac's arrangement, the pointer
is given to macOS there and the app stops being the active one, so the
keys follow. The Mac's pointer coming onto a display of Linux's does the
reverse: the guest's cursor is put where it came in and the app takes
the pointer and the keys. Ctrl-Option-Cmd-H still puts every display
back to macOS, from either side.

---

## The trackpad is passed through raw

**Context.** The trackpad can be forwarded as the mouse events macOS
derives from it, or as the touches themselves.

**Decision.** The app converts the trackpad's touches into a multitouch
trackpad of the same physical size, and its Force Touch click into the
trackpad's single button. The guest's libinput does the rest.

**Consequences.**

- Tapping, scrolling, gestures and acceleration behave as on any Linux
  laptop and follow the guest's settings.
- Delivery from the app to the guest's evdev device takes under a
  millisecond.
- The pointer lives in the guest, so the Mac's cursor is detached from
  the mouse and hidden while the app is in front.
- *Behave like the Mac* uses separate macOS-style devices, so the guest's
  own trackpad and mouse settings survive. Natural scrolling is set per
  device.

**Reconsider if** macOS's own trackpad gestures interfere. An application
cannot take them from the window server.

## The host draws the guest's cursor

**Context.** A compositor that draws the pointer into its own frames puts
the whole frame pipeline between the mouse and the screen, and renders a
frame for every motion.

**Decision.** The guest uses virtio-gpu's cursor plane. `underlayd`
forwards the cursor image and position to the app, which draws it in a
separate layer.

**Consequences.**

- Pointer motion is one Core Animation commit after the guest's input
  handling, and the guest redraws nothing.
- Compositors that do not set the hotspot capability are never offered a
  virtio cursor plane by DRM. A kernel patch offers it to them.
- A compositor that draws its own cursor still works.

## Media keys go to the guest

**Decision.** While the app is in front, the volume, mute and playback
keys are sent to the guest as the XF86 keys of a Linux laptop, and the
function row's Mission Control, Spotlight, Launchpad, Dictation and Do
Not Disturb keys are sent as their Linux counterparts. The guest's
desktop binds them as it sees fit.

Brightness and keyboard backlight keys stay with macOS. The guest has no
backlight device, and the Mac's display and keyboard are the ones that
change.

**Consequences.** Guest sound plays through the Mac's default output, so
the guest's volume is a level beneath the Mac's. This matches how
software volume sits beneath hardware volume on any Linux laptop.

**Reconsider if** a guest backlight device that forwards to the Mac is
added.

---

## The clipboard is synchronised on switching

**Context.** A shared clipboard can be synchronised continuously or at
defined moments.

**Decision.** The Mac's pasteboard is sent to the guest when the app
comes to the front, and the guest's most recent copy is placed on the
pasteboard when the app goes to the back. Nothing is transferred while
the user stays on one side.

**Consequences.**

- The guest does not see passwords copied on the Mac while it runs in the
  background.
- Each copy has one representation: PNG if it contains an image, UTF-8
  text otherwise. Rich text arrives as plain text.
- In the guest, a helper runs as the user of each Wayland session and
  uses the data-control protocol, as clipboard managers do. GNOME does
  not implement that protocol, so it has no shared clipboard.

## Suspend goes through logind

**Context.** The guest cannot suspend for real, because that resets its
virtio devices permanently. With suspend disabled, closing the lid does
not lock the session, and `systemctl suspend`, a desktop's suspend button
and an idle daemon's timeout all fail.

**Decision.** Suspend runs through logind, which is what lockers and idle
daemons listen to. Only the final step, which would write
`/sys/power/state`, is replaced: `systemd-suspend.service` runs
`underlay-agent suspend`, which tells the host that the guest is
suspended and returns when the host reports the wake.

- Suspend in Linux or Underlay waits for an explicit resume.
- A sleep that starts on the Mac is held for up to eight seconds while
  the agent asks logind to suspend.

**Alternatives.** Leaving suspend disabled, or locking from the agent
with `loginctl lock-sessions` when the Mac sleeps. The latter only
reaches lockers that listen for that signal and does nothing for a
suspend started in the guest.

**Consequences.** Waking the Mac resumes only a session it suspended.
Linux system services can still run while the desktop is suspended.

**Reconsider if** the VMM learns to restore virtio devices after a real
suspend.

## Idle timing belongs to the Mac

**Context.** A desktop measures idleness by the input it receives, and
the guest receives none while the user works in macOS. Plasma's defaults
would lock the session after five minutes and suspend after fifteen.

**Decision.**

1. While Linux does not have the input (the app is not in front, or its
   screens are put away), the agent holds an idle inhibitor in each
   session, through `org.freedesktop.ScreenSaver` or GNOME's session
   manager, as a video player would. The desktop does not dim, lock or
   sleep for time spent in macOS, whichever desktop it is. The starting
   configurations of Plasma and GNOME also disable their idle timers.
2. While the guest is in front and has drawn at least twenty frames per
   second for half a minute, the app keeps the Mac's display awake. This
   covers video playback in the guest, which is not input to the Mac.

**Consequences.** An animation that never ends keeps the display on, as a
video would. That is the cost of not inspecting each desktop's idle
inhibitors. Users who want the guest's own timers can enable them in the
desktop's settings; they then count only time spent in Linux.

---

## One Cargo workspace for host and guest

**Context.** The three components are built with different toolchains
for different systems. The tree could be divided by component or by
toolchain.

**Decision.** All Rust code lives in `crates/` under one workspace,
whichever side it runs on. One `Cargo.lock` pins the versions that the
host and the guest must agree on, and lints are shared. Code built with
other toolchains has a top-level directory each: `host/` for Swift,
`guest/` for packaging and `dist/` for distribution.

**Reconsider if** the guest crates' Linux-only dependencies make the
workspace awkward to check on the Mac.

## The harness uses public tools only

**Context.** The benchmarking harness needs per-process CPU use, idle
wakeups and package power.

**Decision.** Per-process figures come from `top -l -d`, which needs no
privileges. Package power and kernel wakeup counts come from
`powermetrics`, which needs root. A run without `powermetrics` is kept
and marked unofficial.

**Alternatives.** Reading `proc_pid_rusage` and IOReport directly would
remove the dependency on `top`, but still requires root for power and
ties the harness to private API that changes between macOS releases.

**Reconsider if** running `top` becomes visible in the baseline. It
currently costs about 1% of one core.
