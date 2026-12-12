# ZyXEL NBG7815 (Armor G5) — OpenWrt 25.12 NSS build with CPU freq scaling and a quiet fan

> ## ⚠️ BETA
> This is a **community, beta-quality** build. It is not affiliated with ZyXEL, OpenWrt or the
> upstream NSS fork. It works on my unit and the numbers below were measured on it, but there is
> no warranty of any kind. Keep a UART adapter handy if you flash it, and don't put it in front of
> anything you care about until you've tested it yourself.

This repository is a **thin overlay** on top of [asvio/nbg7815-nss](https://github.com/asvio/nbg7815-nss)
(branch `nbg7815-25.12-nss`), which itself is OpenWrt `25.12-SNAPSHOT` + Qualcomm NSS offload for the
ZyXEL NBG7815 (Armor G5, IPQ8072A). The whole OpenWrt tree is **not** vendored here: `build.sh`
clones upstream at build time and applies the deltas in this repo.

## What we add on top of upstream

1. **CPU frequency scaling** (`schedutil` + an 800 MHz operating point)
   - Upstream ships the `performance` governor, i.e. the four Cortex-A53 cores sit at 2.208 GHz
     forever. We switch to `schedutil` at boot (`/etc/init.d/cpugovernor`).
   - The upstream OPP table starts at 1017.6 MHz even though the bootloader runs the APSS at
     800 MHz. We add an `opp-800000000` entry (same CPR corner/voltage as 1017.6 MHz) so the SoC
     can actually idle at 800 MHz.
   - Voltage scaling itself is Qualcomm CPR and already works in closed loop; measured on this
     unit: **688 mV @ 800 MHz → 808 mV @ 1.65 GHz → 928 mV @ 2.208 GHz**.

2. **Fan control that doesn't scream at idle** (`fanpwm`)
   - The stock `fanctld` is a plain on/off controller that only starts the fan at **75 °C** and
     stops it at 70 °C, so in practice the fan either never runs or runs full speed.
   - The fan enable (GPIO21) is driven as a **25 kHz PWM by the kernel** (`pwm-gpio`, hrtimer
     based) instead of the old gpio-export line: the motor runs smoothly below full speed and the
     switching is above the audio band, with ~0.15 % CPU overhead measured end to end.
   - `fanpwm` follows the hottest thermal zone with an exponential moving average: **35 % up to
     68 °C**, ramping to **100 % at 80 °C**.
   - The fan tachometer (GPIO25, 2 pulses/rev) is sampled on a 1 ms tick: if the fan reports
     **0 RPM while it is driven**, the daemon forces 100 %, raises the floor and logs a stall, so a
     low duty cycle can never silently stop the motor. Measured: 0 edges with the fan off,
     ~5–7k RPM in normal operation (this is a small high-speed blower).
   - On this unit FAN2 (GPIO22/GPIO26) is not populated; the vendor DTS has headers for both.

3. **Small defaults we like**: fan fallback thresholds at 55/52 °C, and Wi-Fi power save enabled on
   the STA interface (not in the image, applied at runtime).

4. **ath11k: one bad client can no longer wedge Wi-Fi**
   (`patches/mac80211/nss/ath11k/999-990-*.patch`)
   - The fork's `999-900-bss-transition-handling.patch` makes the peer table per radio (pdev).
     When a station already has a peer on one BSS of a radio and then authenticates to another
     BSS of the *same* radio, the driver sent a peer create the firmware never answers and slept
     3 s holding the wiphy lock. A station that auths to every BSS every ~3 s kept hostapd
     blocked permanently (D state, nl80211 drops, nobody could associate on either band).
   - Now such a create is refused immediately (`-EBUSY`, hostapd answers the auth with status 17),
     orphan peers left by earlier timeouts are deleted from firmware before a new create, and an
     address whose create times out is backed off for 5/10/20/30 s.
   - `999-991-*.patch` only improves the "failed to allocate nss ext vdev" message (see below).

5. **Full-cone NAT + hairpin for fw4** (off by default)
   - `kmod-nft-fullcone` and the `fullcone` expression in libnftnl/nftables/firewall4, from
     ImmortalWrt with pinned commits (`patches/fullcone/README.md`), plus two module fixes of ours
     (hairpin SNAT address, conntrack notifier shared with ECM).
   - Enable with `fullcone/uci-fullcone.sh` (sets `defaults.fullcone=1` and installs the hairpin
     rules); details, risks and the x86 / OpenWrt 24.10.5 package build are in
     [`fullcone/README.md`](fullcone/README.md).
   - Also built in: macvlan, tun, ipt-ipset, nf-ipvs, nf-conncount, ip6tables, ipt-conntrack,
     ipt-conntrack-extra, ipt-core, ipt-ipopt, nf-ipt, nf-ipt6, nft-bridge, nft-compat.

Nothing else is changed: NSS firmware/offload, the switch, Wi-Fi calibration and the CPR tables are
all upstream.

## Downloads

Grab the `...-squashfs-sysupgrade.bin` from the [Releases](../../releases) page (built by GitHub
Actions on every tag / manual run). Every release is marked **pre-release** on purpose.

## Build it yourself

```bash
git clone https://github.com/<you>/<this-repo>.git
cd <this-repo>
./build.sh            # clones asvio/nbg7815-nss:nbg7815-25.12-nss into ./openwrt and builds
```

Output: `openwrt/bin/targets/qualcommax/ipq807x/`.

Requirements: a Linux x86_64 machine, ~25 GB free disk, ~2 GB RAM per job, and the usual OpenWrt
build dependencies (`build-essential clang flex bison gawk gettext libncurses-dev libssl-dev
python3 rsync unzip zlib1g-dev file wget libelf-dev`).

The CI does the same on `ubuntu-24.04` (see `.github/workflows/build.yml`).

## Flashing

From a running OpenWrt on the device:

```bash
scp openwrt-qualcommax-ipq807x-zyxel_nbg7815-squashfs-sysupgrade.bin root@<router>:/tmp/
ssh root@<router>
sha256sum /tmp/openwrt-...-sysupgrade.bin    # compare with sha256sums.txt
sysupgrade -v /tmp/openwrt-...-sysupgrade.bin
```

Config is kept by default (`sysupgrade` without `-n`). If you come from a stock ZyXEL firmware you
need the initial install procedure from the [OpenWrt wiki](https://openwrt.org/toh/zyxel/nbg7815_armor_g5).

**Recovery:** the NBG7815 has a UART header (`ttyMSM0`, 115200 8N1) and a TFTP-recoverable
bootloader; keep that in mind before flashing anything experimental.

## Known limitations

- **No `cpuidle` idle states — on purpose.** The ZyXEL GPL source shows the vendor DTS does define
  one PSCI state (`0x0010000`) but marks it `status = "disabled"`, and CPU0 has an empty
  `cpu-idle-states`; the stock firmware does not power-collapse either. We checked the vendor
  source before touching it, and adding it would be an experiment with a hang risk for ~1 °C, so we
  left it out. If someone wants to try it anyway, the vendor value is `0x0010000`
  (entry 100 us / exit 700 us / min residency 2000 us).
- **Only one fan is populated.** The board has two fan headers (GPIO21/GPIO22) with a tachometer on
  GPIO25/26. On this unit FAN2 is absent (its tach never toggles even with GPIO22 high); FAN1's
  tach on GPIO25 works (0 pulses when the fan is stopped).
- The **10G PHY (AQR113C) runs at ~62–65 °C** even with the port unlinked. It is a heat source in
  the same chassis; if you don't need 10G you can power the interface down, but the port is a
  feature we keep.
- The fan has **no tachometer** on any GPIO, so RPM can't be measured — only the duty cycle.
- 48-hour stability of the 800 MHz OPP has not been proven yet (it's a beta, remember).
- **NSS ext vdevs (AP_VLAN / multi-PSK `wifi-vlan`) are limited by the closed NSS firmware.**
  Every AP_VLAN interface needs an NSS dynamic interface of type `WIFI_EXT_VDEV_VLAN`; when the
  firmware NACKs the allocation, ath11k fails the interface and hostapd fails the whole radio
  (`failed to allocate nss ext vdev` / `Interface initialization failed`). There is no driver
  constant or module parameter to raise: `NSS_WIFI_EXT_VDEV_MAX 16` in qca-nss-drv only sizes the
  stats table. In practice 6 VLANs on 2.4 GHz work and adding 6 more on 5 GHz does not; keep the
  multi-PSK VLANs on one radio. With patch 999-991 the warning prints how many ext vdevs were
  already allocated, which gives the exact limit on the next failure.
- The fan is driven by a kernel `pwm-gpio` channel, so `CONFIG_PWM` and `CONFIG_PWM_GPIO` are
  enabled for this target and the old `gpio-export` fan node is gone. Anything that expects
  `/sys/class/gpio/fan` will not find it any more.

## Credits

- [asvio/nbg7815-nss](https://github.com/asvio/nbg7815-nss) — the NSS fork this is built on.
- [qosmio/openwrt-ipq](https://github.com/qosmio/openwrt-ipq) and the OpenWrt qualcommax maintainers
  for the NSS plumbing.
- [OpenWrt](https://openwrt.org/) of course.

## License

GPL-2.0-or-later, same as OpenWrt. See `LICENSE`.
