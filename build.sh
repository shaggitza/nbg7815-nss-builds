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

# board DTS: 800 MHz OPP + the fan pin driven as a kernel PWM (pwm-gpio)
patch -p1 --forward < ../patches/0001-nbg7815-fan-pwm-and-800mhz-opp.patch

# ath11k driver fixes (peer-create wedge, NSS ext vdev diagnostics). They go into
# the mac80211 package's NSS ath11k patch dir and are applied by the package
# build after the fork's own NSS patches (999-990+ sorts after 999-920).
cp ../patches/mac80211/nss/ath11k/*.patch package/kernel/mac80211/patches/nss/ath11k/

# full-cone NAT for fw4 (patches from ImmortalWrt, pinned: see patches/fullcone/README.md)
# kmod-nft-fullcone + the fullcone expression in libnftnl/nftables + the
# defaults.fullcone switch in firewall4. Off unless the config enables it.
rm -rf package/fullconenat-nft
cp -a ../package/fullconenat-nft package/fullconenat-nft
mkdir -p package/libs/libnftnl/patches package/network/utils/nftables/patches \
	package/network/config/firewall4/patches
cp ../patches/fullcone/openwrt-25.12/libnftnl/*.patch package/libs/libnftnl/patches/
cp ../patches/fullcone/openwrt-25.12/nftables/*.patch package/network/utils/nftables/patches/
cp ../patches/fullcone/firewall4/*.patch package/network/config/firewall4/patches/
sed -i 's/^\(\s*\)+kmod-nft-nat \\$/\1+kmod-nft-nat +kmod-nft-fullcone \\/' \
	package/network/config/firewall4/Makefile
grep -q 'kmod-nft-fullcone' package/network/config/firewall4/Makefile
# the libnftnl patch touches src/Makefile.am: regenerate autotools like
# ImmortalWrt does (the tarball's automake version is not on the build host)
grep -q '^PKG_FIXUP' package/libs/libnftnl/Makefile || sed -i 's/^PKG_INSTALL:=1$/PKG_FIXUP:=autoreconf\nPKG_INSTALL:=1/' package/libs/libnftnl/Makefile
grep -q '^PKG_FIXUP:=autoreconf' package/libs/libnftnl/Makefile

# our package
rm -rf package/fanpwm
cp -a ../package/fanpwm package/fanpwm

# image overlay: init scripts + defaults
mkdir -p files
cp -a ../files/. files/

# kernel options: PWM framework + pwm-gpio for the fan, and explicit "n" for
# the PWM-capable LED drivers that become visible once PWM is enabled (kconfig
# would otherwise stop on those new symbols)
add_kernel_syms() {
	local sym
	for sym in "CONFIG_PWM=y" "CONFIG_PWM_GPIO=y" \
	           "# CONFIG_PWM_IPQ is not set" \
	           "# CONFIG_LEDS_QCOM_LPG is not set" \
	           "# CONFIG_LEDS_PWM is not set" \
	           "# CONFIG_LEDS_PWM_MULTICOLOR is not set"; do
		grep -qxF "$sym" target/linux/qualcommax/config-6.12 || echo "$sym" >> target/linux/qualcommax/config-6.12
	done
}
add_kernel_syms

make defconfig
./scripts/feeds update -a
./scripts/feeds install -a
# packages the live router has (from the feeds too): only now are their symbols known
cat ../config/router-packages >> .config
make defconfig

# sync the kernel config non-interactively (new symbols introduced by PWM)
# (fed through process substitution: with "yes | make" and pipefail, yes dies of
# SIGPIPE when make exits and the script fails even though oldconfig succeeded)
make kernel_oldconfig < <(yes "")
# kernel_oldconfig rewrites config-6.12 and drops symbols that were invisible
# at that point (e.g. LEDS_QCOM_LPG, which only appears once the package
# selections enable its dependencies); the real kernel build would then stop
# at that prompt in syncconfig, so put them back
add_kernel_syms

make download -j"$(nproc)" || echo "warn: some downloads failed, continuing"
# on failure, rerun single-threaded and verbose so the log shows the real error
make -j"$(nproc)" || make -j1 V=s

echo "=== images ==="
ls -l bin/targets/qualcommax/ipq807x/
sha256sum bin/targets/qualcommax/ipq807x/*sysupgrade* > bin/targets/qualcommax/ipq807x/sha256sums.txt
cat bin/targets/qualcommax/ipq807x/sha256sums.txt

# every package from config/router-packages must be in the image
missing=$(sed -n 's/^CONFIG_PACKAGE_\(.*\)=y$/\1/p' ../config/router-packages | while read -r p; do
	grep -q "^$p " bin/targets/qualcommax/ipq807x/*.manifest || echo "$p"; done)
[ -z "$missing" ] || { echo "missing from the image: $missing"; exit 1; }
