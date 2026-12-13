#!/bin/bash
# Disposable end-to-end test of full-cone NAT + hairpin on an official
# OpenWrt 24.10.5 x86/64 image in QEMU/KVM. Run as root in a throwaway
# privileged container (needs /dev/kvm, /dev/net/tun, loop mounts):
#
#   docker run --rm --privileged -v <repo>:/repo -v <dl>:/dl owrt-sdk-env \
#       /repo/x86-24.10/test/run-qemu-test.sh
#
# /dl must hold openwrt-24.10.5-x86-64-generic-ext4-combined.img.gz and the
# official libnftnl11 / nftables-json / firewall4 r1 ipks (for the rollback
# phase), optionally /dl/ctnl/*.ipk (kmod-nf-conntrack-netlink + conntrack and
# its libs, for the notifier test); /repo/x86-24.10/out the packages built by
# build-fullcone-packages.sh.
#
# Topology (all in this container, router = the VM):
#   ns lan1: A 192.168.10.10 --eth0-- 192.168.10.1  router
#   ns lan2: B 192.168.20.20 --eth1-- 192.168.20.1  router   (zones isolated)
#   ns wan : 203.0.113.1     --eth2-- 203.0.113.2   router WAN (masq zone)
#            "internet" servers 198.51.100.10:3478, 198.51.100.20:3478/3479,
#            unsolicited sender 198.51.100.30:4000
set -uo pipefail

REPO=${REPO:-/repo}
DL=${DL:-/dl}
W=$(mktemp -d)
T="$REPO/x86-24.10/test"
PROBE="python3 $T/natprobe.py"
WANIP=203.0.113.2
FAILS=0

log() { echo "### $*"; }
ok() { echo "PASS: $*"; }
bad() { echo "FAIL: $*"; FAILS=$((FAILS + 1)); }
expect() { # expect <label> <want> <got>  (want "!x" = must differ from x)
	if [ "${2#!}" != "$2" ]; then
		[ "$3" != "${2#!}" ] && ok "$1 (got $3)" || bad "$1 (got $3, must not be ${2#!})"
	else
		[ "$3" = "$2" ] && ok "$1 (got $3)" || bad "$1 (want $2, got $3)"
	fi
}

ssh_r() { ip netns exec lan1 ssh -q -i "$W/key" -o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null \
	-o ConnectTimeout=3 root@192.168.10.1 "$@"; }
in1() { ip netns exec lan1 $PROBE "$@"; }
in2() { ip netns exec lan2 $PROBE "$@"; }

cleanup() {
	[ -f "$W/qemu.pid" ] && kill "$(cat "$W/qemu.pid")" 2>/dev/null
	kill %1 %2 2>/dev/null
}
trap cleanup EXIT

