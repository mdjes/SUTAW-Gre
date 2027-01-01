#!/usr/bin/env bash
# Builds the BackPack engine used by the bp-* tunnel types from the pinned, unmodified upstream source and fails
# unless the files match the checksums in src/cli/29-backpack.sh. Also packs that source (BackPack is AGPL-3.0).
# Based on BackPack by Amin Mohammadi (AminMGMT): https://github.com/AminMGMT/BackPack
# tools/build-backpack.sh OUT_DIR     Needs git, Go (the version below) and xz.
set -euo pipefail
GO=go1.27.5 REPO=https://github.com/AminMGMT/BackPack
root=$(cd "$(dirname "$0")/.." && pwd) out=${1:?OUT_DIR}
mkdir -p "$out"; out=$(cd "$out" && pwd)
[[ $(go env GOVERSION) == "$GO" ]] || { echo "need $GO, have $(go env GOVERSION)" >&2; exit 1; }
commit=$(grep -oP '^BACKPACK_COMMIT=\K[0-9a-f]{40}' "$root/src/cli/29-backpack.sh")
work=$(mktemp -d); trap 'chmod -R u+w "$work"; rm -rf "$work"' EXIT
git clone -q "$REPO" "$work/src"
git -C "$work/src" checkout -q "$commit"
bad=0
for arch in amd64 arm64; do
    (cd "$work/src" && GOPATH=$work/go GOOS=linux GOARCH=$arch CGO_ENABLED=0 GOFLAGS=-trimpath go build -buildvcs=false -ldflags '-s -w -buildid=' -o "$work/backpack" .)
    want=$(grep -oP "^declare -A BACKPACK_SHA=.*\[$arch\]='?\K[0-9a-f]{64}" "$root/src/cli/29-backpack.sh" || :)
    have=$(sha256sum "$work/backpack" | cut -d' ' -f1)
    [[ $have == "$want" ]] || { echo "backpack $arch: $have, expected ${want:-nothing}" >&2; bad=1; }
    xz -9 -c "$work/backpack" > "$out/backpack-linux-$arch.xz"
    echo "backpack-linux-$arch.xz built"
done
git -C "$work/src" archive --format=tar.gz --prefix=backpack/ -o "$out/backpack-source.tar.gz" "$commit"
(( ! bad )) || exit 1
