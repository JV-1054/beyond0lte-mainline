#!/bin/bash
# Build the minimal S10e (beyond0lte) mainline test initramfs.
#
# Contents: static busybox, an /init that runs the bring-up checklist
# and loops forever on the console (also capturing the full boot log
# to a microSD card when one is present), the kernel modules, and the
# BCM4775 sensor-hub
# firmware at the exact path the driver requests
# (/lib/firmware/brcm/bcm4775-shub.patch).
#
# This is NOT a boot image. Packing Image + DTB + this ramdisk into a
# boot.img the bootloader accepts is a separate step.
#
# Usage: scripts/build-test-initramfs.sh <modules_dir> <firmware_patch> <output.cpio.gz> [reboot_cmd]
#   <modules_dir>   e.g. artifacts/modules/lib/modules/7.2.0-rc2-beyond0lte-mainline-s10e
#   <reboot_cmd>    optional static aarch64 helper that reboots with a
#                   command string ("reboot download"); without it the
#                   initramfs has no way to hand the phone back to Odin
# Env: BUSYBOX_BIN  busybox binary to pack (default: busybox in PATH)

set -euo pipefail

die() {
  printf 'error: %s\n' "$*" >&2
  exit 1
}

MODULES_DIR=${1:?usage: build-test-initramfs.sh <modules_dir> <firmware_patch> <output.cpio.gz>}
FIRMWARE=${2:?usage: build-test-initramfs.sh <modules_dir> <firmware_patch> <output.cpio.gz>}
OUTPUT=${3:?usage: build-test-initramfs.sh <modules_dir> <firmware_patch> <output.cpio.gz>}
REBOOT_CMD=${4:-}
MODULES_DIR=${MODULES_DIR%/}

BUSYBOX_BIN=${BUSYBOX_BIN:-}
if [ -z "$BUSYBOX_BIN" ]; then
  BUSYBOX_BIN=$(command -v busybox || true)
fi
[ -n "$BUSYBOX_BIN" ] || die "busybox not found; set BUSYBOX_BIN to a static busybox binary"
[ -x "$BUSYBOX_BIN" ] || die "busybox binary not executable: $BUSYBOX_BIN"
[ -d "$MODULES_DIR" ] || die "modules dir not found: $MODULES_DIR"
[ -s "$FIRMWARE" ] || die "firmware patch not found or empty: $FIRMWARE"
grep -Fq '<AsicVersion=0x004775B0>' "$FIRMWARE" \
  || die "firmware lacks BCM4775 marker <AsicVersion=0x004775B0>: $FIRMWARE"
command -v cpio >/dev/null || die "cpio not found in PATH (install cpio)"
command -v gzip >/dev/null || die "gzip not found in PATH"
if [ -n "$REBOOT_CMD" ]; then
  [ -s "$REBOOT_CMD" ] || die "reboot helper not found or empty: $REBOOT_CMD"
fi

OUT_DIR=$(dirname "$OUTPUT")
mkdir -p "$OUT_DIR"
OUT_DIR=$(cd "$OUT_DIR" && pwd)
OUTPUT_ABS="$OUT_DIR/$(basename "$OUTPUT")"

ROOT=$(mktemp -d)
trap 'rm -rf "$ROOT"' EXIT

mkdir -p "$ROOT/bin" "$ROOT/sbin" "$ROOT/proc" "$ROOT/sys" "$ROOT/dev" \
  "$ROOT/run" "$ROOT/root" "$ROOT/tmp" \
  "$ROOT/lib/modules" "$ROOT/lib/firmware/brcm"

cp "$BUSYBOX_BIN" "$ROOT/bin/busybox"
chmod 0755 "$ROOT/bin/busybox"
# Hardcoded applet list: no host execution needed, works for a
# cross-arch binary that cannot run on the build host.
for applet in sh mount umount cat ls uname dmesg hostname lsmod insmod \
  modprobe depmod mdev mkdir sleep grep find sort head tail zcat gzip \
  cp rm ln poweroff reboot sync; do
  ln -sf busybox "$ROOT/bin/$applet"
done

