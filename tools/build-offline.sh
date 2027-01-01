#!/usr/bin/env bash
# One archive per architecture for servers that cannot reach GitHub: the installer and the core programs.
# Usage: build-offline.sh CORES_DIR OUT_DIR   (CORES_DIR holds CORE-linux-ARCH.xz for gost, backhaul, backpack, xray,
# udp2raw, frps, frpc, rathole, hysteria)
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
    for core in gost backhaul backpack xray udp2raw frps frpc rathole hysteria; do
        f=$core-linux-$arch.xz
        want=$(SUTAW_LIB=1 bash -c '. "$1"; n=${2^^}_SHA[$3]; echo "${!n}"' _ "$root/sutaw-gre.sh" "$core" "$arch")
        [[ $(xz -dc "$cores/$f" | sha256sum | cut -d' ' -f1) == "$want" ]] || { echo "Checksum of $f does not match the installer." >&2; exit 1; }
        cp "$cores/$f" "$d/cores/"
    done
    cat > "$d/README.txt" <<TXT
SUTAW Tunnel $version - offline install ($arch)

  sudo bash sutaw-gre.sh                  first install (menu)
  sudo bash sutaw-gre.sh upgrade-local    upgrade an installed server

Needs already on the server: iproute2, iptables, iputils-ping, python3, openssl, curl, util-linux, xz-utils.
WireGuard, OpenVPN and DNS tunnel types also need wireguard-tools, openvpn or iodine from the system packages.

The programs in cores/ are separate works with their own licenses:
  GOST (MIT) https://github.com/go-gost/gost        Backhaul (AGPL-3.0) https://github.com/Musixal/Backhaul
  Xray (MPL-2.0) https://github.com/XTLS/Xray-core  udp2raw (MIT) https://github.com/wangyu-/udp2raw
  FRP (Apache-2.0) https://github.com/fatedier/frp  rathole (Apache-2.0) https://github.com/rapiz1/rathole
  Hysteria (MIT) https://github.com/apernet/hysteria
  BackPack (AGPL-3.0) https://github.com/AminMGMT/BackPack - Based on BackPack by Amin Mohammadi (AminMGMT)
Their sources are linked or attached on the releases page of https://github.com/mdjes/SUTAW-Gre
TXT
    (cd "$d" && sha256sum sutaw-gre.sh cores/* > SHA256SUMS)
    tar -C "$work/$arch" -czf "$out/sutaw-tunnel-$version-offline-$arch.tar.gz" "sutaw-tunnel-$version"
done
(cd "$out" && sha256sum ./*.tar.gz > "sutaw-tunnel-$version-offline.sha256")
