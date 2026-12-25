# First-run architecture review

A new machine should lead to a usable desktop, a login prompt or a
console, according to the choices made in the library. If setup stops,
the library should say where it stopped and offer a way forward that
preserves the machine.

## What happens today

| Stage | Owner | Evidence and recovery |
| --- | --- | --- |
| macOS access | `AccessSetup`, `LibraryModel` | Require Accessibility, Microphone and Camera before provisioning. Review Permissions opens the recovery controls for existing machines. |
| Practice switching | `ShortcutPractice`, `LibraryModel` | On first run with an empty library, practice ⌃⌥⌘H after granting access. Release the modifiers to continue automatically. Completion is saved per macOS user. Existing libraries can replay the exercise in Settings → Shortcuts. |
| Choose Linux | `Onboarding.swift`, `LibraryModel.Draft` | First run and New Machine use one picker. The distribution determines available desktops. An import keeps its accounts. |
| Prepare disk | `Bundled.prepareDisk`, `ImageBuild` | The builder reports progress. Disk errors offer the build log and a retry. Cancellation waits for the worker before discarding the new machine. |
| Terminal command (optional) | `SetupPage`, `TerminalCommand` | During setup of the first machine, offer to link `underlay` in `/usr/local/bin` if the path is free. Linux setup continues independently. Cancelling the Mac authorization leaves the command available in Settings → General. |
| Encrypt disk (optional) | `DiskCreation`, `ImageBuild.provision` | New installs only. Confirm a recovery passphrase and optionally save a key for Touch ID. Verify the encrypted copy before creating the account. |
| Create account | `account.rs`, `firstboot` | The service either consumes the account or prompts on tty1. The Mac stores the pending login preference without saving the password. |
| Install desktop | `setup-desktop` | Package and configuration failures leave a pending desktop. Restart and Retry reboots that machine and reuses the existing account. Save any open work first. |
| Start session | `FirstBoot.swift` | Automatic login requires a Wayland socket and the corresponding desktop process under the same UID. Manual GNOME and Arch Plasma require a working graphical greeter or an active desktop. Other manual Plasma installs, Hyprland and console installs use tty1. |
| Hand over | `LibraryModel.setupDone`, `desk.rs` | Clear the pending preference, request fresh Mesa information and show the running machine. |

Disk progress and completion must match the pending writer ID. A cancel
or quit keeps the process alive until the writer returns. Only then can
the app remove the partial disk. Once Linux has started, **Finish Later**
shuts it down and keeps the disk. If the account never reached Linux, the
console prompts for it on the next boot. **Restart and Retry** continues
an interrupted desktop install with the existing account.

While the setup page is visible the library refreshes its console preview
once per second. Click the preview or **Open Linux** to use the interactive guest. An imported
machine goes straight to its own console or session without waiting for
Underlay's desktop installer.

The Mac sends a `setup-v1` bridge request every three seconds with a
fresh request ID, desktop and login mode. Each reply belongs to one
agent connection. Reconnecting invalidates both pending bridge replies
and outstanding CLI results.

When the agent reports a graphical session, the Mac uses the bundled
CLI to verify that the foreground user has a listening Wayland socket
and a live compositor. Plasma also requires a live desktop shell or the Plasma Login Manager greeter. The foreground session class distinguishes a signed-in user from a greeter even when GDM has a high UID.
The guest reports the compositor’s age. The latest frame on an attached
output must be at least as recent as the start of that compositor.
This also works for a static desktop after an agent reconnect and for
software rendering. The timing check cannot establish what an individual
frame depicts. A console login needs a frame from the current boot.

Two missed replies trigger the same CLI probe for older agents, with
one process at a time. A minute of silence or 90 seconds waiting for the
login screen offers recovery without interrupting an installation.

A failed desktop install leaves root-only output in
`/var/lib/underlay/setup-desktop.log`. Underlay shows the last messages
with the retry action. The next attempt replaces this file, and a
successful install removes it. No account creation output is captured.

## Recommended rewrites in order

1. **Report the first desktop frame from the guest.** Correlating a
   compositor’s start time with frame delivery still allows a final
   console frame during startup. A guest-provided session identifier on
   the first graphical frame would remove that ambiguity.
2. **Give each setup attempt a single Swift owner.** Disk preparation,
   cancellation, process lifetime and selection span `LibraryModel`,
   `App`, `ImageBuild` and `Machines.current`. Writer IDs and per-boot
   control channels already reject stale responses.
   Pass an immutable machine ID and paths into a worker. Make an actor
   own cancellation and cleanup, with a main-actor view model publishing
   one state. Test rapid cancellation, switching machines, reopening and
   late replies from previous boots. Migrate setup first. The VM renderer,
   input pipeline and library storage can stay in place.
3. **Separate distribution installation from desktop configuration.**
   Keep package lists and package-manager recovery in distribution-specific
   scripts. Give each desktop a small, repeatable configuration and
   validation step. Preserve existing user files. Record the failed step
   and a bounded diagnostic log without credentials. A retry currently
   reruns the installer and can encounter the same package-manager error.

## Verification

Run `swift test --package-path host`, `bash guest/tests/firstboot.sh`
and `cargo test --workspace --locked`. The app's `--ui-snapshots DIR`
mode renders staged library states without starting a guest. Those images
exercise layout only. Set `UNDERLAY_PREVIEW_APPEARANCE=light` to check
light mode or `UNDERLAY_PREVIEW_SCREENS="small small-new small-retry"`
to check the minimum window. The [library model](architecture.md#machines)
keeps app preferences independent of the selected disk.

For a release, exercise fresh and cached images for Arch, Debian, Fedora
and Ubuntu with GNOME, Plasma and console, plus Arch with Hyprland. Include
manual login, an interrupted package transaction, quitting and reopening
during setup, and an imported disk. Check a visible panel or launcher,
launch a real application, verify DNS and audio, then switch to macOS and
back. Repeat on an external display. Keep the guest disk separate from
the user's machines.

Also verify the following on the release build.

- Deny each grant separately, then restore it in System Settings. Revoke
  one during setup. Confirm the form survives, provisioning stays blocked
  and existing machines remain accessible. Check that the camera stays
  off until you enable sharing for that machine.
- Try the switch shortcut with a missing modifier, then with all three.
  Verify that the picker appears after release and stays available on
  relaunch. During practice from Shortcuts, verify that a mistyped power
  shortcut leaves the guest running.
- Use only the keyboard, then VoiceOver. Verify machine name, state,
  selection, reorder actions and the return from Settings. Check long
  names and short screens. With A running and B selected, confirm changes
  to B leave A unchanged and a restart prompt identifies its target.
- Create an encrypted machine, use Touch ID, cancel and use the passphrase.
  Forget the saved key and reboot. Test a duplicate and a separate Mac
  with the recovery passphrase.
- Run the [platform checks](building.md#tests-and-checks). Exercise a
  physical 4K60 display alongside a 120 Hz panel. Mirror, disconnect,
  reconnect and switch full screen. Measure each output and idle CPU.
  Test a lid cycle, mouse handoff, Bluetooth routing and [USB device
  release](peripherals.md) with two identical devices. On an isolated
  Mac and test LAN, select **Bridged via** an interface in Resources,
  restart Linux and verify its LAN DHCP address, DNS, access to the host
  and router, and localhost isolation. Restart the guest and verify the
  Mac retains its address. Also check the shared network and any configured
  external socket_vmnet bridge.
