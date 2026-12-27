# Building

This document covers building Underlay from source: the host components
on a Mac, the guest packages on Arch Linux ARM, and the app bundle that
combines them.

## Contents

- [Prerequisites](#prerequisites)
- [Iterating on the app](#iterating-on-the-app)
- [Host components](#host-components)
- [Running a development build](#running-a-development-build)
- [Guest packages](#guest-packages)
- [Disk images](#disk-images)
- [App bundle](#app-bundle)
- [Releases](#releases)
- [Tests and checks](#tests-and-checks)
- [Development options](#development-options)

## Prerequisites

On the Mac:

- Apple silicon and macOS 26 or later
- Xcode's command-line tools
- Rust
- Go
- Homebrew packages: `meson ninja pkgconf llvm lld libepoxy vulkan-loader
  vulkan-headers glslang spirv-tools spirv-headers spirv-llvm-translator
  libclc lua zstd`

For the guest kernel and packages, use an arm64 Linux machine with
Docker and GnuPG. The build runs inside an Arch Linux ARM container.
On an Apple silicon Mac, `make` can run the same container jobs using
Docker's Linux VM.

## Iterating on the app

Choose a [local signing identity](#a-development-app-with-a-stable-identity)
once, then run `make` after each edit.

```sh
security find-identity -p codesigning
export SIGN_IDENTITY="YOUR_CERTIFICATE_SHA1"
make
open target/underlay-dev.app
```

The development app uses its own preferences, disk keys and machine
library. Keep the same signing identity and app path across rebuilds so
macOS can remember permissions. Both `make` and `make host-only` require
this identity in development mode.

On the first build, start Docker and install GnuPG (`brew install gnupg`)
for the guest build. The initial kernel build can take several hours.
Subsequent builds reuse matching packages in `target/guest-builds/`.
When an input changes, ccache and Cargo can still reuse compiler work.
Host builds use the same incremental build scripts described below.

To skip Docker, put the [guest artifacts](#guest-packages) in
`target/guest/` or run `make GUEST_DIR=/path/to/guest`. The directory must
include all four packages, the kernel, both images and `SHA256SUMS`.
The build checks these files every time. Update supplied artifacts
yourself when their sources change.

- `make host-only` verifies `target/underlay-dev-host.app` without building
  a guest. Supply the kernel, disk, kit and network socket as in the
  [standalone run](#running-a-development-build).
- `make vendor` builds just the native dependencies.
- `make BUILD_MODE=release` builds `target/Underlay.app` with release
  compiler settings and the **production machine library**. It uses
  `SIGN_IDENTITY` if set, otherwise it signs ad hoc.

## Host components

`underlayd` links three native libraries that are built from upstream
sources with this project's patches applied. The script fetches each
project at a pinned commit. The first build takes about ten minutes.

```sh
vendor/build.sh           # libkrun, virglrenderer and KosmicKrisp into target/vendor/
vendor/build.sh libkrun   # rebuild one of them after changing its patches
```

Then build `underlayd` and the app:

```sh
dist/dev-build.sh
```

The script signs `underlayd` with the hypervisor entitlement, which
macOS requires before a process may create a virtual machine.

Run the same command after edits. Keep `target/` and `host/.build/` in
place. Cargo reuses incremental work. On toolchains that provide SwiftPM's
native driver, Swift recompiles changed files and their dependents with
optimizations enabled. Other toolchains use the standard release build.
Use `dist/dev-build.sh release` to match the release compiler settings,
including Swift whole-module optimization.

## Running a development build

```sh
host/.build/release/Underlay --underlayd target/release/underlayd [--windowed] -- \
    --kernel Image --disk disk.img --cmdline "console=hvc0 $ARGUMENTS rw" \
    --share-ro underlay-kit=KIT --net gvproxy.sock
```

Arguments after `--` are passed to `underlayd`. The app adds a
`--display` argument for each screen, the control socket and the display
service.

| App option | Effect |
|---|---|
| `--windowed` | Starts in a window with a compact native toolbar. Press ⌃⌥⌘W to enter or exit full screen without restarting the VM. In a bundled run it opens the machine library, shared folders and resources. A standalone developer run has a performance monitor button. The pointer stays with macOS and is sent to the guest as an absolute pointer. |
| `--background` | Starts behind other applications |
| `--onboarding` | Shows the library as a new installation does |
| `--start` | From the bundle: starts the machine last chosen without showing the library |
| `--new` | From the bundle: opens the library asking for a new machine |
| `--ui-snapshots DIR` | Writes images of the library in each of its states and of the shortcut overlay without starting a guest |
| `--build-image DISK` | Builds a machine's disk from the terminal, as the first run does |
| `--pack-image` | Compresses the kernel image with LZFSE for inclusion in a bundle |

| `underlayd` option | Effect |
|---|---|
| `--kernel Image [--initrd FILE]` | The kernel is required for every boot. Supply an initramfs for the builder or an encrypted disk. |
| `--pace guest` | Uses the guest's own vblank timer instead of host pacing |
| `--share-owner UID:GID` | Sets the owner that shared files have in the guest |
| `--disk-key-file FILE`, `--disk-pass-file FILE` | Answers disk unlock requests without the app |

### A development app with a stable identity

For repeated permission testing, pick one code signing identity in the Mac's
keychain and keep using it. After building the host, run the bundle command
with `-d` and your identity. Include the same guest arguments as for a
standalone app to enable the library and installer.

```sh
SIGN_IDENTITY="YOUR_CERTIFICATE_SHA1" dist/bundle.sh -d \
    -k Image -b builder.img -u unlock.img -p pkgs
bash tests/bundle.sh target/underlay-dev.app --dev
open target/underlay-dev.app
```

This creates `underlay-dev.app` with identifier `io.github.seg6.underlay.dev`.
It has its own preferences, machine library, logs and disk keys. The first
launch needs its own permissions. Keep the same signing identity and app
path across rebuilds. The default ad hoc signature changes with the code,
so `-d` requires a signing identity. Quit the app before replacing it.

## Guest packages

Run the same two Linux jobs as the release workflow from the repository
root. Each job gets a fresh container. The second uses the first job's
matching kernel and headers to compile the camera module.

```sh
mkdir -p target/guest
sudo guest/build.sh container
for job in kernel packages; do
    sudo docker run --rm -v "$PWD":/src:ro -v "$PWD/target/guest":/out alarm /src/guest/build.sh "$job"
done
(cd target/guest && sha256sum -c SHA256SUMS)
```

Transfer `Image`, `builder.img`, `unlock.img`, `SHA256SUMS` and `pkgs/`
from `target/guest` to the Mac. The packages are `linux-underlay`,
`underlay-agent`, `underlay-guest` and `underlay-camera`. Keep headers
in the Linux build directory. Run `shasum -a 256 -c SHA256SUMS` beside
the copied files.

## Disk images

The builder creates the filesystem inside a VM. The app supplies its own
kernel and uses a second initramfs to open encrypted disks. To rebuild
just these images on Arch Linux ARM, use the matching `linux-underlay`
kernel and the exact `underlay-agent` binary from the kit. Install
`mkinitcpio`, `cryptsetup`, `e2fsprogs`, `gnupg`, `libarchive`, `curl`,
`iproute2`, `util-linux`, `zstd` and `qemu-img` in the build environment.

```sh
guest/image/make-builder.sh builder.img
guest/unlock/build.sh unlock.img
```

With the kernel's `Image`, `builder.img` and a directory that contains
the built packages, an image can be built on the Mac:

```sh
dist/build-image.sh -k Image -i builder.img -p pkgs/ -o disk.img [-c config-directory]
```

`image.conf` sets the host name, an account, additional packages or a
root SSH key. The available settings are listed at the top of
`guest/image/build-image.sh`. `DISTRO=fedora`, `ubuntu` or `debian` there
builds that distribution from its official image instead, and
`DISTRO=disk` with `SOURCE=FILE` imports a disk image placed beside
`image.conf`; `guest/image/import-image.sh` lists what those take. Beside
every image the script writes `disk.img.conf`, with the kernel
arguments the image boots with:

```sh
ARGUMENTS=$(sed -n 's/^arguments=//p' disk.img.conf)
underlayd --kernel Image --disk disk.img --cmdline "console=hvc0 $ARGUMENTS rw" \
    --share-ro underlay-kit=KIT ...
```

The kit is made from the same package directory, on the Mac or on Linux:

```sh
guest/kit/build.sh pkgs/ KIT Image
```

An image built with an SSH key has sshd enabled. Images built by the app
do not.

Rebuild both initramfs images when the kernel, agent or their hooks
change. The bundle verifies the required hooks, module paths and exact
agent binary in each image.

For an unlock smoke test, run `guest/unlock/test-image.sh fixture.img`
as root in a disposable Arch Linux ARM VM with loop and dm-crypt support.
Copy the fixture to the Mac. Run
`guest/unlock/test.sh fixture.img Image unlock.img` to test a working key,
passphrase fallback, cancellation, bad credentials and a mismatched UUID.
The fixture uses public test credentials and contains only a minimal init.

## App bundle

```sh
dist/bundle.sh -k Image -b builder.img -u unlock.img -p pkgs
dist/dmg.sh  # target/Underlay.dmg
```

The bundle contains:

- the app
- `underlayd`, `gvproxy`, `underlay-netd` and the `underlay` command as helpers
- the vendored libraries and every non-system library they load, with
  install names rewritten to `@rpath`
- the Vulkan driver manifest
- the shared guest kit, including modules matched to the kernel
- the compressed kernel, image builder and unlock initramfs

`-s DIR` adds a starter shader log, which lets a new installation warm
Metal's shader cache before the desktop starts.

## Releases

Releases are built by `.github/workflows/build.yml` on GitHub's runners,
from the repository alone:

1. On Linux (arm64), `guest/build.sh` builds the kernel, the guest
   packages and both initramfs images in Arch Linux ARM containers. The
   kernel and header packages share a cache keyed by the kernel recipe,
   the build script and the Arch Linux ARM signing key.
2. On macOS 26, the oldest release the app runs on, the workflow builds
   the libraries, `underlayd` and the app, bundles them with the Linux
   parts and makes `Underlay.dmg`. It then checks that every library in
   the image loads and that nothing in it requires a newer macOS.

Pushes to `main` populate caches that release tags can read. A tag cannot
reuse another tag's cache. When a release changes the kernel, wait for
the Linux build on `main` to finish before pushing the tag. A missing or
evicted cache is safe and triggers a build from source.

- Changes to Linux inputs run the kernel and guest jobs. A kernel cache
  hit skips the kernel container entirely. Otherwise ccache checks each
  compilation against the compiler and inputs. Guest packages depend on
  the resulting kernel and headers, guest sources and Cargo inputs. Cargo
  can reuse the guest agent's dependency and incremental build directories.
- `host.yml` builds the Mac host and runs tests when host inputs change.
  SwiftPM keeps separate build databases for the app and tests, scoped by
  workspace path, SDK, toolchain, package manifest and embedded plist.
  On a fresh checkout, only byte-identical inputs at the same path regain
  their previous timestamps. The native Swift driver supports optimized
  per-file compilation. Other drivers can rebuild whole modules.
- The Mac build caches Rust incremental outputs, the installed vendor
  libraries and separate compiler caches for C/C++, Go and libkrun.
  Only exact matches can skip a build. On partial matches the build tools
  check which files need recompiling.

Push builds on `main` do not import the release certificate. Packaging,
signing and disk image verification run on every release.

To release, set the version in `Cargo.toml`, push, and push a tag:

```sh
git tag v0.1.3 && git push origin v0.1.3
```

The workflow attaches the image to a draft release. Publish the draft
when the run has passed:

```sh
gh release edit v0.1.3 --draft=false --latest
```

Run by hand (`gh workflow run build.yml`), the workflow leaves the image
as an artifact of the run and makes no release.

If the repository has the secrets `SIGN_P12` (a base64-encoded PKCS #12
file) and `SIGN_P12_PASSWORD`, the bundle is signed with that
certificate. macOS ties permissions such as Accessibility to the
signature, so releases signed with one certificate keep them across
updates. Without the secrets a branch build is signed ad hoc. A release
tag in `seg6/underlay` fails if the certificate is missing. The project's
releases are signed with a self-signed certificate that exists only as
those secrets. Its public half is `dist/release-signing.pem`:

```sh
python3 dist/verify-bundle.py --release /Applications/Underlay.app
```

This checks the app, helpers and libraries against the published certificate,
checks the hypervisor entitlement and verifies the guest kit manifest.
For a local ad hoc build, omit `--release`. Run `tests/bundle.sh PATH.app`
to check rejection of a modified bundle and mismatched initramfs modules
in a disposable copy.

`dist/shaders.tar.zst` is the starter shader log that the workflow passes
to `dist/bundle.sh -s`.

`dist/release.sh [-n NOTES.md] [-d]` publishes a locally built
`target/Underlay.dmg` the same way. It requires a clean working tree
whose `HEAD` matches `origin/main`.

The website in `site/` is deployed to GitHub Pages by
`.github/workflows/pages.yml` on every push to `main`.

## Tests and checks

```sh
cargo test --workspace --locked
cargo clippy --workspace --locked --all-targets -- -D warnings
cargo fmt --all --check
swift test --package-path host
bash guest/tests/firstboot.sh
bash guest/tests/kit.sh
bash guest/tests/mount-shares.sh
bash tests/build-guest.sh
```

With the local vendor builds and a standalone app, run the driver and
bundle checks. The bundle test injects failures in a temporary copy.

```sh
bash tests/bundle.sh target/Underlay.app
bash tests/audio.sh
bash tests/mesa/run.sh
swift test --package-path host --filter NetdTests
cargo test --release -p underlayd --locked -- --ignored --test-threads=1
```

The network helper tests exercise Ethernet stream framing without creating a
vmnet interface or changing the Mac's network.

With cached bases and a matching kernel and kit, use `tests/platform.py`
with `--check-kit --bridge` to test virtual displays and an isolated
network. Use `tests/live_shares.py BASE IMAGE KIT` for busy folders,
permission changes and restarts. See [first-run verification](first-run.md#verification)
for physical checks. Verify a published build with the release certificate
as described above.

To check an upgrade, boot a disposable clone twice. The test verifies
the kit version and running agent on each boot, checks that a file
survived the upgrade and runs the normal platform checks. Both boots
use the same VMM. Omit `--upgrade-kernel` when the kernels match.

```sh
python3 tests/platform.py --distro debian --kit NEW_KIT --kernel NEW_IMAGE \
  --upgrade-from OLD_KIT --upgrade-kernel OLD_IMAGE --suspend
```

`--suspend` holds the upgraded guest suspended past two minutes, resumes
it, then exercises suspend from Linux itself.

## Development options

### Environment variables

| Variable | Effect |
|---|---|
| `UNDERLAY_SUPPORT=DIR` | Uses DIR instead of `~/Library/Application Support/Underlay`, so a build can run beside an installed copy |
| `UNDERLAY_SSH_PORT=PORT` | Forwards a port on the Mac to the guest's SSH server |
| `UNDERLAY_EXEC=PATH` | Tells the `underlay` command which socket to use for a VM that was started by hand |
| `UNDERLAY_UI=FIFO` | Reads interface actions from a FIFO, one per line, for scripted testing (`Remote.swift`) |
| `UNDERLAY_SYNTH=FIFO` | Reads synthetic two-finger scroll strokes from a FIFO, as `scroll SECONDS RATE_HZ SPEED_MM_S [JITTER_MS]`. Real touches suspend it for three seconds. |
| `UNDERLAY_INPUT_LOG=1` | Logs where pointer events are delivered and the trackpad's report rate |
| `UNDERLAY_TRACE_BRIDGE=1` | Logs every bridge message between the app and the guest's sessions |
| `UNDERLAY_PACE_EARLY_US`, `UNDERLAY_PACE_LEAD_US` | Tune when the guest is released relative to the display's vsync |

### User defaults

Pointer settings are in **Settings → General**. These defaults can also be
changed with `defaults write <bundle id> KEY -bool YES` or `NO`:

| Key | Effect |
|---|---|
| `clipboard` | Disabled: no clipboard sharing in either direction |
| `followTimeZone` | Disabled: the guest keeps its own time zone |

### Testing platform recovery on macOS

Use a standalone app and a disposable cached base with its matching
`.img.conf`. The test copies the app under a temporary identifier and
runs the real boot monitor in the background. It exercises migration,
the health timeout with an incorrect agent digest, and automatic fallback.

```sh
python3 tests/platform_boot.py target/underlay-dev.app /path/to/base-debian.img
```

The Swift tests in `PlatformTests.swift` also exercise interrupted publication,
disk contention, rollback, pinning and invalid boot files. Run
`bash guest/tests/kit.sh` on Linux for the filesystem installer tests.
