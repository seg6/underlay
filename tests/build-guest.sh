#!/bin/bash
set -euo pipefail
root=$(cd "$(dirname "$0")/.." && pwd)
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
mkdir -p "$tmp/repo/dist" "$tmp/repo/guest/kernel" "$tmp/bin"
cp "$root/dist/build-guest.sh" "$tmp/repo/dist/"
printf 'kernel\n' > "$tmp/repo/guest/kernel/config"
cat > "$tmp/repo/guest/build.sh" <<'EOF'
#!/bin/bash
set -eu
test "$1" = container
EOF
chmod +x "$tmp/repo/guest/build.sh"
git -C "$tmp/repo" init -q
git -C "$tmp/repo" add guest

cat > "$tmp/bin/docker" <<'EOF'
#!/bin/bash
set -euo pipefail
if [ "${MOCK_DOCKER_DOWN:-}" = 1 ]; then exit 1; fi
case "$1" in
    info | image) exit 0 ;;
    run)
        out=
        while [ "$#" -gt 0 ]; do
            case "$1" in
                -v) shift; case "$1" in *:/out) out=${1%:/out} ;; esac ;;
            esac
            job=$1
            shift
        done
        echo "$job" >> "$MOCK_DOCKER_LOG"
        case "$job" in
            kernel)
                mkdir -p "$out/kernel"
                echo kernel > "$out/kernel/linux-underlay-1-aarch64.pkg.tar.zst"
                echo headers > "$out/kernel/linux-underlay-headers-1-aarch64.pkg.tar.zst"
                ;;
            packages)
                mkdir -p "$out/pkgs"
                echo image > "$out/Image"
                echo builder > "$out/builder.img"
                echo unlock > "$out/unlock.img"
                echo package > "$out/pkgs/underlay-guest-1-any.pkg.tar.zst"
                (cd "$out" && shasum -a 256 Image builder.img unlock.img pkgs/*.pkg.tar.* > SHA256SUMS)
                ;;
        esac
        ;;
    *) exit 1 ;;
esac
EOF
chmod +x "$tmp/bin/docker"
ln -s /usr/bin/true "$tmp/bin/gpg"
ln -s /usr/bin/true "$tmp/bin/gpgv"
export PATH="$tmp/bin:$PATH" MOCK_DOCKER_LOG="$tmp/docker.log"
cd "$tmp/repo"

if MOCK_DOCKER_DOWN=1 dist/build-guest.sh > "$tmp/result" 2> "$tmp/error"; then
    echo "accepted an unavailable Docker daemon" >&2; exit 1
fi
grep -q "Docker is unavailable" "$tmp/error"

first=$(dist/build-guest.sh)
test -f "$first/.complete"
test "$(wc -l < "$MOCK_DOCKER_LOG" | tr -d ' ')" = 2
second=$(MOCK_DOCKER_DOWN=1 dist/build-guest.sh)
test "$first" = "$second"
test "$(wc -l < "$MOCK_DOCKER_LOG" | tr -d ' ')" = 2

echo changed > guest/guest-input
third=$(dist/build-guest.sh)
test "$third" != "$first"
test "$(wc -l < "$MOCK_DOCKER_LOG" | tr -d ' ')" = 4

echo changed >> guest/kernel/config
fourth=$(dist/build-guest.sh)
test "$fourth" != "$third"
test "$(wc -l < "$MOCK_DOCKER_LOG" | tr -d ' ')" = 6

echo damage >> "$third/Image"
echo kernel > guest/kernel/config
if dist/build-guest.sh > "$tmp/result" 2> "$tmp/error"; then
    echo "accepted a corrupted cached guest" >&2; exit 1
fi

test "$(dist/build-guest.sh "$first")" = "$first"
if dist/build-guest.sh "$tmp/missing" > "$tmp/result" 2> "$tmp/error"; then
    echo "accepted missing guest artifacts" >&2; exit 1
fi
echo "guest build tests passed"