cp -a "$MODULES_DIR" "$ROOT/lib/modules/"
# modules_install leaves build/source symlinks to the build tree.
# They point nowhere on the device; drop them.
rm -f "$ROOT"/lib/modules/*/build "$ROOT"/lib/modules/*/source

cp "$FIRMWARE" "$ROOT/lib/firmware/brcm/bcm4775-shub.patch"

# The reboot helper is optional: it only exists when the build job
# compiled it, and the init only uses it when the boot args ask for a
# hand-off and the kernel exposes the bootloader's reboot modes.
if [ -n "$REBOOT_CMD" ]; then
  cp "$REBOOT_CMD" "$ROOT/bin/reboot-cmd"
  chmod 0755 "$ROOT/bin/reboot-cmd"
fi

cat > "$ROOT/init" <<'INIT'
#!/bin/sh
PATH=/bin:/sbin
export PATH

# Mount order is critical and was proven in local QEMU repro:
# devtmpfs automount populates /dev/console but NOT /dev/kmsg on some
# kernels, so every /dev/kmsg write before an explicit devtmpfs mount
# fails silently, and a failed 'exec 1>/dev/kmsg' leaves PID 1's stdout
# closed for the rest of the boot (all checklist output lost).
mount -t proc proc /proc 2>/dev/null
mount -t devtmpfs devtmpfs /dev 2>/dev/null
echo 7 > /proc/sys/kernel/printk 2>/dev/null

# Console output channel: kmsg if available, else the raw console.
if [ -c /dev/kmsg ]; then
  OUT=/dev/kmsg
else
  OUT=/dev/console
fi

# First contact proof: visible from loglevel=7 bootargs even if the raise
# above fails.
echo "ICDBG3: INIT ENTERED" > "$OUT" 2>/dev/null

# V14 finding: S-Boot arms the multistage cluster watchdog (cl2, 0x10060000)
# and the mainline driver's tmr_atboot=0 stop does not disarm it, so the
# phone reboots ~30 s in. Pet every watchdog device immediately - devtmpfs
# automount already populated /dev, no mounts or mdev needed first - and
# keep petting from a background loop.
for w in /dev/watchdog0 /dev/watchdog1 /dev/watchdog; do
  if [ -c "$w" ]; then
    echo "V" > "$w" 2>/dev/null
    echo "WDLOG: petting $w" > "$OUT" 2>/dev/null
  else
    echo "WDLOG: missing $w" > "$OUT" 2>/dev/null
  fi
done
(p=0; while true; do
  for w in /dev/watchdog0 /dev/watchdog1 /dev/watchdog; do
    echo V > "$w" 2>/dev/null
  done
  p=$((p+1)); echo "PET $p" > "$OUT" 2>/dev/null
  sleep 2
done) &
echo "WDLOG: petting loop running" > "$OUT" 2>/dev/null

# Redirect both fds to the raw console: tty writes have no record rules
# and no ratelimit. The /dev/kmsg channel is reserved for the few strings
# that must land in the pstore console ring on the phone and for the CI
# gate assertions - /dev/kmsg silently DROPS writes beyond ~10 per 5 s,
# which ate whole checklist sections and the first ALIVE beat before.
exec 1>/dev/console 2>/dev/console

mount -t sysfs sysfs /sys 2>/dev/null
mount -t pstore pstore /sys/fs/pstore 2>/dev/null
mkdir -p /dev/pts /run /tmp
mdev -s 2>/dev/null

echo "=== S10e mainline test initramfs ==="
hostname s10e 2>/dev/null || echo s10e > /proc/sys/kernel/hostname
uname -a
cat /proc/version
echo "--- cmdline ---"
cat /proc/cmdline

echo "MARKER: INIT_START"
echo "MARKER: INIT_START" > "$OUT" 2>/dev/null

echo "--- sdcard log capture ---"
mkdir -p /mnt/sd
SDDEV=""
# Single pass: the dwmmc driver probes via initcalls before /init runs,
# so an SD card present at boot is already visible here. No retry sleep:
# every guest second costs ~50-100 wall seconds under TCG in CI.
for d in /dev/mmcblk1p1 /dev/mmcblk0p1 /dev/mmcblk1 /dev/mmcblk0; do
  if [ -b "$d" ]; then SDDEV=$d; break; fi
