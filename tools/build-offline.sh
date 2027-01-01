#!/usr/bin/env bash
# One archive per architecture for servers that cannot reach GitHub: the installer and the core programs.
# Usage: build-offline.sh CORES_DIR OUT_DIR   (CORES_DIR holds gost-linux-ARCH.xz and backhaul-linux-ARCH.xz)
set -euo pipefail
root=$(cd "$(dirname "$0")/.." && pwd)
cores=${1:?cores directory} out=${2:?output directory}
version=$(bash "$root/sutaw-gre.sh" version)
mkdir -p "$out"
work=$(mktemp -d); trap 'rm -rf "${work:?}"' EXIT
for arch in amd64 arm64; do
    d=$work/$arch/sutaw-tunnel-$version
    mkdir -p "$d/cores"
    cp "$root/sutaw-gre.sh" "$d/"
    for core in gost backhaul; do
        f=$core-linux-$arch.xz
        want=$(SUTAW_LIB=1 bash -c '. "$1"; if [[ $2 == gost ]]; then echo "${GOST_SHA[$3]}"; else echo "${BACKHAUL_SHA[$3]}"; fi' _ "$root/sutaw-gre.sh" "$core" "$arch")
        [[ $(xz -dc "$cores/$f" | sha256sum | cut -d' ' -f1) == "$want" ]] || { echo "Checksum of $f does not match the installer." >&2; exit 1; }
        cp "$cores/$f" "$d/cores/"
    done
    cat > "$d/README.txt" <<TXT
SUTAW Tunnel $version - offline install ($arch)

  sudo bash sutaw-gre.sh                  first install (menu)
  sudo bash sutaw-gre.sh upgrade-local    upgrade an installed server

Needs already on the server: iproute2, iptables, iputils-ping, python3, openssl, curl, util-linux, xz-utils.
WireGuard, OpenVPN and DNS tunnel types also need wireguard-tools, openvpn or iodine from the system packages.
TXT
    (cd "$d" && sha256sum sutaw-gre.sh cores/* > SHA256SUMS)
    tar -C "$work/$arch" -czf "$out/sutaw-tunnel-$version-offline-$arch.tar.gz" "sutaw-tunnel-$version"
done
(cd "$out" && sha256sum ./*.tar.gz > "sutaw-tunnel-$version-offline.sha256")
