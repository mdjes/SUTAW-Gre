#!/usr/bin/env bash
# Builds frps and frpc for the wg-frp types from the pinned, unmodified upstream source and fails unless the
# files match the checksums in src/cli/29-reverse.sh. FRP (Apache-2.0): https://github.com/fatedier/frp
# tools/build-frp.sh OUT_DIR     Needs git, Go (the version below) and xz.
set -euo pipefail
GO=go1.27.5 REPO=https://github.com/fatedier/frp
root=$(cd "$(dirname "$0")/.." && pwd) out=${1:?OUT_DIR}
mkdir -p "$out"; out=$(cd "$out" && pwd)
[[ $(go env GOVERSION) == "$GO" ]] || { echo "need $GO, have $(go env GOVERSION)" >&2; exit 1; }
commit=$(grep -oP '^FRP_VERSION=\S+ FRP_COMMIT=\K[0-9a-f]{40}' "$root/src/cli/29-reverse.sh")
work=$(mktemp -d); trap 'chmod -R u+w "$work"; rm -rf "$work"' EXIT
git clone -q "$REPO" "$work/src"
git -C "$work/src" checkout -q "$commit"
bad=0
for arch in amd64 arm64; do
    for name in frps frpc; do
        # noweb leaves out the web dashboard, which SUTAW never starts.
        (cd "$work/src" && GOPATH=$work/go GOOS=linux GOARCH=$arch CGO_ENABLED=0 GOFLAGS=-trimpath go build -buildvcs=false -ldflags '-s -w -buildid=' -tags "$name,noweb" -o "$work/$name" "./cmd/$name")
        want=$(grep -oP "^declare -A ${name^^}_SHA=.*\[$arch\]=\K[0-9a-f]{64}" "$root/src/cli/29-reverse.sh" || :)
        have=$(sha256sum "$work/$name" | cut -d' ' -f1)
        [[ $have == "$want" ]] || { echo "$name $arch: $have, expected ${want:-nothing}" >&2; bad=1; }
        xz -9 -c "$work/$name" > "$out/$name-linux-$arch.xz"
        echo "$name-linux-$arch.xz built"
    done
done
cp "$work/src/LICENSE" "$out/frp-LICENSE.txt"
(( ! bad )) || exit 1
