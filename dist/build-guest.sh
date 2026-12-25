#!/bin/bash
# Use the documented Linux container builds, caching results by their inputs.
set -euo pipefail
root=$(cd "$(dirname "$0")/.." && pwd)
cd "$root"

valid_guest() {
    local dir=$1
    [ -s "$dir/Image" ] && [ -s "$dir/builder.img" ] &&
        [ -s "$dir/unlock.img" ] && [ -d "$dir/pkgs" ]
}

if [ -n "${1:-}" ]; then
    valid_guest "$1" || { echo "Missing guest artifacts in $1; see docs/building.md." >&2; exit 1; }
    (cd "$1" && pwd)
    exit
fi

if valid_guest target/guest; then
    (cd target/guest && pwd)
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

kernel_hash=$(input_hash guest/kernel guest/build.sh)
guest_hash=$(input_hash guest crates/underlay-agent crates/underlay-proto Cargo.toml Cargo.lock rustfmt.toml)
cache=$root/target/guest-builds
kernel_dir=$cache/kernel-$kernel_hash
guest_dir=$cache/guest-$kernel_hash-$guest_hash

if [ -f "$guest_dir/.complete" ] && valid_guest "$guest_dir"; then
    (cd "$guest_dir" && shasum -a 256 -c SHA256SUMS >&2)
    printf '%s\n' "$guest_dir"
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

mkdir -p "$kernel_dir"
docker run --rm -v "$root:/src:ro" -v "$kernel_dir:/out" alarm /src/guest/build.sh kernel >&2
mkdir -p "$guest_dir/kernel"
cp "$kernel_dir"/kernel/linux-underlay-*.pkg.tar.* "$guest_dir/kernel/"
docker run --rm -v "$root:/src:ro" -v "$guest_dir:/out" alarm /src/guest/build.sh packages >&2
(cd "$guest_dir" && shasum -a 256 -c SHA256SUMS >&2)
valid_guest "$guest_dir" || { echo "Guest build did not produce all required artifacts." >&2; exit 1; }
touch "$guest_dir/.complete"
printf '%s\n' "$guest_dir"
