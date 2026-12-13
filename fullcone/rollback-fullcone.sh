#!/bin/sh
# Undo install-fullcone-x86.sh + uci-fullcone.sh on OpenWrt 24.10.5 x86/64.
# Usage: sh rollback-fullcone.sh /tmp/official
#   dir with the official r1 ipks: libnftnl11_1.2.8-r1, nftables-json_1.1.1-r1,
#   firewall4_2024.12.18~18fc0ead-r1 (downloads.openwrt.org/releases/24.10.5/packages/x86_64/base/)
# Restarts fw4 at the end (masquerade again, short NAT/conntrack blip for UDP).
set -e
d=${1:?dir with the official ipks}
uci -q delete firewall.@defaults[0].fullcone || true
uci -q delete firewall.@defaults[0].fullcone6 || true
uci -q delete firewall.fullcone_hairpin_fwd || true
uci commit firewall
rm -f /etc/nftables.d/20-fullcone-hairpin.nft /etc/fullcone-hairpin-forward.nft
[ -f /etc/sysupgrade.conf ] && sed -i '\#^/etc/fullcone-hairpin-forward.nft$#d' /etc/sysupgrade.conf
opkg flag user kmod-nft-fullcone libnftnl11 nftables-json firewall4 >/dev/null 2>&1 || true
opkg install --force-downgrade "$d"/libnftnl11_*-r1_*.ipk "$d"/nftables-json_*-r1_*.ipk "$d"/firewall4_*-r1_*.ipk
rm -f /etc/config/firewall-opkg
opkg list-installed kmod-nft-fullcone | grep -q . && opkg remove kmod-nft-fullcone
fw4 restart
rmmod nft_fullcone 2>/dev/null || true
opkg list-installed | grep -E '^(libnftnl11|nftables-json|firewall4|kmod-nft-fullcone) '
