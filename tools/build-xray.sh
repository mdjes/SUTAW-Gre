#!/usr/bin/env bash
# Builds the Xray programs used by the reality type from the pinned upstream release (MPL-2.0) and fails unless they
# match the checksums in src/cli/28-reality.sh.
# tools/build-xray.sh OUT_DIR     Needs git, Go (the version below) and xz.
set -euo pipefail
GO=go1.27.5 REPO=https://github.com/XTLS/Xray-core
root=$(cd "$(dirname "$0")/.." && pwd) out=${1:?OUT_DIR}
mkdir -p "$out"; out=$(cd "$out" && pwd)
[[ $(go env GOVERSION) == "$GO" ]] || { echo "need $GO, have $(go env GOVERSION)" >&2; exit 1; }
commit=$(grep -oP '^XRAY_COMMIT=\K[0-9a-f]{40}' "$root/src/cli/28-reality.sh")
work=$(mktemp -d); trap 'chmod -R u+w "${work:?}"; rm -rf "${work:?}"' EXIT
git clone -q "$REPO" "$work/src"
git -C "$work/src" checkout -q "$commit"
for arch in amd64 arm64; do
    (cd "$work/src" && GOPATH=$work/go GOOS=linux GOARCH=$arch CGO_ENABLED=0 GOFLAGS=-trimpath go build -buildvcs=false -ldflags '-s -w -buildid=' -o "$work/xray" ./main)
    want=$(grep -oP "^declare -A XRAY_SHA=.*\[$arch\]='?\K[0-9a-f]{64}" "$root/src/cli/28-reality.sh")
    have=$(sha256sum "$work/xray" | cut -d' ' -f1)
    [[ $have == "$want" ]] || { echo "xray $arch: $have, expected $want" >&2; exit 1; }
    xz -9 -c "$work/xray" > "$out/xray-linux-$arch.xz"
    echo "xray-linux-$arch.xz ok"
done
git -C "$work/src" archive --format=tar.gz --prefix=Xray-core/ -o "$out/xray-source.tar.gz" "$commit"
