#!/usr/bin/env bash
# Builds the Backhaul binaries used by the bh-* tunnel types from the pinned upstream source plus
# tools/patches/backhaul-tls-pin.patch, and fails unless they match the checksums in src/cli/27-backhaul.sh.
# Also packs the patched source (Backhaul is AGPL-3.0).
# tools/build-backhaul.sh OUT_DIR     Needs git, Go (the version below) and xz.
set -euo pipefail
GO=go1.27.5 REPO=https://github.com/Musixal/Backhaul
root=$(cd "$(dirname "$0")/.." && pwd) out=${1:?OUT_DIR}
mkdir -p "$out"; out=$(cd "$out" && pwd)
[[ $(go env GOVERSION) == "$GO" ]] || { echo "need $GO, have $(go env GOVERSION)" >&2; exit 1; }
commit=$(grep -oP '^BACKHAUL_COMMIT=\K[0-9a-f]{40}' "$root/src/cli/27-backhaul.sh")
work=$(mktemp -d); trap 'chmod -R u+w "$work"; rm -rf "$work"' EXIT
git clone -q "$REPO" "$work/src"
git -C "$work/src" checkout -q "$commit"
git -C "$work/src" apply "$root/tools/patches/backhaul-tls-pin.patch"
git -C "$work/src" add -A
for arch in amd64 arm64; do
    (cd "$work/src" && GOPATH=$work/go GOOS=linux GOARCH=$arch CGO_ENABLED=0 GOFLAGS=-trimpath go build -buildvcs=false -ldflags '-s -w' -o "$work/backhaul" .)
    want=$(grep -oP "^declare -A BACKHAUL_SHA=.*\[$arch\]='?\K[0-9a-f]{64}" "$root/src/cli/27-backhaul.sh")
    have=$(sha256sum "$work/backhaul" | cut -d' ' -f1)
    [[ $have == "$want" ]] || { echo "backhaul $arch: $have, expected $want" >&2; exit 1; }
    xz -9 -c "$work/backhaul" > "$out/backhaul-linux-$arch.xz"
    echo "backhaul-linux-$arch.xz ok"
done
git -C "$work/src" archive --format=tar.gz --prefix=backhaul/ -o "$out/backhaul-source.tar.gz" "$(git -C "$work/src" write-tree)"
