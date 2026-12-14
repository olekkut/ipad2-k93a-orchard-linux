#!/usr/bin/env bash
# Phase 5 Omarchy A (armv7h) rootfs customization for Apple iPad2,4 (k93a / S5L8942X).
#
# Applies all Phase 5 updates onto a mounted/staged copy of the Phase 4 ARMv7
# rootfs while strictly preserving all Phase 4 goodies (3 SSH keys, Dropbear
# host keys & early 0.0.0.0:22 bind, k93a-cam-orient-probe, xdg-desktop-portal-gtk
# + 95-k93a-lowram.conf, 95-k93a-no-libcamera.conf, NBD suspend-inhibit, memory
# & PipeWire RT drop-ins, zero internal NAND mounts):
#   1. Sync Phase 5 kernel modules (modules.tar.gz) & run ARMv7 depmod.
#   2. Install iPad2,4 12H321 H4 ISP camera setfiles (h4isp-setfile-{9726,7739}.bin).
#   3. Install fixed ARMv7 omacam binary (front-camera portrait rotation sign fix).
#   4. Apply Settings -> Wi-Fi patch (WifiPage.qml, Model.js, en/shell.json) via
#      patches/wifi-hidden/APPLY.sh.
#   5. Install iPad 2 ALSA UCM2 profile (Orchard/ipad2/HiFi.conf + s5l-audio
#      card configs for both k93 and k93a CardLongName).
#   6. Install official Arch Linux ARM wireless-regdb via ARMv7 chroot pacman -U
#      (pacman DB consistent; installs /usr/lib/firmware/regulatory.db*).
#   7. Configure Europe/Warsaw timezone (/etc/localtime symlink + /etc/timezone).
#   8. Install 512 MB RAM Firefox distribution policies.json (valid JSON,
#      preserving @omafox & Omarchy A defaults).
#   9. Verify all Phase 4 preserved files, PipeWire config parsing, pacman -Qk,
#      and refresh ldconfig -X, journal catalog, and /etc/.updated + /var/.updated.
#
# Requires: root/sudo, qemu-arm registered in binfmt_misc (flags include F).

set -euo pipefail

ROOTFS=""
MODULES_TAR=""
PATCHES_DIR=""

usage() {
  cat <<'EOF'
Usage: customize-phase5-rootfs.sh --rootfs <dir> --modules-tar <file> --patches-dir <dir>

Options:
  --rootfs <dir>       Path to mounted/staged ARMv7 rootfs directory (copied from Phase 4)
  --modules-tar <file> Path to Phase 5 kernel modules.tar.gz
  --patches-dir <dir>  Path to Phase 5 patches directory (cam-fw, omacam, wifi-hidden,
                       ucm2, wireless-regdb, timezone, firefox)
  -h, --help           Show this help
EOF
}

while [[ $# -gt 0 ]]; do
  case "$1" in
    --rootfs)      ROOTFS="${2:?}"; shift 2 ;;
    --modules-tar) MODULES_TAR="${2:?}"; shift 2 ;;
    --patches-dir) PATCHES_DIR="${2:?}"; shift 2 ;;
    -h|--help)     usage; exit 0 ;;
    *) echo "Unknown argument: $1" >&2; usage >&2; exit 2 ;;
  esac
done

if [[ -z "$ROOTFS" || ! -d "$ROOTFS/usr" || ! -d "$ROOTFS/etc" ]]; then
  echo "ERROR: --rootfs must point to a valid ARMv7 rootfs directory" >&2
  exit 1
fi
if [[ -z "$MODULES_TAR" || ! -f "$MODULES_TAR" ]]; then
  echo "ERROR: --modules-tar must point to Phase 5 modules.tar.gz" >&2
  exit 1
fi
if [[ -z "$PATCHES_DIR" || ! -d "$PATCHES_DIR" ]]; then
  echo "ERROR: --patches-dir must point to Phase 5 patches directory" >&2
  exit 1
fi
if [[ $EUID -ne 0 ]]; then
  echo "ERROR: run as root (e.g. via sudo)" >&2
  exit 1
fi

# Verify tablet user exists in rootfs
TABLET_LINE=$(grep '^tablet:' "$ROOTFS/etc/passwd" || true)
if [[ -z "$TABLET_LINE" ]]; then
  echo "ERROR: user 'tablet' not found in $ROOTFS/etc/passwd" >&2
  exit 1
fi
TABLET_UID=$(awk -F: '{print $3}' <<<"$TABLET_LINE")
TABLET_GID=$(awk -F: '{print $4}' <<<"$TABLET_LINE")
TABLET_HOME=$(awk -F: '{print $6}' <<<"$TABLET_LINE")
echo "[p5-rootfs] Target rootfs: $ROOTFS (tablet=${TABLET_UID}:${TABLET_GID} home=${TABLET_HOME})"

