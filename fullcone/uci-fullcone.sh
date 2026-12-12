#!/bin/sh
# Full-cone NAT + hairpin for fw4 (OpenWrt with the fullcone-patched
# firewall4/nftables/libnftnl + kmod-nft-fullcone).
# Usage (on the router):  WAN_IFS='"pppoe-wan"' sh uci-fullcone.sh
#   WAN_IFS: nft set elements for the WAN-side L3 devices, comma separated,
#            e.g. '"pppoe-wan"' or '"pppoe-wan", "eth1"'.
# Needs 20-fullcone-hairpin.nft and fullcone-hairpin-forward.nft next to it.
set -e
here=$(cd "$(dirname "$0")" && pwd)
WAN_IFS=${WAN_IFS:-'"pppoe-wan"'}

# 1. full-cone instead of masquerade on every masq zone (= wan), IPv4 only.
#    This is a [defaults] option, there is no per-zone switch in fw4.
uci set firewall.@defaults[0].fullcone='1'
uci set firewall.@defaults[0].fullcone6='0'

# 2. hairpin
mkdir -p /etc/nftables.d
sed "s/elements = { \"pppoe-wan\" }/elements = { $WAN_IFS }/" \
	"$here/20-fullcone-hairpin.nft" > /etc/nftables.d/20-fullcone-hairpin.nft
cp "$here/fullcone-hairpin-forward.nft" /etc/fullcone-hairpin-forward.nft
uci -q delete firewall.fullcone_hairpin_fwd || true
uci set firewall.fullcone_hairpin_fwd=include
uci set firewall.fullcone_hairpin_fwd.type='nftables'
uci set firewall.fullcone_hairpin_fwd.path='/etc/fullcone-hairpin-forward.nft'
uci set firewall.fullcone_hairpin_fwd.position='chain-prepend'
uci set firewall.fullcone_hairpin_fwd.chain='forward'
grep -qxF /etc/fullcone-hairpin-forward.nft /etc/sysupgrade.conf || echo /etc/fullcone-hairpin-forward.nft >> /etc/sysupgrade.conf

uci commit firewall
fw4 check
