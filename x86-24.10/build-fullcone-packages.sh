#!/bin/bash
# Build the full-cone NAT package set for an *official* OpenWrt 24.10.5 x86/64
# install (the VRRP standby), with the official SDK, so kmod vermagic matches
# the official kernel (6.6.119-1-484466e2719a743506c36b4bb2103582).
#
#   ./x86-24.10/build-fullcone-packages.sh            # downloads + verifies the SDK
#   SDK=/path/to/openwrt-sdk-24.10.5-x86-64_... ./x86-24.10/build-fullcone-packages.sh
#
# Output: x86-24.10/out/*.ipk + sha256sums.txt
#
# Produces:
#   kmod-nft-fullcone   fullcone nft expression (+ our hairpin patch)
#   libnftnl            1.2.8, +fullcone expression          (release bumped to r101)
#   nftables-json       1.1.1, +fullcone statement           (release bumped to r101)
#   firewall4           2024.12.18~18fc0ead, +defaults.fullcone (release bumped to r101)
# The bumped release makes opkg treat them as upgrades of the official r1
# packages; hold them afterwards (see README) so "opkg upgrade" doesn't swap
# the official ones back in.
set -euo pipefail

HERE="$(cd "$(dirname "$0")" && pwd)"
REPO="$(cd "$HERE/.." && pwd)"
REL=24.10.5
SDK_NAME="openwrt-sdk-${REL}-x86-64_gcc-13.3.0_musl.Linux-x86_64"
SDK_SHA256=d3e8ea62fc1c12f93a9c808c2ef4c01b6e149ee240bcd5a74d15bebcbc385bdd
BUMP=101

if [ -z "${SDK:-}" ]; then
	mkdir -p "$HERE/work"
	cd "$HERE/work"
	if [ ! -d "$SDK_NAME" ]; then
		wget -q "https://downloads.openwrt.org/releases/${REL}/targets/x86/64/${SDK_NAME}.tar.zst"
		echo "${SDK_SHA256}  ${SDK_NAME}.tar.zst" | sha256sum -c -
		tar --zstd -xf "${SDK_NAME}.tar.zst"
	fi
	SDK="$HERE/work/$SDK_NAME"
fi
cd "$SDK"

# only the base feed (the tag the SDK was cut from) is needed
sed -n '/^src-git[^ ]* base /p' feeds.conf.default > feeds.conf
[ -d feeds/base/.git ] || ./scripts/feeds update base
./scripts/feeds install libnftnl nftables firewall4 kmod-nft-nat

B=feeds/base/package
# make the patched copies idempotent across reruns
git -C feeds/base checkout -q -- package/libs/libnftnl package/network/utils/nftables package/network/config/firewall4
git -C feeds/base clean -qfd -- package/libs/libnftnl package/network/utils/nftables package/network/config/firewall4

mkdir -p $B/libs/libnftnl/patches $B/network/utils/nftables/patches $B/network/config/firewall4/patches
cp "$REPO"/patches/fullcone/openwrt-24.10/libnftnl/*.patch $B/libs/libnftnl/patches/
cp "$REPO"/patches/fullcone/openwrt-24.10/nftables/*.patch $B/network/utils/nftables/patches/
cp "$REPO"/patches/fullcone/firewall4/*.patch              $B/network/config/firewall4/patches/
sed -i "s/^PKG_RELEASE:=.*/PKG_RELEASE:=${BUMP}/" \
	$B/libs/libnftnl/Makefile $B/network/utils/nftables/Makefile $B/network/config/firewall4/Makefile
# firewall4 pulls the kmod in, like ImmortalWrt does
sed -i 's/^\(\s*\)+kmod-nft-nat \\$/\1+kmod-nft-nat +kmod-nft-fullcone \\/' $B/network/config/firewall4/Makefile
grep -q 'kmod-nft-fullcone' $B/network/config/firewall4/Makefile
# the libnftnl patch touches src/Makefile.am: regenerate autotools like
# ImmortalWrt does (the tarball's automake version is not on the build host)
grep -q '^PKG_FIXUP' $B/libs/libnftnl/Makefile || sed -i 's/^PKG_INSTALL:=1$/PKG_FIXUP:=autoreconf\nPKG_INSTALL:=1/' $B/libs/libnftnl/Makefile
grep -q '^PKG_FIXUP:=autoreconf' $B/libs/libnftnl/Makefile

rm -rf package/fullconenat-nft
cp -a "$REPO/package/fullconenat-nft" package/fullconenat-nft

cat > .config <<EOF
CONFIG_PACKAGE_kmod-nft-fullcone=m
CONFIG_PACKAGE_libnftnl=m
CONFIG_PACKAGE_nftables-json=m
CONFIG_PACKAGE_firewall4=m
# CONFIG_ALL_NONSHARED is not set
# CONFIG_ALL_KMODS is not set
# CONFIG_ALL is not set
# CONFIG_SIGNED_PACKAGES is not set
EOF
make defconfig >/dev/null

J=$(nproc)
for p in package/fullconenat-nft package/libnftnl package/nftables package/firewall4; do
	make "$p/compile" -j"$J" || make "$p/compile" -j1 V=s
done

OUT="$HERE/out"
rm -rf "$OUT"; mkdir -p "$OUT"
find bin/ \( -name 'kmod-nft-fullcone_*.ipk' -o -name 'libnftnl*_*.ipk' -o -name 'nftables-json_*.ipk' \
	-o -name 'firewall4_*.ipk' \) -exec cp {} "$OUT/" \;
cd "$OUT"
sha256sum *.ipk > sha256sums.txt
cat sha256sums.txt
