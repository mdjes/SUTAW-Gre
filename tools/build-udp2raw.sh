#!/usr/bin/env bash
# Builds the udp2raw programs used by the wg-fake type from the pinned upstream source (MIT license) with a pinned
# Zig toolchain, so anyone gets the same bytes, and fails unless they match the checksums in src/cli/26-faketcp.sh.
# tools/build-udp2raw.sh OUT_DIR     Needs git, python3 with pip, xz.
set -euo pipefail
ZIG=0.14.1 REPO=https://github.com/wangyu-/udp2raw
root=$(cd "$(dirname "$0")/.." && pwd) out=${1:?OUT_DIR}
mkdir -p "$out"; out=$(cd "$out" && pwd)
commit=$(grep -oP '^UDP2RAW_COMMIT=\K[0-9a-f]{40}' "$root/src/cli/26-faketcp.sh")
work=$(mktemp -d); trap 'chmod -R u+w "${work:?}"; rm -rf "${work:?}"' EXIT
python3 -m pip install -q --disable-pip-version-check --root-user-action=ignore --target "$work/zig" "ziglang==$ZIG"
git clone -q "$REPO" "$work/src"
git -C "$work/src" checkout -q "$commit"
SOURCE_DATE_EPOCH=$(git -C "$work/src" log -1 --format=%ct); export SOURCE_DATE_EPOCH   # the program prints its build date
printf 'const char *gitversion = "%s";\n' "$commit" > "$work/src/git_version.h"
cd "$work/src"
# The only change to the source: with Zig's C++ library a plain bind( would pick std::bind instead of the socket call.
sed -i 's/if (bind(/if (::bind(/' network.cpp server.cpp
common=(main.cpp lib/md5.cpp lib/pbkdf2-sha1.cpp lib/pbkdf2-sha256.cpp encrypt.cpp log.cpp network.cpp common.cpp
    connection.cpp misc.cpp fd_manager.cpp client.cpp server.cpp my_ev.cpp)
for arch in amd64 arm64; do
    case $arch in
        amd64) target=x86_64-linux-musl; aes=(-x c++ lib/aes_acc/aes*.c -x none lib/aes_acc/asm/x64.S);;   # AES-NI when the CPU has it
        arm64) target=aarch64-linux-musl; aes=(lib/aes_faster_c/aes.cpp lib/aes_faster_c/wrapper.cpp);;
    esac
    ZIG_GLOBAL_CACHE_DIR=$work/cache ZIG_LOCAL_CACHE_DIR=$work/cache "$work/zig/ziglang/zig" c++ -target "$target" \
        -std=gnu++11 -O2 -static -s -fno-sanitize=undefined -Wno-date-time "-ffile-prefix-map=$work=." -I. -isystem libev \
        "${common[@]}" "${aes[@]}" -o "$work/udp2raw" 2> "$work/$arch.log" || { tail -n 20 "$work/$arch.log" >&2; exit 1; }
    want=$(grep -oP "^declare -A UDP2RAW_SHA=.*\[$arch\]='?\K[0-9a-f]{64}" "$root/src/cli/26-faketcp.sh")
    have=$(sha256sum "$work/udp2raw" | cut -d' ' -f1)
    [[ $have == "$want" ]] || { echo "udp2raw $arch: $have, expected $want" >&2; [[ ${SUTAW_PRINT_ONLY:-} ]] || exit 1; }
    xz -9 -c "$work/udp2raw" > "$out/udp2raw-linux-$arch.xz"
    echo "udp2raw-linux-$arch.xz ok"
done
# The source as built, including that change.
tar -C "$work" --exclude=.git --exclude=git_version.h --transform 's/^src/udp2raw/' --sort=name --mtime=@0 --owner=0 --group=0 -czf "$out/udp2raw-source.tar.gz" src
