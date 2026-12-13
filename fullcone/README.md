# Full-cone NAT + hairpin (fw4)

Goal: WebRTC/STUN between isolated VLANs through the public address, identical on the Armor G5
(this image, OpenWrt 25.12 + NSS) and on an official OpenWrt 24.10.5 x86/64 standby.

- **Full cone** (RFC 4787 endpoint-independent mapping + filtering) comes from the `fullcone`
  expression: `defaults.fullcone '1'` makes fw4 use it instead of `masquerade` in every zone that
  has `masq '1'`. It is a global switch; there is no per-zone option. `fullcone6` exists too, we
  leave it off.
- **Hairpin** (host in VLAN A sends to `public-ip:port` that belongs to a host in VLAN B) is not
  done by fw4. `20-fullcone-hairpin.nft` (auto-included from `/etc/nftables.d/`) adds a dstnat
  and a srcnat chain that run *after* fw4's own (`priority dstnat + 5` / `srcnat + 5`), so port
  forwards and NAT reflection keep precedence. `fullcone-hairpin-forward.nft` is a fw4 include
  in `chain forward` that accepts these flows even between zones with `forward REJECT`.
  IPv4/UDP only.

## Files

| file | goes to | what |
|---|---|---|
| `uci-fullcone.sh` | run once | sets `defaults.fullcone=1`, `fullcone6=0`, installs both nft files, adds the UCI include and the sysupgrade.conf line, runs `fw4 check`. **Does not reload.** |
| `20-fullcone-hairpin.nft` | `/etc/nftables.d/` | hairpin dstnat/srcnat chains + `fullcone_wan_ifs` set |
| `fullcone-hairpin-forward.nft` | `/etc/` | forward accept for hairpinned UDP |
| `install-fullcone-x86.sh` | VM | verifies sha256 + kernel version, installs the 4 ipks, holds them |
| `rollback-fullcone.sh` | VM | undoes all of it, reinstalls the official r1 packages |

`WAN_IFS` is the list of WAN **L3** devices (what `iifname`/`oifname` see):

```sh
# Armor G5 (wan = pppoe-wan, wan2 = dhcp on 10g.11)
WAN_IFS='"pppoe-wan", "10g.11"' sh uci-fullcone.sh
# VM115: its WAN device (ifstatus wan | jsonfilter -e @.l3_device)
WAN_IFS='"eth1"' sh uci-fullcone.sh
fw4 reload
```

Equivalent UCI, for `configure-armor-g5.sh` / `configure-standby-vm.sh`:

```sh
uci set firewall.@defaults[0].fullcone='1'
uci set firewall.@defaults[0].fullcone6='0'
uci set firewall.fullcone_hairpin_fwd=include
uci set firewall.fullcone_hairpin_fwd.type='nftables'
uci set firewall.fullcone_hairpin_fwd.path='/etc/fullcone-hairpin-forward.nft'
uci set firewall.fullcone_hairpin_fwd.position='chain-prepend'
uci set firewall.fullcone_hairpin_fwd.chain='forward'
uci commit firewall
# + copy 20-fullcone-hairpin.nft (with WAN_IFS edited) to /etc/nftables.d/
#   and fullcone-hairpin-forward.nft to /etc/ (and list it in /etc/sysupgrade.conf)
```

fw4 checks at start that the kernel supports `fullcone` and falls back to `masquerade` if not, so
a config with `fullcone=1` on a router without the module still works (just not full cone).

## OpenWrt 24.10.5 x86/64 (VM115): packages, not an image

`x86-24.10/build-fullcone-packages.sh` builds with the **official 24.10.5 SDK** (sha256 checked),
so the kmod depends on exactly `kernel (=6.6.119~484466e2719a743506c36b4bb2103582-r1)`:

- `kmod-nft-fullcone` (+ our patches 020/030)
- `libnftnl11` 1.2.8-r101, `nftables-json` 1.1.1-r101, `firewall4` 2024.12.18~18fc0ead-r101

≈430 KB, rootfs grows ≈80 KB. Why packages: the VM keeps its official image and kernel, the
change is tiny and fully reversible (tested), and no reflash of the standby is needed. The cost is
that they are tied to that kernel: on a 24.10.6 upgrade, rebuild with the new SDK (or roll back
first). They are `opkg flag hold` so `opkg upgrade` won't swap the official r1 back in.

```sh
# on the VM (scp the out/ directory to /tmp/fc first)
sh install-fullcone-x86.sh /tmp/fc     # verify + install + hold, no reload
WAN_IFS='"eth1"' sh uci-fullcone.sh
fw4 reload
# rollback (official r1 ipks of libnftnl11, nftables-json, firewall4 in /tmp/official)
sh rollback-fullcone.sh /tmp/official
```

## Tests (`x86-24.10/test/run-qemu-test.sh`)

Runs the official 24.10.5 ext4 image in QEMU/KVM with three NICs: two isolated LAN zones, one
WAN with masq, two "STUN" servers and a third address that pokes unsolicited packets.
Phases: baseline → install → fullcone → hairpin → hairpin after 2× `fw4 reload` → conntrack
notifier tests with ctnetlink → rollback → baseline again. Checks EIM (same mapping to 3
endpoints), EIF (unsolicited packet arrives), hairpin both ways with the right srflx, and that
the LAN zones stay isolated otherwise.

## Risks

- **NSS/ECM (Armor only).** ECM accelerates conntrack flows. Fullcone and hairpin flows are
  ordinary NAT conntracks (the hairpin one is DNAT + SNAT on the same entry); ECM should either
  accelerate them correctly or leave them to the slow path. Not testable in QEMU. Verify after
  flashing (below).
- **Mapping cleanup.** ECM owns the single conntrack event notifier, so nft_fullcone can't get
  destroy events and reclaims mappings lazily (when a lookup hits a dead conntrack). dmesg says
  `conntrack event notifier already in use`. Harmless; patch 030 makes sure it never unregisters
  ECM's notifier.
- **Policy.** The forward rule accepts *any* DNATed internal→internal UDP flow. A host in an IoT
  VLAN can reach a port that a LAN host opened via fullcone, the same way the internet can. That
  is what full cone means; if it is too much, restrict `iifname` in that rule.
- **Kernel hash.** Adding the kmod changes the kernel config hash: kmods from older builds
  of this image won't install.
- IPv4 only for hairpin; `fullcone6` stays off.

## After flashing the Armor

```sh
lsmod | grep nft_fullcone
nft list chain inet fw4 srcnat_wan          # "fullcone" instead of "masquerade"
nft list table inet fw4 | grep -c fullcone
dmesg | grep -i fullcone
cat /sys/kernel/debug/ecm/ecm_db/connection_count_simple
grep 'dport=3478' /proc/net/nf_conntrack | head
# hairpin: two hosts in two VLANs, each learns its srflx from a STUN server, then send to each
# other's srflx; /proc/net/nf_conntrack shows src=A dst=<public> ... reply src=B dst=<public>
```

If WebRTC works with ECM stopped but not with it running, ECM is mis-accelerating the flows:
report it and keep fullcone off (or disable acceleration for those hosts) until fixed.