done
LOG=""
if [ -n "$SDDEV" ]; then
  if mount -t exfat "$SDDEV" /mnt/sd 2>/dev/null || mount -t vfat "$SDDEV" /mnt/sd 2>/dev/null; then
    LOG=/mnt/sd/s10e-boot.log
    {
      echo "=== S10E MAINLINE TEST BOOT (SD capture) ==="
      uname -a
      cat /proc/cmdline
      echo "--- dmesg at INIT_START ---"
      dmesg
    } >> "$LOG" 2>/dev/null
    sync
    echo "SDLOG: capturing to $SDDEV:$LOG"
  else
    echo "SDLOG: mount failed for $SDDEV"
  fi
else
  echo "SDLOG: no SD device found"
fi

echo "--- pstore (previous boot, if any) ---"
if ls /sys/fs/pstore/* >/dev/null 2>&1; then
  for f in /sys/fs/pstore/*; do
    echo "--- $f (tail) ---"
    tail -n 150 "$f" 2>/dev/null
    if [ -n "$LOG" ]; then tail -n 150 "$f" >> "$LOG" 2>/dev/null; fi
  done
else
  echo "(no pstore files)"
fi
echo "MARKER: PSTORE_DUMPED"

echo "--- config (expect KSU/BCM4775 =y) ---"
if [ -r /proc/config.gz ]; then
  zcat /proc/config.gz | grep -E 'CONFIG_(KSU|IIO_BCM4775_SHUB)='
else
  echo "/proc/config.gz not available"
fi

echo "--- modules ---"
ls /lib/modules/*/kernel/ 2>/dev/null
lsmod 2>/dev/null || cat /proc/modules
echo "MARKER: insmod skipped (bring-up diag)" > "$OUT" 2>/dev/null

echo "--- devicetree: BCM4775 sensorhub node ---"
ls /sys/firmware/devicetree/base/ 2>/dev/null
SHUB=$(find /sys/firmware/devicetree/base -maxdepth 4 -name 'sensorhub@*' 2>/dev/null | head -n 1)
if [ -n "$SHUB" ]; then
  echo "FOUND $SHUB"
  ls "$SHUB"
else
  echo "MISSING sensorhub node"
fi

echo "--- firmware ---"
ls -l /lib/firmware/brcm/bcm4775-shub.patch 2>/dev/null \
  || echo "MISSING /lib/firmware/brcm/bcm4775-shub.patch"

echo "--- sensor hub / IIO ---"
ls /sys/bus/iio/devices/ 2>/dev/null || echo "no /sys/bus/iio/devices"

echo "--- dmesg (egis / bcm4775 / kernelsu) ---"
dmesg | grep -i -E 'bcm4775|sensorhub|kernelsu' \
  || echo "no matching lines"

echo "--- dmesg tail (last 80) ---"
dmesg | tail -n 80
echo "MARKER: INIT_COMPLETE looping forever (hold Power to exit)"
echo "MARKER: INIT_COMPLETE" > "$OUT" 2>/dev/null
if [ -n "$LOG" ]; then
  cat /proc/kmsg >> "$LOG" &
  echo "SDLOG: kmsg streaming to $LOG"
fi
sync

# Hand-off to the host, on request only.
#
# The Exynos device tree carries the bootloader's reboot magics and the
# base configuration builds the driver that writes them, so a running
# kernel can put the handset into the download port with "reboot
# download". That is how the boot reports back to the machine that
# flashed it: the phone reappears on the USB download port, which is a
# fact the host can see, and Odin can reach it without anybody holding
# a key combination.
#
# It takes three things, and all three have to be there:
#   - the boot args ask for it: handoff=download
#   - the kernel published the modes: the reboot-mode sysfs file
#   - the helper that can pass a command string: /bin/reboot-cmd
# BusyBox's reboot cannot pass a command, which is why the helper
# exists.
#
# The sysfs file is not called "modes". The driver registers the
# attribute as "reboot_modes" (DEVICE_ATTR_RO(reboot_modes) in
# drivers/power/reset/reboot-mode.c) inside a class device named after
# the driver, so the path is:
#     /sys/class/reboot-mode/syscon-reboot-mode/reboot_modes
# Looking for ".../modes" finds nothing, and the hand-off never arms.
MODES=
for m in /sys/class/reboot-mode/*/reboot_modes \
         /sys/class/reboot-mode/*/modes; do
  if [ -r "$m" ]; then
    MODES=$m
    break
  fi
