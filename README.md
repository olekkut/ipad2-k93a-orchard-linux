# Apple iPad 2 (Mid 2012, `iPad2,4` / `k93a`) — OrchardLinux & Omarchy A Zero-NAND USB-NBD Bring-Up

Hardware bring-up notes, zero-NAND USB-NBD persistent COW tooling, benchmarks, and reproducibility scripts for running **Linux 6.12 + Omarchy A (32-bit `armv7h` Wayland/Labwc desktop)** with hardware **PowerVR SGX543MP2** acceleration on **Apple iPad 2 (Mid 2012)** (`iPad2,4`, board `K93aAP`, 32 nm `S5L8942X`, CPID `0x8942`, BDID `0x06`, 512 MB LPDDR2) — while keeping untethered iOS 8.4.1 (`12H321`) untouched with **strictly zero writes to internal NAND**.

> **Zero Apple IP & Zero Internal Flash Writes:** This repository contains no Apple firmware binaries, decryption keys, IPSWs, or raw device trees. Peripheral firmware is extracted deterministically from your own iOS 8.4.1 (`12H321`) IPSW via Orchard's `devices/k93a/firmware.json`. Internal raw MLC NAND (`H2FMI`/`PPN`/`SFTL`) stays completely disabled in the device tree.

## Headline Results (Live Physical `iPad2,4` Hardware)

| Metric | Phase 2 (First GUI) | Phase 4 (Multi-Conn NBD) | **Phase 5 (DWC2 DMA + F_NCM + COW + MTU 4096)** |
|---|---:|---:|---:|
| **Boot to desktop (`systemd-analyze`)** | `3m 38s` | `29.08 s` | **`24.14 s`** (`4.69 s` kernel + `19.45 s` userspace, `0` failed units) |
| **Direct `1M × 32` USB-NBD read** | `~6.8 MB/s` | `7.7 MB/s` | **`20.3 MB/s`** (**2.64× faster**, TCP `319 Mbps`, `minrtt 0.333 ms`) |
| **Direct `64K × 128` USB-NBD read** | — | `7.2 MB/s` | **`13.8 MB/s`** (**1.92× faster**) |
| **Cached `1M × 64` sequential read** | — | `10.0 MB/s` | **`18.2 MB/s`** |
| **`dwc2` / `rx_submit` `order:3` alloc errors** | `38+` | `1–2` | **`0`** (before & after full benchmark) |
| **Available RAM on desktop (`475 MiB` usable)** | `~60 MiB` | `133 MiB` | **`205 MiB`** (`269 MiB` used, ZRAM `67.5 → 21.8 MiB`) |
| **Storage safety** | Zero NAND | Zero NAND | **Zero NAND** + host-side sparse COW (`--persist`) keeps base `.img` immutable (`O_RDONLY`) |

## Hardware Matrix (`iPad2,4` / `K93aAP`)

- **GPU:** PowerVR SGX543MP2 (`apple_sgx` + Mesa GLES2, `1024×768`, `/dev/dri/card1` + `/dev/dri/renderD128`) — **Working**
- **Touchscreen:** `apple-z2` (`K93a.mtprops` + 1024-byte DT panel calibration) — **Working**
- **Wi-Fi:** Broadcom `BCM4329/4` (`brcmfmac`, 2.4 & 5 GHz WPA2, `wireless-regdb`, hidden SSID `"Other…"` UI + WPA3-unsupported indicator) — **Working**
- **Bluetooth:** `BCM4329C0` (`hci0`, `BCM4329C0.hcd`) — **Working**
- **Cameras:** Rear `OV9726` (`/dev/video0`, `1280×720 YUYV`) & Front `OV7739` (`/dev/video1`, `640×480 YUYV`) with `h4isp-setfile-{9726,7739}.bin`, per-camera DT rotation (`180°`/`0°`), and `omacam` front-camera portrait rotation sign fix — **Both upright in Landscape & Portrait**
- **Audio:** `CS42L63` + `s5l-audio` I2S0 Switch2 + iPad 2 ALSA UCM2 (`Built-in Audio Speaker` & `Internal Microphone` in PipeWire) — **Working**
- **Power / Backlight / Sensors:** `D1946` PMU RTC, `WLED` backlight, `apple-pmu-charger` (`1000 mA`), `LIS331DLH` accelerometer auto-rotation (`-I` mount matrix) — **Working**
- **Internal NAND (`H2FMI` raw MLC):** **Intentionally disabled** (`storage_read = missing`, `storage_write = missing`) to preserve untethered iOS 8.4.1 (`daibutsu`) safely.

## Screenshots (Live `iPad2,4` Omarchy A — Nearby SSIDs Blurred)

| Before (`WifiPage.qml` `rows` shadow) | After (Populated + `WPA3 unsupported` + `Other…`) | Hidden Wi-Fi `"Other…"` Form | Connected (`Guest`) |
|---|---|---|---|
| ![Before](docs/screenshots/before-wifipage-empty.jpg) | ![After](docs/screenshots/wifi-list-wpa3-other.png) | ![Other Form](docs/screenshots/wifi-other-form.png) | ![Connected](docs/screenshots/wifi-connected-known.png) |

## Repository Contents

