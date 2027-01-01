#!/usr/bin/env bash
# Builds rathole for the wg-rathole type from the pinned, unmodified upstream source and fails unless the files
# match the checksums in src/cli/29-reverse.sh. rathole (Apache-2.0): https://github.com/rapiz1/rathole
# Only its Noise transport is built, which needs no C library, so the binary is static.
# tools/build-rathole.sh OUT_DIR     Needs git, rustup and xz.
set -euo pipefail
RUST=1.71.0 REPO=https://github.com/rapiz1/rathole
root=$(cd "$(dirname "$0")/.." && pwd) out=${1:?OUT_DIR}
mkdir -p "$out"; out=$(cd "$out" && pwd)
commit=$(grep -oP '^RATHOLE_VERSION=\S+ RATHOLE_COMMIT=\K[0-9a-f]{40}' "$root/src/cli/29-reverse.sh")
rustup toolchain install "$RUST" --profile minimal --target x86_64-unknown-linux-musl --target aarch64-unknown-linux-musl
work=$(mktemp -d); trap 'rm -rf "$work"' EXIT
git clone -q "$REPO" "$work/git"
mkdir "$work/src"
# Built outside a git checkout, so no commit metadata ends up in the binary.
git -C "$work/git" archive "$commit" | tar -x -C "$work/src"
bad=0
for arch in amd64 arm64; do
    case $arch in amd64) target=x86_64-unknown-linux-musl;; arm64) target=aarch64-unknown-linux-musl;; esac
    linker=CARGO_TARGET_$(tr 'a-z-' 'A-Z_' <<< "$target")_LINKER
    (cd "$work/src" && env CARGO_HOME="$work/cargo" CARGO_TARGET_DIR="$work/target" SOURCE_DATE_EPOCH=0 "$linker=rust-lld" \
        RUSTFLAGS="--remap-path-prefix=$work=/build" rustup run "$RUST" cargo build --locked --release --no-default-features --features embedded --target "$target" --bin rathole)
    bin=$work/target/$target/release/rathole
    want=$(grep -oP "^declare -A RATHOLE_SHA=.*\[$arch\]=\K[0-9a-f]{64}" "$root/src/cli/29-reverse.sh" || :)
    have=$(sha256sum "$bin" | cut -d' ' -f1)
    [[ $have == "$want" ]] || { echo "rathole $arch: $have, expected ${want:-nothing}" >&2; bad=1; }
    xz -9 -c "$bin" > "$out/rathole-linux-$arch.xz"
    echo "rathole-linux-$arch.xz built"
done
cp "$work/src/LICENSE" "$out/rathole-LICENSE.txt"
(( ! bad )) || exit 1
