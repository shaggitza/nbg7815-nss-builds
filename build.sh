#!/bin/bash
# Build an image for the ZyXEL NBG7815 from a clean checkout.
# Local use:   ./build.sh
# CI use:      same (see .github/workflows/build.yml)
set -euo pipefail

UPSTREAM="${UPSTREAM:-https://github.com/asvio/nbg7815-nss.git}"
BRANCH="${BRANCH:-nbg7815-25.12-nss}"
SRC="${SRC:-openwrt}"

if [ ! -d "$SRC/.git" ]; then
	git clone --depth 1 -b "$BRANCH" "$UPSTREAM" "$SRC"
fi
cd "$SRC"

# our config (upstream profile) + our package
cp ../config/nbg7815-config .config
echo "CONFIG_PACKAGE_fanpwm=y" >> .config

# board DTS: add the 800 MHz OPP so the CPU can idle lower than 1017 MHz
patch -p1 --forward < ../patches/0001-nbg7815-add-800mhz-opp.patch

# our package
rm -rf package/fanpwm
cp -a ../package/fanpwm package/fanpwm

# image overlay: init scripts + defaults
mkdir -p files
cp -a ../files/. files/

make defconfig
./scripts/feeds update -a
./scripts/feeds install -a
make defconfig
make download -j"$(nproc)" || echo "warn: some downloads failed, continuing"
make -j"$(nproc)"

echo "=== images ==="
ls -l bin/targets/qualcommax/ipq807x/
sha256sum bin/targets/qualcommax/ipq807x/*sysupgrade* > bin/targets/qualcommax/ipq807x/sha256sums.txt
cat bin/targets/qualcommax/ipq807x/sha256sums.txt
