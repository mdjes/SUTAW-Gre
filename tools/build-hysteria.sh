#!/usr/bin/env bash
# Builds Hysteria for the wg-hysteria types from the pinned, unmodified upstream source and fails unless the files
# match the checksums in src/cli/29-hysteria.sh. Hysteria (MIT): https://github.com/apernet/hysteria
# tools/build-hysteria.sh OUT_DIR     Needs git, Go (the version below) and xz.
set -euo pipefail
GO=go1.27.5 REPO=https://github.com/apernet/hysteria
root=$(cd "$(dirname "$0")/.." && pwd) out=${1:?OUT_DIR}
mkdir -p "$out"; out=$(cd "$out" && pwd)
[[ $(go env GOVERSION) == "$GO" ]] || { echo "need $GO, have $(go env GOVERSION)" >&2; exit 1; }
version=$(grep -oP '^HYSTERIA_VERSION=\K[0-9.]+' "$root/src/cli/29-hysteria.sh")
commit=$(grep -oP '^HYSTERIA_VERSION=\S+ HYSTERIA_COMMIT=\K[0-9a-f]{40}' "$root/src/cli/29-hysteria.sh")
work=$(mktemp -d); trap 'chmod -R u+w "$work"; rm -rf "$work"' EXIT
git clone -q "$REPO" "$work/src"
git -C "$work/src" checkout -q "$commit"
cmd=github.com/apernet/hysteria/app/v2/cmd
bad=0
for arch in amd64 arm64; do
    (cd "$work/src/app" && GOPATH=$work/go GOOS=linux GOARCH=$arch CGO_ENABLED=0 GOFLAGS=-trimpath go build -buildvcs=false \
        -ldflags "-s -w -buildid= -X $cmd.appVersion=v$version -X $cmd.appType=release -X $cmd.appCommit=$commit -X $cmd.appPlatform=linux -X $cmd.appArch=$arch" \
        -o "$work/hysteria" .)
    want=$(grep -oP "^declare -A HYSTERIA_SHA=.*\[$arch\]=\K[0-9a-f]{64}" "$root/src/cli/29-hysteria.sh" || :)
    have=$(sha256sum "$work/hysteria" | cut -d' ' -f1)
    [[ $have == "$want" ]] || { echo "hysteria $arch: $have, expected ${want:-nothing}" >&2; bad=1; }
    xz -9 -c "$work/hysteria" > "$out/hysteria-linux-$arch.xz"
    echo "hysteria-linux-$arch.xz built"
done
cp "$work/src/LICENSE.md" "$out/hysteria-LICENSE.txt"
(( ! bad )) || exit 1
