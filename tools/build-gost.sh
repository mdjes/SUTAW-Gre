#!/usr/bin/env bash
# Builds the GOST binaries used by the wg-* tunnel types and fails unless they match the pinned checksums.
# tools/build-gost.sh OUT_DIR     Needs Go (the version below) and xz.
set -euo pipefail
GO=go1.27.5 GOST=github.com/go-gost/gost/cmd/gost@v0.0.0-20261230125818-648a12e04e1f
root=$(cd "$(dirname "$0")/.." && pwd) out=${1:?OUT_DIR}
mkdir -p "$out"; out=$(cd "$out" && pwd)
[[ $(go env GOVERSION) == "$GO" ]] || { echo "need $GO, have $(go env GOVERSION)" >&2; exit 1; }
work=$(mktemp -d); trap 'chmod -R u+w "$work"; rm -rf "$work"' EXIT
for arch in amd64 arm64; do
    (cd "$work" && GOPATH=$work/go GOBIN='' GOOS=linux GOARCH=$arch CGO_ENABLED=0 GOFLAGS=-trimpath go install -ldflags '-s -w' "$GOST")
    bin=$work/go/bin/gost; [[ -f $work/go/bin/linux_$arch/gost ]] && bin=$work/go/bin/linux_$arch/gost
    want=$(grep -oP "\[$arch\]='?\K[0-9a-f]{64}" "$root/src/cli/25-adapters.sh")
    have=$(sha256sum "$bin" | cut -d' ' -f1)
    [[ $have == "$want" ]] || { echo "gost $arch: $have, expected $want" >&2; exit 1; }
    xz -9 -c "$bin" > "$out/gost-linux-$arch.xz"; rm -f "$bin"
    echo "gost-linux-$arch.xz ok"
done
