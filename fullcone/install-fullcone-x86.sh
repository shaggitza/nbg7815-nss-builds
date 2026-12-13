#!/bin/sh
# Install the full-cone package set on an official OpenWrt 24.10.5 x86/64.
# Usage: sh install-fullcone-x86.sh /tmp/fc     (dir with the 4 ipks + sha256sums.txt)
# Does NOT touch the firewall config or reload anything: the running ruleset
# keeps working with the new nft/libnftnl (same ABI). Enable with
# uci-fullcone.sh and "fw4 restart" afterwards.
set -e
d=${1:?dir with the ipks}
cd "$d"
sha256sum -c sha256sums.txt
kv=$(opkg list-installed kernel | cut -d' ' -f3)
case "$(tar -xzOf kmod-nft-fullcone_*.ipk ./control.tar.gz | tar -xzO ./control | sed -n 's/^Depends: kernel (=\([^)]*\)).*/\1/p')" in
	"$kv") ;;
	*) echo "kernel $kv does not match the kmod, aborting"; exit 1 ;;
esac
opkg install ./kmod-nft-fullcone_*.ipk ./libnftnl11_*.ipk ./nftables-json_*.ipk ./firewall4_*.ipk
# opkg keeps the existing /etc/config/firewall and drops the package default next to it
rm -f /etc/config/firewall-opkg
# keep "opkg upgrade" from putting the official (non-fullcone) builds back
opkg flag hold kmod-nft-fullcone libnftnl11 nftables-json firewall4
nft -c 'add table inet fc_probe; add chain inet fc_probe c { type nat hook postrouting priority 100; fullcone; }' \
	&& echo "OK: nft accepts the fullcone expression"