done
HANDOFF=none
HANDOFF_WHY="no request on the command line"
if grep -qs 'handoff=download' /proc/cmdline 2>/dev/null; then
  if [ -n "$MODES" ] && grep -qw download "$MODES" 2>/dev/null; then
    if [ -x /bin/reboot-cmd ]; then
      HANDOFF=download
      HANDOFF_WHY="armed"
    else
      HANDOFF_WHY="the reboot helper is missing"
    fi
  elif [ -z "$MODES" ]; then
    HANDOFF_WHY="the kernel published no reboot mode file"
  else
    HANDOFF_WHY="the kernel published no download mode"
  fi
fi
echo "HANDOFF: $HANDOFF ($HANDOFF_WHY)" > "$OUT" 2>/dev/null

n=0
while true; do
  n=$((n+1))
  echo "ALIVE $n" > "$OUT" 2>/dev/null
  # The reason, on every beat: the console keeps the last lines only,
  # so a one-off line at boot is gone by the time anybody looks.
  echo "HANDOFF: $HANDOFF ($HANDOFF_WHY)" > "$OUT" 2>/dev/null
  # Every tenth beat, the details of why: the command line the kernel
  # actually got, the modes the reboot driver published, and what the
  # kernel said about them.
  if [ $((n % 10)) -eq 0 ]; then
    {
      echo "--- status ---"
      echo "CMD: $(cat /proc/cmdline 2>/dev/null)"
      echo "UP: $(cat /proc/uptime 2>/dev/null)"
      echo "MODES: $(cat "$MODES" 2>/dev/null || echo '(absent)')"
      echo "RBM: $(ls -R /sys/class/reboot-mode 2>/dev/null | tr '\n' ' ')"
      echo "DM: $(dmesg 2>/dev/null | grep -i -E 'reboot-mode|reboot mode|syscon' | tail -n 3 | tr '\n' '|')"
      # The ramoops survives a warm reset, so after the second boot the
      # previous boot's kernel log is here. It is the only record of
      # what the drivers said before the reset.
      for f in /sys/fs/pstore/*; do
        [ -f "$f" ] || continue
        echo "--- pstore $(basename "$f") ---"
        tail -n 40 "$f" 2>/dev/null
      done
    } > "$OUT" 2>/dev/null
  fi
  [ -n "$LOG" ] && sync
  # Give the kernel time to settle, then hand over. Thirty beats are
  # two and a half minutes: long enough that the whole boot is done,
  # short enough that the host is not left waiting.
  if [ "$HANDOFF" = download ] && [ "$n" -ge 30 ]; then
    echo "MARKER: HANDOFF_DOWNLOAD" > "$OUT" 2>/dev/null
    sync
    sleep 2
    # The helper only comes back if the reboot syscall was refused.
    # Its exit code is the clue, so capture it instead of shrugging.
    /bin/reboot-cmd download
    HRC=$?
    echo "HANDOFF: reboot-cmd returned rc=$HRC" > "$OUT" 2>/dev/null
    echo "MARKER: HANDOFF_FAILED rc=$HRC" > "$OUT" 2>/dev/null
  fi
  sleep 5
done
INIT
chmod 0755 "$ROOT/init"

# Reproducible timestamps in the archive.
find "$ROOT" -exec touch -h -t 197001010000.00 {} +

(
  cd "$ROOT"
  find . -print0 | sort -z | cpio --null -o -H newc --owner root:root --quiet \
    | gzip -n > "$OUTPUT_ABS.tmp"
)
mv "$OUTPUT_ABS.tmp" "$OUTPUT_ABS"

printf 'Wrote %s (%s bytes)\n' "$OUTPUT_ABS" "$(stat -c %s "$OUTPUT_ABS")"