# ---------------------------------------------------------------- image prep
log "prepare image"
zcat "$DL/openwrt-24.10.5-x86-64-generic-ext4-combined.img.gz" > "$W/owrt.img" 2>/dev/null
ssh-keygen -q -t ed25519 -N '' -f "$W/key"
read OFF SIZE < <(python3 - "$W/owrt.img" <<'EOF'
import struct, sys
mbr = open(sys.argv[1], 'rb').read(512)
lba, n = struct.unpack_from('<II', mbr, 446 + 16 + 8)   # partition 2 = rootfs
print(lba, n)
EOF
)
# no loop devices needed: stage the files, then write them into the ext4
# rootfs with debugfs
ST="$W/stage"; mkdir -p "$ST/fc" "$ST/official" "$ST/fullcone" "$ST/ctnl"
cp "$W/key.pub" "$ST/authorized_keys"; chmod 600 "$ST/authorized_keys"
cp "$REPO"/x86-24.10/out/*.ipk "$REPO"/x86-24.10/out/sha256sums.txt "$ST/fc/"
cp "$DL"/libnftnl11_*-r1_*.ipk "$DL"/nftables-json_*-r1_*.ipk "$DL"/firewall4_*-r1_*.ipk "$ST/official/"
cp "$REPO"/fullcone/* "$ST/fullcone/"
cp "$DL"/ctnl/*.ipk "$ST/ctnl/" 2>/dev/null || true
cat > "$ST/99-nattest" <<'EOF'
uci -q batch <<UCI
delete network.lan
delete network.wan
delete network.wan6
set network.lan1=interface
set network.lan1.device=eth0
set network.lan1.proto=static
set network.lan1.ipaddr=192.168.10.1
set network.lan1.netmask=255.255.255.0
set network.lan2=interface
set network.lan2.device=eth1
set network.lan2.proto=static
set network.lan2.ipaddr=192.168.20.1
set network.lan2.netmask=255.255.255.0
set network.wan=interface
set network.wan.device=eth2
set network.wan.proto=static
set network.wan.ipaddr=203.0.113.2
set network.wan.netmask=255.255.255.0
set network.wan.gateway=203.0.113.1
commit network
UCI
while uci -q delete network.@device[0]; do :; done
uci commit network
cat > /etc/config/firewall <<FW
config defaults
	option input 'REJECT'
	option output 'ACCEPT'
	option forward 'REJECT'
	option synflood_protect '1'

config zone
	option name 'lan1'
	list network 'lan1'
	option input 'ACCEPT'
	option output 'ACCEPT'
	option forward 'REJECT'

config zone
	option name 'lan2'
	list network 'lan2'
	option input 'ACCEPT'
	option output 'ACCEPT'
	option forward 'REJECT'

config zone
	option name 'wan'
	list network 'wan'
	option input 'REJECT'
	option output 'ACCEPT'
	option forward 'REJECT'
	option masq '1'
	option mtu_fix '1'

config forwarding
	option src 'lan1'
	option dest 'wan'

config forwarding
	option src 'lan2'
	option dest 'wan'
FW
exit 0
EOF
dd if="$W/owrt.img" of="$W/root.ext4" bs=512 skip="$OFF" count="$SIZE" status=none
{
	echo "write $ST/authorized_keys /etc/dropbear/authorized_keys"
	echo "write $ST/99-nattest /etc/uci-defaults/99-nattest"
	for d in fc official fullcone ctnl; do
		echo "mkdir /root/$d"
		for f in "$ST/$d"/*; do [ -e "$f" ] && echo "write $f /root/$d/$(basename "$f")"; done
	done
} > "$W/debugfs.cmd"
debugfs -w -f "$W/debugfs.cmd" "$W/root.ext4" >/dev/null 2>"$W/debugfs.err" || { cat "$W/debugfs.err"; exit 1; }
if grep -iE "error|not found|exists" "$W/debugfs.err"; then exit 1; fi
dd if="$W/root.ext4" of="$W/owrt.img" bs=512 seek="$OFF" conv=notrunc status=none

# ------------------------------------------------------------------ network
log "namespaces + taps"
for n in lan1 lan2 wan; do
	ip netns add $n
	ip link add br-$n type bridge
	ip tuntap add t-$n mode tap
	ip link add v-$n type veth peer name p-$n
	ip link set t-$n master br-$n
	ip link set v-$n master br-$n
	ip link set p-$n netns $n
	for d in br-$n t-$n v-$n; do ip link set $d up; done
	ip -n $n link set lo up
	ip -n $n link set p-$n up
done
ip -n lan1 addr add 192.168.10.10/24 dev p-lan1; ip -n lan1 route add default via 192.168.10.1
ip -n lan2 addr add 192.168.20.20/24 dev p-lan2; ip -n lan2 route add default via 192.168.20.1
ip -n wan addr add 203.0.113.1/24 dev p-wan
ip -n wan link add inet type dummy; ip -n wan link set inet up
for a in 198.51.100.10 198.51.100.20 198.51.100.30; do ip -n wan addr add $a/32 dev inet; done

log "boot VM"
qemu-system-x86_64 -enable-kvm -m 256 -smp 2 -display none -monitor none \
	-serial file:"$W/console.log" -pidfile "$W/qemu.pid" -daemonize \
	-drive file="$W/owrt.img",format=raw,if=virtio \
	-netdev tap,id=n0,ifname=t-lan1,script=no,downscript=no -device virtio-net-pci,netdev=n0 \
	-netdev tap,id=n1,ifname=t-lan2,script=no,downscript=no -device virtio-net-pci,netdev=n1 \
	-netdev tap,id=n2,ifname=t-wan,script=no,downscript=no -device virtio-net-pci,netdev=n2
for i in $(seq 1 90); do ssh_r true 2>/dev/null && break; sleep 2; done
ssh_r 'cat /etc/openwrt_release | grep DISTRIB_DESCRIPTION; uname -r; df -h / | tail -1' || { tail -50 "$W/console.log"; exit 1; }
# let netifd/fw4 settle
for i in $(seq 1 30); do ssh_r 'ip -4 addr show eth2 | grep -q 203.0.113.2' && break; sleep 1; done
sleep 3

ip netns exec wan $PROBE server --listen 198.51.100.10:3478 198.51.100.20:3478 198.51.100.20:3479 \
	--poke-from 198.51.100.30:4000 > "$W/server.log" 2>&1 &
sleep 1

# ------------------------------------------------------------------- suite
# A and B use the same internal port P so that the second mapping cannot keep
# its port: this exercises "srflx port != internal port" in the hairpin case.
suite() { # suite <phase> <port> <eim> <eif> <hairpin>   (expectations: yes/no)
	local ph=$1 P=$2 m1 m2 m3 mA mB r
	log "phase $ph (port $P)"
	m1=$(in1 stun --bind $P --server 198.51.100.10:3478)
	m2=$(in1 stun --bind $P --server 198.51.100.20:3478)
	m3=$(in1 stun --bind $P --server 198.51.100.20:3479)
	echo "A mappings: $m1 $m2 $m3"
	if [ "$3" = yes ]; then expect "$ph EIM (same mapping to 3 endpoints)" "$m1" "$m2"; expect "$ph EIM (port-dependent endpoint)" "$m1" "$m3"; fi
	r=$(in1 poke --bind $P --server 198.51.100.10:3478 --target "$m1")
	if [ "$4" = yes ]; then expect "$ph EIF (unsolicited from never-contacted 198.51.100.30:4000)" "got 198.51.100.30:4000" "$r"
	else expect "$ph EIF blocked (control)" "timeout" "$r"; fi
	mA=$m1
	mB=$(in2 stun --bind $P --server 198.51.100.10:3478)
	echo "B mapping: $mB"
	[ "$ph" != baseline ] && expect "$ph B got a different public port than A (collision case)" "!$mA" "$mB"

	# A -> WAN_IP:portB ; B must see A's public mapping, A must get the reply from B's public mapping
	in2 listen --bind $P --timeout 4 > "$W/b.out" &
	sleep 0.5
	r=$(in1 send --bind $P --to "$mB" --timeout 3)
	wait $!
	if [ "$5" = yes ]; then
		expect "$ph hairpin A->B: B sees A's srflx" "from $mA" "$(cat "$W/b.out")"
		expect "$ph hairpin A->B: A sees reply from B's srflx" "reply-from $mB" "$r"
	else
		expect "$ph hairpin A->B does not work (control)" "timeout" "$(cat "$W/b.out")"
	fi
	# and the other way round, B -> WAN_IP:portA (fresh flow, new conntrack)
	in1 listen --bind $P --timeout 4 > "$W/a.out" &
	sleep 0.5
	r=$(in2 send --bind $P --to "$mA" --timeout 3)
	wait $!
	if [ "$5" = yes ]; then
		expect "$ph hairpin B->A: A sees B's srflx" "from $mB" "$(cat "$W/a.out")"
		expect "$ph hairpin B->A: B sees reply from A's srflx" "reply-from $mA" "$r"
	fi
	# isolation: direct lan1 -> lan2 must stay blocked
	r=$(in1 send --bind $((P + 100)) --to 192.168.20.20:$P --timeout 2)
	expect "$ph isolation lan1 -> 192.168.20.20 still blocked" "timeout" "$r"
}

suite baseline 5000 yes no no

log "install packages"
ssh_r 'df -k / | tail -1; sh /root/fullcone/install-fullcone-x86.sh /root/fc; df -k / | tail -1; opkg list-installed | grep -E "^(libnftnl11|nftables-json|firewall4|kmod-nft-fullcone) "; opkg status firewall4 | grep Status'
ssh_r 'opkg upgrade firewall4 2>&1 | head -3; echo "running ruleset still loaded: $(nft list tables | wc -l) tables"'
ssh_r 'lsmod | grep -E "^nft_fullcone"; nft -c "add table inet t; add chain inet t c { type nat hook postrouting priority 100; fullcone; }" && echo "nft understands fullcone"'
ssh_r 'uci set firewall.@defaults[0].fullcone=1; uci commit firewall; fw4 restart 2>&1 | tail -3; nft list chain inet fw4 srcnat_wan; nft list chain inet fw4 dstnat_wan'
suite fullcone 5100 yes yes no

log "hairpin include"
ssh_r 'cd /root/fullcone && WAN_IFS="\"eth2\"" sh uci-fullcone.sh && fw4 reload; nft list chain inet fw4 fullcone_hairpin_dstnat; nft list chain inet fw4 fullcone_hairpin_srcnat; nft list chain inet fw4 forward | grep hairpin'
suite hairpin 5200 yes yes yes

log "fw4 reload x2 (expression teardown/re-init) then retest"
ssh_r 'fw4 reload; fw4 reload; dmesg | grep -iE "fullcone|WARNING|BUG" | tail -5'
suite hairpin-after-reload 5300 yes yes yes

log "mappings / conntrack sample"
ssh_r 'cat /proc/net/nf_conntrack | grep -E "sport=5(2|3)00" | head -8'

# conntrack event notifier ownership (patch 030). Without chain events the
# netns has one notifier slot; ctnetlink here stands in for qca-nss-ecm on the
# Armor. Turning fullcone off must not cut the other owner off its events.
ct_events() { # prints how many NEW udp events conntrack -E saw for one probe
	ssh_r 'conntrack -E -e NEW -p udp > /tmp/ev 2>&1 & p=$!; sleep 4; kill -INT $p; sleep 1; cat /tmp/ev' > "$W/ev" 2>&1 &
	local p=$!
	sleep 1.5
	in1 stun --bind "$1" --server 198.51.100.10:3478 >/dev/null 2>&1
	wait $p
	sed 's/^/    ev: /' "$W/ev" >&2
	grep -c "NEW" "$W/ev"
}
fc_toggle() { # all fullcone expressions on/off (fw4 zone rules + hairpin), prints the rule count
	if [ "$1" = 1 ]; then
		ssh_r 'uci set firewall.@defaults[0].fullcone=1; uci set firewall.fullcone_hairpin_fwd.enabled=1; [ -f /root/20-fullcone-hairpin.nft ] && mv /root/20-fullcone-hairpin.nft /etc/nftables.d/; uci commit firewall; fw4 restart >/dev/null 2>&1; nft list ruleset | grep -c " fullcone "'
	else
		ssh_r 'uci set firewall.@defaults[0].fullcone=0; uci set firewall.fullcone_hairpin_fwd.enabled=0; mv /etc/nftables.d/20-fullcone-hairpin.nft /root/; uci commit firewall; fw4 restart >/dev/null 2>&1; nft list ruleset | grep -c " fullcone "'
	fi
}
if ls "$DL"/ctnl/*.ipk >/dev/null 2>&1; then
	log "conntrack event notifier: fullcone first, then ctnetlink"
	ssh_r 'opkg install /root/ctnl/*.ipk >/dev/null 2>&1; modprobe nf_conntrack_netlink; opkg list-installed | grep -E "^(conntrack|kmod-nf-conntrack-netlink) "'
	expect "ctnetlink gets events while fullcone rules are loaded" "!0" "$(ct_events 5500)"
	echo "fullcone rules after disabling: $(fc_toggle 0)"
	expect "ctnetlink still gets events after the last fullcone rule is gone" "!0" "$(ct_events 5501)"
	log "conntrack event notifier: ctnetlink first, then fullcone (slot busy)"
	echo "fullcone rules after re-enabling: $(fc_toggle 1)"
	ssh_r 'dmesg | grep -i "notifier already in use" | tail -1'
	suite notifier-busy 5600 yes yes yes
	echo "fullcone rules after disabling: $(fc_toggle 0)"
	expect "ctnetlink still gets events after fullcone off again" "!0" "$(ct_events 5502)"
	fc_toggle 1 >/dev/null
fi

log "rollback"
ssh_r 'sh /root/fullcone/rollback-fullcone.sh /root/official'
ssh_r 'opkg list-installed | grep -E "^(libnftnl11|nftables-json|firewall4|kmod-nft-fullcone) "; echo "nft_fullcone loaded: $(grep -c "^nft_fullcone " /proc/modules)"; echo "fullcone rules: $(nft list ruleset | grep -c fullcone)"; uci show firewall | grep -c fullcone' 
suite rolled-back 5400 yes no no

log "dmesg"
ssh_r 'dmesg | grep -iE "fullcone|nf_conntrack|WARNING|BUG|Oops" | tail -20'
echo
echo "server log tail:"; tail -5 "$W/server.log"
echo
[ $FAILS -eq 0 ] && echo "ALL TESTS PASSED" || echo "$FAILS TEST(S) FAILED"
exit $FAILS