MOUNTED=()
cleanup_mounts() {
  rm -f "$ROOTFS"/tmp/wireless-regdb-*.pkg.tar.* 2>/dev/null || true
  local idx=${#MOUNTED[@]}
  while [[ $idx -gt 0 ]]; do
    idx=$((idx - 1))
    local m="${MOUNTED[$idx]}"
    if mountpoint -q "$m" 2>/dev/null; then
      umount "$m" 2>/dev/null || umount -l "$m" 2>/dev/null || true
    fi
  done
  MOUNTED=()
}
trap cleanup_mounts EXIT

setup_chroot_mounts() {
  if ! mountpoint -q "$ROOTFS" 2>/dev/null; then
    mount --bind "$ROOTFS" "$ROOTFS"
    MOUNTED+=("$ROOTFS")
  fi
  mount -t proc proc "$ROOTFS/proc"
  MOUNTED+=("$ROOTFS/proc")
  mkdir -p "$ROOTFS/dev"
  mount --bind /dev "$ROOTFS/dev"
  MOUNTED+=("$ROOTFS/dev")
  if [[ -d /dev/pts ]]; then
    mkdir -p "$ROOTFS/dev/pts"
    mount --bind /dev/pts "$ROOTFS/dev/pts"
    MOUNTED+=("$ROOTFS/dev/pts")
  fi
  mount -t sysfs sysfs "$ROOTFS/sys"
  MOUNTED+=("$ROOTFS/sys")
}

# ---------------------------------------------------------------------------
# 1. Sync Phase 5 kernel modules (BEFORE depmod / ldconfig / systemd-update-done)
# ---------------------------------------------------------------------------
echo "[p5-rootfs] Syncing Phase 5 kernel modules from $MODULES_TAR ..."
rm -rf "$ROOTFS/usr/lib/modules"
mkdir -p "$ROOTFS/usr/lib/modules"
TAR_LIST="$(tar -tzf "$MODULES_TAR")"
if grep -qE '^(\./)?lib/modules/' <<<"$TAR_LIST"; then
  tar -xzf "$MODULES_TAR" -C "$ROOTFS/usr"
elif grep -qE '^(\./)?usr/lib/modules/' <<<"$TAR_LIST"; then
  tar -xzf "$MODULES_TAR" -C "$ROOTFS"
else
  tar -xzf "$MODULES_TAR" -C "$ROOTFS/usr/lib/modules"
fi
KREL=$(ls -1 "$ROOTFS/usr/lib/modules" | awk 'NR==1{print}')
if [[ -z "$KREL" || "$KREL" == "lib" || "$KREL" == "usr" ]]; then
  echo "ERROR: unexpected /usr/lib/modules layout: '$KREL'" >&2
  exit 1
fi
chown -R 0:0 "$ROOTFS/usr/lib/modules"
chmod 0755 "$ROOTFS/usr/lib" "$ROOTFS/usr/lib/modules"
echo "[p5-rootfs] Installed kernel modules for release: $KREL"

# ---------------------------------------------------------------------------
# 2. Install H4 ISP camera setfiles (OV9726 + OV7739)
# ---------------------------------------------------------------------------
echo "[p5-rootfs] Installing H4 ISP camera setfiles ..."
for sf in h4isp-setfile-9726.bin h4isp-setfile-7739.bin; do
  src="$PATCHES_DIR/cam-fw/$sf"
  if [[ ! -f "$src" ]]; then
    echo "ERROR: missing camera setfile: $src" >&2
    exit 1
  fi
  install -D -m 0644 -o 0 -g 0 "$src" "$ROOTFS/usr/lib/firmware/apple/$sf"
done

# ---------------------------------------------------------------------------
# 3. Install fixed ARMv7 omacam binary (front-camera portrait rotation fix)
# ---------------------------------------------------------------------------
OMACAM_SRC="$PATCHES_DIR/omacam/omacam"
if [[ ! -f "$OMACAM_SRC" ]]; then
  echo "ERROR: missing fixed ARMv7 omacam binary: $OMACAM_SRC" >&2
  exit 1
fi
OMACAM_ELF="$(file -b "$OMACAM_SRC")"
if [[ "$OMACAM_ELF" != *"ELF 32-bit LSB"* || "$OMACAM_ELF" != *"ARM"* ]]; then
  echo "ERROR: $OMACAM_SRC is NOT a 32-bit ARMv7 ELF ($OMACAM_ELF)" >&2
  exit 1
fi
echo "[p5-rootfs] Installing fixed ARMv7 omacam ($OMACAM_ELF) ..."
install -D -m 0755 -o 0 -g 0 "$OMACAM_SRC" "$ROOTFS/usr/bin/omacam"

# ---------------------------------------------------------------------------
# 4. Apply Settings -> Wi-Fi patch (WifiPage.qml, Model.js, en/shell.json)
# ---------------------------------------------------------------------------
WIFI_APPLY="$PATCHES_DIR/wifi-hidden/APPLY.sh"
if [[ ! -x "$WIFI_APPLY" ]]; then
  echo "ERROR: missing executable Wi-Fi patch script: $WIFI_APPLY" >&2
  exit 1
fi
echo "[p5-rootfs] Applying Settings -> Wi-Fi patch ..."
bash "$WIFI_APPLY" "$ROOTFS"

# ---------------------------------------------------------------------------
# 5. Install iPad 2 ALSA UCM2 profile (k93 + k93a CardLongName)
# ---------------------------------------------------------------------------
UCM_SRC="$PATCHES_DIR/ucm2/usr/share/alsa/ucm2"
echo "[p5-rootfs] Installing iPad 2 ALSA UCM2 audio profiles ..."
install -D -m 0644 -o 0 -g 0 \
  "$UCM_SRC/Orchard/ipad2/HiFi.conf" \
  "$ROOTFS/usr/share/alsa/ucm2/Orchard/ipad2/HiFi.conf"
install -D -m 0644 -o 0 -g 0 \
  "$UCM_SRC/conf.d/s5l-audio/iPad 2 speaker, headphones and microphones.conf" \
  "$ROOTFS/usr/share/alsa/ucm2/conf.d/s5l-audio/iPad 2 speaker, headphones and microphones.conf"
install -D -m 0644 -o 0 -g 0 \
  "$UCM_SRC/conf.d/s5l-audio/iPad 2 (Mid 2012) speaker, headphones and microphones.conf" \
  "$ROOTFS/usr/share/alsa/ucm2/conf.d/s5l-audio/iPad 2 (Mid 2012) speaker, headphones and microphones.conf"

# ---------------------------------------------------------------------------
# 6. Configure Europe/Warsaw timezone
# ---------------------------------------------------------------------------
TZ_NAME="$(tr -d '[:space:]' < "$PATCHES_DIR/timezone/timezone")"
if [[ ! -f "$ROOTFS/usr/share/zoneinfo/$TZ_NAME" ]]; then
  echo "ERROR: timezone data missing in rootfs: /usr/share/zoneinfo/$TZ_NAME" >&2
  exit 1
fi
echo "[p5-rootfs] Setting timezone to $TZ_NAME ..."
ln -snf "/usr/share/zoneinfo/$TZ_NAME" "$ROOTFS/etc/localtime"
printf '%s\n' "$TZ_NAME" > "$ROOTFS/etc/timezone"
chown 0:0 "$ROOTFS/etc/timezone"
chmod 0644 "$ROOTFS/etc/timezone"

# ---------------------------------------------------------------------------
# 7. Install Firefox 512 MB RAM distribution policies.json
# ---------------------------------------------------------------------------
FF_POL="$PATCHES_DIR/firefox/policies.json"
python3 -m json.tool "$FF_POL" >/dev/null
echo "[p5-rootfs] Installing Firefox 512 MB RAM policies.json ..."
install -D -m 0644 -o 0 -g 0 "$FF_POL" "$ROOTFS/usr/lib/firefox/distribution/policies.json"

# ---------------------------------------------------------------------------
# 8. ARMv7 chroot steps: wireless-regdb via pacman -U, depmod, checks, ldconfig
# ---------------------------------------------------------------------------
echo "[p5-rootfs] Mounting virtual filesystems for ARMv7 chroot ..."
setup_chroot_mounts

REGDB_PKG=$(ls -1 "$PATCHES_DIR"/wireless-regdb/wireless-regdb-*.pkg.tar.* 2>/dev/null | grep -v '\.sig$' | head -n 1 || true)
if [[ -z "$REGDB_PKG" || ! -f "$REGDB_PKG" ]]; then
  echo "ERROR: missing wireless-regdb package in $PATCHES_DIR/wireless-regdb/" >&2
  exit 1
fi
REGDB_BASE=$(basename "$REGDB_PKG")
echo "[p5-rootfs] Installing $REGDB_BASE via ARMv7 chroot pacman -U ..."
install -m 0644 "$REGDB_PKG" "$ROOTFS/tmp/$REGDB_BASE"
if [[ -f "${REGDB_PKG}.sig" ]]; then
  install -m 0644 "${REGDB_PKG}.sig" "$ROOTFS/tmp/${REGDB_BASE}.sig"
fi
chroot "$ROOTFS" /usr/bin/pacman --noconfirm --needed --disable-sandbox -U "/tmp/$REGDB_BASE"
rm -f "$ROOTFS/tmp/$REGDB_BASE" "$ROOTFS/tmp/${REGDB_BASE}.sig"

# Clean any stray gpg-agent sockets after pacman -U
chroot "$ROOTFS" /usr/bin/gpgconf --homedir /etc/pacman.d/gnupg --kill all || true
rm -f "$ROOTFS"/etc/pacman.d/gnupg/S.* "$ROOTFS"/etc/pacman.d/gnupg/reader_*.status 2>/dev/null || true

# Verify pacman DB integrity for wireless-regdb & xdg-desktop-portal-gtk
echo "[p5-rootfs] Verifying pacman DB integrity ..."
chroot "$ROOTFS" /usr/bin/pacman -Qk wireless-regdb
chroot "$ROOTFS" /usr/bin/pacman -Qk xdg-desktop-portal-gtk
test -f "$ROOTFS/usr/lib/firmware/regulatory.db"
test -f "$ROOTFS/usr/lib/firmware/regulatory.db.p7s"

# Regenerate depmod for installed kernel release(s)
for moddir in "$ROOTFS"/usr/lib/modules/*; do
  if [[ -d "$moddir" ]]; then
    krel=$(basename "$moddir")
    echo "[p5-rootfs] Running ARMv7 depmod -a $krel ..."
    chroot "$ROOTFS" /usr/bin/depmod -a "$krel"
  fi
done

# Validate PipeWire/WirePlumber drop-in parsing
echo "[p5-rootfs] Verifying PipeWire & WirePlumber configs ..."
chroot "$ROOTFS" /usr/bin/pw-config -n pipewire.conf list module.rt.args >/dev/null
chroot "$ROOTFS" /usr/bin/pw-config -n pipewire-pulse.conf list module.rt.args >/dev/null
chroot "$ROOTFS" /usr/bin/pw-config -n client.conf list module.rt.args >/dev/null
chroot "$ROOTFS" /usr/bin/pw-config -n /etc/wireplumber/wireplumber.conf.d/95-k93a-no-libcamera.conf list wireplumber.profiles >/dev/null
chroot "$ROOTFS" /usr/bin/pw-config -n /etc/wireplumber/wireplumber.conf.d/95-k93a-no-rtkit.conf list module.rt.args >/dev/null

# Verify Phase 4 preserved goodies
echo "[p5-rootfs] Verifying Phase 4 preserved files & safety invariants ..."
KEY_COUNT=$(grep -c -v '^[[:space:]]*$' "$ROOTFS${TABLET_HOME}/.ssh/authorized_keys" || true)
if [[ "$KEY_COUNT" -lt 3 ]]; then
  echo "ERROR: expected >=3 SSH authorized_keys, found $KEY_COUNT" >&2
  exit 1
fi
for f in \
  "$ROOTFS/etc/dropbear/dropbear_ed25519_host_key" \
  "$ROOTFS/etc/dropbear/dropbear_ecdsa_host_key" \
  "$ROOTFS/etc/dropbear/dropbear_rsa_host_key" \
  "$ROOTFS/etc/systemd/system/orchard-ssh.service" \
  "$ROOTFS/usr/libexec/orchard-usb-network" \
  "$ROOTFS/usr/local/bin/k93a-cam-orient-probe" \
  "$ROOTFS/usr/lib/xdg-desktop-portal-gtk" \
  "$ROOTFS/etc/xdg/xdg-desktop-portal/labwc-portals.conf" \
  "$ROOTFS/etc/systemd/user/xdg-desktop-portal-gtk.service.d/95-k93a-lowram.conf" \
  "$ROOTFS/etc/wireplumber/wireplumber.conf.d/95-k93a-no-libcamera.conf" \
  "$ROOTFS/etc/systemd/system/k93a-nbd-suspend-inhibit.service"; do
  if [[ ! -e "$f" ]]; then
    echo "ERROR: required Phase 4 file missing: $f" >&2
    exit 1
  fi
done
echo "[p5-rootfs] Preserved Phase 4 checks PASSED ($KEY_COUNT SSH keys, Dropbear host keys, probe, portal, WirePlumber)."

# Verify omacam executes cleanly under ARMv7 chroot
echo "[p5-rootfs] Smoke-testing ARMv7 omacam --version inside chroot ..."
chroot "$ROOTFS" /usr/bin/omacam --version

# LAST: regenerate ld.so.cache, journal catalog, and /etc/.updated + /var/.updated
echo "[p5-rootfs] Running ARMv7 ldconfig -X ..."
chroot "$ROOTFS" /usr/bin/ldconfig -X
echo "[p5-rootfs] Updating systemd journal catalog ..."
chroot "$ROOTFS" /usr/bin/journalctl --update-catalog
echo "[p5-rootfs] Writing /etc/.updated and /var/.updated via systemd-update-done ..."
chroot "$ROOTFS" /usr/lib/systemd/systemd-update-done

cleanup_mounts
trap - EXIT

echo "[p5-rootfs] Phase 5 rootfs customization complete."
