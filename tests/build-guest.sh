#!/bin/bash
set -euo pipefail
root=$(cd "$(dirname "$0")/.." && pwd)
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
mkdir -p "$tmp/repo/dist" "$tmp/repo/guest/kernel" "$tmp/bin"
cp "$root/Makefile" "$tmp/repo/"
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
        out= cache= enabled=
        while [ "$#" -gt 0 ]; do
            case "$1" in
                -e) shift; enabled=$1 ;;
                -v) shift
                    case "$1" in
                        *:/out) out=${1%:/out} ;;
                        *:/out/*) cache=$1 ;;
                    esac ;;
            esac
            job=$1
            shift
        done
        test "$enabled" = UNDERLAY_CACHE=1
        if [ "$job" = kernel ]; then objects=ccache; else objects=agent-target; fi
        test "$cache" = "$PWD/target/guest-builds/$objects:/out/$objects"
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
                cp "$out"/kernel/linux-underlay-[0-9]* "$out/pkgs/"
                for name in underlay-guest underlay-agent underlay-camera; do
                    echo package > "$out/pkgs/$name-1-any.pkg.tar.zst"
                done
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
test "$(tail -1 "$MOCK_DOCKER_LOG")" = packages
test "$(wc -l < "$MOCK_DOCKER_LOG" | tr -d ' ')" = 3

echo changed >> guest/kernel/config
fourth=$(dist/build-guest.sh)
test "$fourth" != "$third"
printf 'kernel\npackages\npackages\nkernel\npackages\n' | cmp - "$MOCK_DOCKER_LOG"

echo damage >> "$third/Image"
echo kernel > guest/kernel/config
if dist/build-guest.sh > "$tmp/result" 2> "$tmp/error"; then
    echo "accepted a corrupted cached guest" >&2; exit 1
fi

test "$(dist/build-guest.sh "$first")" = "$first"
if dist/build-guest.sh "$tmp/missing" > "$tmp/result" 2> "$tmp/error"; then
    echo "accepted missing guest artifacts" >&2; exit 1
fi
# Supplied artifacts and automatic cache hits must pass the same checks.
cp -R "$first" target/guest
test "$(dist/build-guest.sh)" = "$PWD/target/guest"
sed '1d' "$first/SHA256SUMS" > target/guest/SHA256SUMS
if dist/build-guest.sh; then echo "accepted incomplete manifest"; exit 1; fi
cp "$first/SHA256SUMS" target/guest/
echo damage >> target/guest/pkgs/underlay-agent-1-any.pkg.tar.zst
if dist/build-guest.sh; then echo "accepted damaged package"; exit 1; fi
if dist/build-guest.sh "$third"; then echo "accepted damaged image"; exit 1; fi
mv target/guest/pkgs target/guest/old
mkdir target/guest/pkgs
(cd target/guest && shasum -a 256 Image builder.img unlock.img > SHA256SUMS)
if dist/build-guest.sh; then echo "accepted empty package directory"; exit 1; fi

# Exercise the real Makefile without invoking Xcode or signing binaries.
mkdir vendor
ln -s /usr/bin/true vendor/build.sh
ln -s /usr/bin/true dist/dev-build.sh
printf '#!/bin/sh\necho "$@" > bundle-args\n' > dist/bundle.sh
chmod +x dist/bundle.sh
unset BUILD_MODE SIGN_IDENTITY
if make host-only; then echo "accepted unsigned development build"; exit 1; fi
if make SIGN_IDENTITY=- host-only; then echo "accepted ad hoc development build"; exit 1; fi
if make BUILD_MODE=typo; then echo "accepted unknown build mode"; exit 1; fi
make SIGN_IDENTITY=test GUEST_DIR="$first"
grep -q '^-d -k ' bundle-args
make SIGN_IDENTITY=test host-only
grep -qx -- '-d -o target/underlay-dev-host.app' bundle-args
make BUILD_MODE=release GUEST_DIR="$first"
grep -q '^-k ' bundle-args
echo "guest build tests passed"
