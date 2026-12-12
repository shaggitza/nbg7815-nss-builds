# Full-cone NAT patches: provenance

All taken from ImmortalWrt, pinned:

| file | source |
|---|---|
| `openwrt-25.12/libnftnl/001-*.patch` | immortalwrt `openwrt-25.12` @ `718b8893212cf03a14e027f77668804df3d1949c` `package/libs/libnftnl/patches/` |
| `openwrt-25.12/nftables/002-*.patch` | same commit, `package/network/utils/nftables/patches/` |
| `openwrt-24.10/libnftnl/001-*.patch` | immortalwrt `openwrt-24.10` @ `24a662bd8309844ccf51aba419de4978f4de3876` |
| `openwrt-24.10/nftables/002-*.patch` | same commit |
| `firewall4/001-*.patch` | identical on both branches; **we dropped the `root/etc/config/firewall` hunk**, which turned on `flow_offloading`, `flow_offloading_hw` and `fullcone` by default. With our copy, fullcone stays off until `firewall.@defaults[0].fullcone=1`. |

Versions they apply to: libnftnl 1.3.1 / nftables 1.1.6 / firewall4 2025-03-17 `b6e51575`
(asvio fork, OpenWrt 25.12) and libnftnl 1.2.8 / nftables 1.1.1 / firewall4 2024.12.18 `18fc0ead`
(OpenWrt 24.10.5). The 25.12 nftables patch keeps its ImmortalWrt name so it sorts between the
fork's `002-build-…` and `003-build-…` patches exactly as in ImmortalWrt.

The kernel module lives in `package/fullconenat-nft` (Makefile from immortalwrt 25.12, source
`fullcone-nat-nftables/nft-fullcone` @ `07d93b626ce5ea885cd16f9ab07fac3213c355d9`) with:

- `010` ImmortalWrt's build fix for 6.6.113+ / 6.12 (`validate` signature).
- `020` (ours) hairpin: when a DNATed flow goes back out to an internal host and the original
  destination was one of the router's own addresses, SNAT it **from that address** instead of
  `inet_select_addr(out)` (the LAN address). Without this the peer sees the wrong srflx and ICE
  fails.
- `030` (ours) the conntrack event notifier: without `CONFIG_NF_CONNTRACK_CHAIN_EVENTS` there is
  one notifier slot per netns. On the Armor ECM owns it. Upstream treated "slot busy" as
  "registered" and unregistered **somebody else's** notifier (ECM / ctnetlink) when the last
  fullcone rule went away. Now it only unregisters its own; mappings are then reclaimed lazily.
