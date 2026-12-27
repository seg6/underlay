#!/bin/bash
# Use the documented Linux container builds, caching results by their inputs.
set -euo pipefail
root=$(cd "$(dirname "$0")/.." && pwd)
cd "$root"

fail() { echo "guest: $*" >&2; exit 1; }

# Compare the complete inventory, not just the entries the manifest lists.
# A missing or unlisted package must not reach the bundler.
verified_guest() (
    cd -- "$1" || fail "missing directory: $1"
    export LC_ALL=C
    for file in Image builder.img unlock.img SHA256SUMS; do
        [[ -s $file && -f $file ]] || fail "missing $PWD/$file"
    done
    for name in linux-underlay underlay-agent underlay-camera underlay-guest; do
        set -- pkgs/"$name"-[0-9]*.pkg.tar.*
        [[ $# == 1 && -s $1 && -f $1 ]] || fail "expected one $name package in $PWD/pkgs"
    done
    shasum -a 256 Image builder.img unlock.img pkgs/*.pkg.tar.* | cmp -s - SHA256SUMS ||
        fail "guest files do not match $PWD/SHA256SUMS"
    pwd
)

if [[ -n ${1:-} || -d target/guest ]]; then
    verified_guest "${1:-target/guest}"
    exit
fi

# Hash the working tree, including untracked inputs and deleted tracked files.
input_hash() {
    python3 - "$@" <<'PY'
import hashlib
import os
import subprocess
import sys

paths = subprocess.check_output(
    ["git", "ls-files", "-z", "--cached", "--others", "--exclude-standard", "--", *sys.argv[1:]]
).split(b"\0")
h = hashlib.sha256()
for path in sorted(set(filter(None, paths))):
    h.update(len(path).to_bytes(8, "big"))
    h.update(path)
    if os.path.isfile(path):
        h.update(b"file")
        with open(path, "rb") as f:
            for block in iter(lambda: f.read(1024 * 1024), b""):
                h.update(block)
    else:
        h.update(b"missing")
print(h.hexdigest())
PY
}

kernel_hash=$(input_hash guest/kernel guest/build.sh guest/image/archlinuxarm.asc)
guest_hash=$(input_hash guest crates/underlay-agent crates/underlay-proto Cargo.toml Cargo.lock rustfmt.toml)
cache=$root/target/guest-builds
kernel_dir=$cache/kernel-$kernel_hash
guest_dir=$cache/guest-$kernel_hash-$guest_hash

if [[ -f $guest_dir/.complete ]]; then
    verified_guest "$guest_dir"
    exit
fi

if ! command -v docker >/dev/null 2>&1 || ! docker info >/dev/null 2>&1; then
    echo "Docker is unavailable. Start Docker or provide the documented guest artifacts in target/guest (or set GUEST_DIR)." >&2
    exit 1
fi

for tool in gpg gpgv; do
    command -v "$tool" >/dev/null 2>&1 || {
        echo "$tool is required to verify the guest build image; install GnuPG or provide the guest artifacts." >&2
        exit 1
    }
done
guest/build.sh container >&2

# Share only compiler work between different input hashes. Never restore
# finished packages or disk images from a partial match.
build() {
    local job=$1 dir=$2 objects=$3
    mkdir -p "$dir/$objects" "$cache/$objects"
    docker run --rm -e UNDERLAY_CACHE=1 -v "$root:/src:ro" -v "$dir:/out" \
        -v "$cache/$objects:/out/$objects" alarm /src/guest/build.sh "$job" >&2
}

if [[ ! -f $kernel_dir/SHA256SUMS ]]; then
    build kernel "$kernel_dir" ccache
    (cd "$kernel_dir" && shasum -a 256 kernel/linux-underlay-*.pkg.tar.* > SHA256SUMS)
fi
(cd "$kernel_dir" && shasum -a 256 -c SHA256SUMS >&2)
mkdir -p "$guest_dir/kernel"
cp "$kernel_dir"/kernel/linux-underlay-*.pkg.tar.* "$guest_dir/kernel/"
build packages "$guest_dir" agent-target
verified_guest "$guest_dir"
touch "$guest_dir/.complete"