- [`nbd/k93a-nbd-server.c`](nbd/k93a-nbd-server.c): Zero-dependency POSIX C Fixed-Newstyle NBD server (`v5.0`, compiles cleanly with `cc -O2 -Wall -Wextra` on Linux and macOS Monterey). Supports `--mode ro`, `--mode cow-persist --overlay-file <path>` (`K93ACOW1` sparse 4 KiB host COW overlay keeping base `.img` strictly `O_RDONLY`), and `NBD_FLAG_CAN_MULTI_CONN`.
- [`scripts/hil-boot-p5.sh`](scripts/hil-boot-p5.sh): 1-command Linux HIL boot launcher wrapping `orchard run --ibss` in a PTY (`script -q -e -c`), supporting `--persist <cowfile>`, `--mtu 4096` (auto-negotiated via DHCP Option 26 with zero host `sudo`), `--ro`, and `--dry-run`.
- [`scripts/build-phase5-initramfs.sh`](scripts/build-phase5-initramfs.sh): Podman-free ARMv7 initramfs builder (USB CDC-NCM/ACM gadget, DHCP Option 26 MTU advertisement, multi-conn `nbd-attach`, `ro-overlay` / `cow-persist` / `rw`).
- [`scripts/customize-phase5-rootfs.sh`](scripts/customize-phase5-rootfs.sh): Reproducible Omarchy A `armv7h` rootfs customization script (UCM2 audio, `wireless-regdb`, `xdg-desktop-portal-gtk`, `WifiPage.qml`, `omacam`, Firefox 512 MB RAM `policies.json`).
- [`docs/camera-orientation-rca.md`](docs/camera-orientation-rca.md): Live hardware root-cause analysis of the `k93a` dual-camera 180° inversion (rear OV9726 `180°` sensor offset + `omacam` front-camera portrait rotation sign).

## Quick Compile & Usage (`k93a-nbd-server.c`)

```bash
cc -O2 -Wall -Wextra nbd/k93a-nbd-server.c -o k93a-nbd-server -lpthread
# Persistent host COW mode (base image strictly O_RDONLY, zero iPad NAND writes):
./k93a-nbd-server serve --host 0.0.0.0 --port 10809 --export omarchy \
  --mode cow-persist --overlay-file ./k93a-state.cow ./omarchy-a-armv7h-p5.img
```

## Related Upstream Contributions

All board support, kernel drivers, camera rotation fixes, and Omarchy A shell fixes are contributed upstream to [OrchardLinux](https://github.com/OrchardLinux):

### Merged & Shipped (including [`omarchy-a v0.6.0`](https://github.com/OrchardLinux/omarchy-a/releases/tag/v0.6.0) / [`v0.6.1`](https://github.com/OrchardLinux/omarchy-a/releases/tag/v0.6.1))
- **`OrchardLinux/omarchy-a` [PR #467](https://github.com/OrchardLinux/omarchy-a/pull/467) — MERGED:** Fixed `WifiPage.qml` empty Wi-Fi list (`rows` → `entries`) across every device.
- **`OrchardLinux/omarchy-a` [PR #469](https://github.com/OrchardLinux/omarchy-a/pull/469) — MERGED (`v0.6.0`):** Early `orchard-ssh.service` `0.0.0.0:22` bind + `orchard-usb-network` USB replug recovery.
- **`OrchardLinux/omarchy-a` [Issue #468](https://github.com/OrchardLinux/omarchy-a/issues/468) — IMPLEMENTED (`omarchy-a#476`, `v0.6.0`):** Design proposal for `"Other…"` hidden Wi-Fi join & `WPA3 unsupported` badge (credited in `v0.6.0` release notes).
- **`OrchardLinux/omarchy-a` [PR #461](https://github.com/OrchardLinux/omarchy-a/pull/461#issuecomment-7683239753) — MERGED (`v0.6.0`):** Live physical `iPad2,4` 32-bit `armv7h` telemetry; official 32-bit Omarchy A images now ship with every release.
- **`OrchardLinux/linux` [PR #415](https://github.com/OrchardLinux/linux/pull/415#issuecomment-7683249184) & [PR #427](https://github.com/OrchardLinux/linux/pull/427#issuecomment-7683249638) — MERGED:** Sibling `k93a` `Tested-by` feedback on camera rotation and `dwc2` Buffer DMA + INCR16 (`7.7 → 20.3 MB/s`, `24.14 s` boot).

### Open & Rebased Upstream PRs (CI Green)
- **Kernel (`OrchardLinux/linux`):** [PR #443](https://github.com/OrchardLinux/linux/pull/443) (`k93a` / `S5L8942X` DTS with zero NAND, `apple-z2` cal blob, `s5l-audio` Switch2, per-camera `apple-h4isp` rotation overrides, `dwc2` `quirk_avoids_skb_reserve`, `f_ncm` low-order RX skbs — rebased onto `armv7` after `#415`/`#427`)
- **Board Catalog & Firmware (`OrchardLinux/orchard`):** [PR #831](https://github.com/OrchardLinux/orchard/pull/831) (`devices/k93a/` pinned `12H321` firmware recipe, `iPad 2 (Mid 2012)` UCM2 audio card link, bring-up docs — rebased onto `main` / `0.4.2`)
- **Camera App (`OrchardLinux/camera`):** [PR #8](https://github.com/OrchardLinux/camera/pull/8) (front-camera portrait rotation sign fix; `aarch64` & `armv7h` CI green)

