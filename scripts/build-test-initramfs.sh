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

warn() {
  printf 'warning: %s\n' "$*" >&2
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
[ -f "$BUSYBOX_BIN" ] || die "busybox binary not found: $BUSYBOX_BIN"
if [ ! -x "$BUSYBOX_BIN" ] && [ -z "${BUSYBOX_APPLETS_FILE:-}" ]; then
  die "busybox binary not executable: $BUSYBOX_BIN"
fi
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
  "$ROOT/run" "$ROOT/root" "$ROOT/tmp" "$ROOT/etc" "$ROOT/var" "$ROOT/home" \
  "$ROOT/lib/modules" "$ROOT/lib/firmware/brcm" \
  "$ROOT/usr/bin" "$ROOT/usr/sbin"

cp "$BUSYBOX_BIN" "$ROOT/bin/busybox"
# The initramfs carries the shell once, at bin/busybox, executable.
chmod 0755 "$ROOT/bin/busybox"

# Ask the binary which applets it actually has, once, before any link is
# made. Every link below is a symlink to busybox, so a name this build
# does not carry produces a dangling link that only shows up as
# "not found" on the handset, minutes into a boot, with no console to
# read it on. The build host is the last place where that is cheap to
# find out.
#
# The list is asked for once and grepped, rather than asked per name:
# "--list" costs a process, and this runs 120 times otherwise.
#
# It is asked for only when this host can actually run the binary. The
# arm64 image is routinely built on an amd64 machine, where executing
# it fails with ENOEXEC - and under "set -e" that failure, inside a
# command substitution, takes the whole build down with it. Deciding
# by architecture is not an option here (the cross build is normal), so
# the rule is: if it does not run, say so and carry on unchecked.
# BUSYBOX_APPLETS_FILE lets the caller supply the names as data instead.
BB_APPLETS=""
if [ -n "${BUSYBOX_APPLETS_FILE:-}" ]; then
  if [ -r "$BUSYBOX_APPLETS_FILE" ]; then
    BB_APPLETS=$(tr ', ' '\n\n' < "$BUSYBOX_APPLETS_FILE" | sed '/^$/d')
  else
    die "BUSYBOX_APPLETS_FILE not readable: $BUSYBOX_APPLETS_FILE"
  fi
elif "$ROOT/bin/busybox" --list >"$ROOT/bb-applets" 2>/dev/null; then
  BB_APPLETS=$(tr ', ' '\n\n' < "$ROOT/bb-applets" | sed '/^$/d')
fi
if [ -z "$BB_APPLETS" ]; then
  warn "cannot run this busybox on this host; applet availability unchecked"
fi

# Applets the boot path cannot work without, as opposed to ones that are
# merely useful. These are checked even when --list said nothing.
BOOT_CRITICAL="sh mount umount mountpoint mdev losetup switch_root mknod sleep"

MISSING=""
FATAL=""
for applet in sh ash mount umount mountpoint cat ls uname dmesg hostname lsmod insmod \
  modprobe depmod mdev mkdir sleep grep find sort head tail zcat gzip \
  cp rm ln poweroff reboot sync dd wc date tr setsid getty login stty \
  ps kill env id whoami groups tty more vi sed expr cut paste \
  tee touch mv rmdir chmod chown basename dirname readlink realpath \
  md5sum sha1sum stat df du free ifconfig ip route ping netstat arp \
  tar gunzip bzip2 unzip xz sha256sum \
  uniq comm split seq nl tac printf test true false yes \
  losetup mkswap swapon swapoff mknod switch_root \
  clear wget telnetd httpd blkid od xxd hexdump; do
  if [ -n "$BB_APPLETS" ] && ! printf '%s\n' "$BB_APPLETS" | grep -qx "$applet"; then
    MISSING="$MISSING $applet"
    # A missing nice-to-have is dropped, not fatal: the shell does not
    # need `vi` to boot, and a dangling link is worse than no link.
    case " $BOOT_CRITICAL " in
      *" $applet "*) FATAL="$FATAL $applet" ;;
    esac
    continue
  fi
  ln -s busybox "$ROOT/bin/$applet"
done
if [ -n "$MISSING" ]; then
  warn "busybox has no:$MISSING (not linked)"
fi
if [ -n "$FATAL" ]; then
  die "busybox is missing applets the boot path needs:$FATAL"
fi

# --- the userland ------------------------------------------------------
#
# The initramfs is not just a RAM disk with one shell in it: it is the
# root filesystem the phone boots into. These are the pieces a real
# system has, and without them the shell on the USB console is a shell
# in a vacuum: no account, no home, no place to write a log.
cat > "$ROOT/etc/passwd" <<'PASSWD'
root:x:0:0:root:/root:/bin/sh
daemon:x:1:1:daemon:/:/bin/false
shell:x:2:2:shell:/:/bin/false
PASSWD

cat > "$ROOT/etc/group" <<'GROUP'
root:x:0:
daemon:x:1:
shell:x:2:
GROUP

# A login with no password, on a phone that is usually connected to a
# trusted host by cable. The screen lock of the phone is not the
# security boundary here.
cat > "$ROOT/etc/shadow" <<'SHADOW'
root::19000:0:99999:7:::
daemon:*:19000:0:99999:7:::
shell:*:19000:0:99999:7:::
SHADOW

cat > "$ROOT/etc/issue" <<'ISSUE'
Redline 7.2 - mainline Linux for the Galaxy S10e.

ISSUE

cat > "$ROOT/etc/motd" <<'MOTD'
This is the Redline mainline kernel running on a Galaxy S10e.
The userland is busybox; the kernel is the phone's own hardware.

MOTD

cat > "$ROOT/etc/hosts" <<'HOSTS'
127.0.0.1	localhost redline
::1		localhost ip6-localhost
HOSTS

cat > "$ROOT/etc/fstab" <<'FSTAB'
# <device>	<dir>	<type>	<options>		<dump>	<pass>
proc		/proc	proc		defaults		0	0
sysfs		/sys	sysfs		defaults		0	0
devtmpfs	/dev	devtmpfs	defaults		0	0
FSTAB

cat > "$ROOT/root/.profile" <<'PROFILE'
export PATH=/bin:/sbin:/usr/bin:/usr/sbin
export HOME=/root
export TERM=linux
export PS1='redline # '
alias ll='ls -l'
PROFILE

: > "$ROOT/etc/profile"
cat > "$ROOT/etc/profile" <<'PROFILE2'
export PATH=/bin:/sbin:/usr/bin:/usr/sbin
export HOME=/root
export TERM=linux
export PS1='redline # '
PROFILE2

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

# Our own copy of the log. Everything the phone says should end up in a
# file as well as on the screen: the screen can only be read by a person
# with a camera, and that is the one part of this loop that needs a
# person in it.
LOGFILE=/tmp/redline.log
: > "$LOGFILE"
say() {
  echo "$*"
  echo "$*" >> "$LOGFILE" 2>/dev/null
}

# Consume the host's "report back" flag before anything else can fail.
# The flag used to be cleared only on the hand-off path, so a boot that
# died anywhere else left it armed and the *next* boot went to the
# download port on its own - which is exactly what happened twice on
# the handset. Read it once, remember it, clear it.
#
# Resolve the scratch partition by name: on this SoC the UFS host
# enumerates as sd*, so the old mmcblk*p22 scan found nothing and the
# flag was never read at all. Scratching at the device tree's by-name
# links also survives the numbering moving underneath us.
SCRATCH=""
REPORT=0
# Set when the boot got far enough to fail at something the host needs to
# see - the mount of /system, in practice. The log is written to dqmdbg
# below and the phone then hands itself back to the download port, so a
# failed boot reports without anyone standing over it. Declared here, at
# the top, because the log block that reads it runs before the mount
# code that sets it.
COLLECT=0
for t in /dev/block/by-name/dqmdbg /dev/disk/by-partlabel/dqmdbg; do
  [ -b "$t" ] && { SCRATCH="$t"; break; }
done
if [ -z "$SCRATCH" ]; then
  say "FLAG: no dqmdbg partition - cannot report back"
elif [ "$(dd if="$SCRATCH" bs=4 count=1 2>/dev/null | tr -d '\000')" = "RD01" ]; then
  REPORT=1
  printf 'RD00' | dd of="$SCRATCH" bs=4 count=1 conv=notrunc 2>/dev/null \
    || say "FLAG: could not clear RD01"
  sync
  say "FLAG: host asked for a report ($SCRATCH), cleared"
else
  say "FLAG: none requested ($SCRATCH)"
fi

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
  # The pet beat goes to the log ring only, never to the screen. The
  # screen is one page, and a line every two seconds scrolls the USB
  # summary - the thing a photograph has to show - off the top in
  # under a minute.
  p=$((p+1)); echo "PET $p" > /dev/kmsg 2>/dev/null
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

# Loop devices are how the super container gets mounted, and mdev only
# creates nodes for devices that exist when it runs. Ask the driver for
# its devices first, then make the nodes, so losetup -f has something to
# find even if the driver registered itself late.
modprobe loop 2>/dev/null
for n in 0 1 2 3 4 5 6 7; do
  [ -e "/dev/loop$n" ] && continue
  mknod "/dev/loop$n" b 7 "$n" 2>/dev/null
done
mknod /dev/loop-control c 10 237 2>/dev/null
mdev -s 2>/dev/null

say "=== S10e mainline test initramfs ==="
hostname s10e 2>/dev/null || echo s10e > /proc/sys/kernel/hostname
say "$(uname -a)"
say "--- cmdline ---"
say "$(cat /proc/cmdline)"

echo "MARKER: INIT_START"
echo "MARKER: INIT_START" > "$OUT" 2>/dev/null

# --- USB gadget ---------------------------------------------------------
#
# The DWC3 in the device tree is a USB *controller*; on its own it makes
# the phone a device that says nothing. A gadget is what gives it a
# personality: here a pair of CDC-ACM ports, so the host gets
#
#   COM/ACM 0  the kernel log, mirrored as text
#   COM/ACM 1  a root shell on the phone
#
# That is the difference between photographing the screen and reading the
# log, and between asking the phone to reboot and asking nicely.
echo "--- USB gadget ---"
GADGET=/sys/kernel/config/usb_gadget/redline
UDC_NAME=""

# The controller does not decide on its own whether it is a host or a
# device: the Type-C port does, through the role switch. A port that
# sources VBUS is a host until a role swap says otherwise, and the
# firmware runs that swap on its own schedule.
#
# That matters more than it sounds. A controller in host mode registers
# no UDC at all, so a gadget waiting for one has nothing to bind to, and
# the phone never appears on the host - not because the gadget is
# wrong, but because the port decided the phone was the one in charge.
# Ask for a device before waiting, and ask again while waiting.
force_device_role() {
  for r in /sys/class/usb_role_switch/*; do
    [ -e "$r" ] || continue
    was=$(cat "$r/role" 2>/dev/null)
    [ "$was" = "device" ] && continue
    if echo device > "$r/role" 2>/dev/null; then
      say "  role_switch $(basename "$r"): was $was, now device"
    fi
  done
}
force_device_role

# The controller registers its UDC from an initcall, but a deferred probe
# (the PHY can be late) means the node may not be there yet.
i=0
while [ $i -lt 30 ]; do
  for u in /sys/class/udc/*; do
    if [ -e "$u" ]; then UDC_NAME=$(basename "$u"); break; fi
  done
  [ -n "$UDC_NAME" ] && break
  force_device_role
  sleep 1
  i=$((i+1))
done
say "USBGADGET: udc=${UDC_NAME:-none}"

# Creating the gadget is a function because it may have to happen twice:
# once now, and once later if the controller only registers its UDC
# after the port has been talked into being a device.
GADGET_MADE=no
BIND_REFUSED=no
GADGET_BUILT=no

# The gadget's description is made once. A function instance may be
# linked into a configuration exactly once: linking it a second time
# is refused with -EEXIST, and if the configuration ends up with no
# linked function the bind fails with "needs at least one function"
# and -EINVAL. So a retry must never rebuild the description - it
# retries the bind, and nothing else.
build_gadget() {
  [ "$GADGET_BUILT" = yes ] && return 0
  if mkdir -p /sys/kernel/config 2>/dev/null; then
    mount -t configfs none /sys/kernel/config 2>/dev/null
  fi
  if ! mkdir -p "$GADGET" 2>/dev/null; then
    say "USBGADGET: configfs gadget directory refused"
    return 1
  fi
  echo 0x04e8 > "$GADGET/idVendor" 2>/dev/null
  echo 0x6860 > "$GADGET/idProduct" 2>/dev/null
  mkdir -p "$GADGET/strings/0x409" 2>/dev/null
  echo "Redline 7.2" > "$GADGET/strings/0x409/serialnumber" 2>/dev/null
  echo "Redline 7.2 mainline" > "$GADGET/strings/0x409/product" 2>/dev/null
  for fn in acm.usb0 acm.usb1; do
    # The error text matters: "No such file or directory" from a
    # function means the acm function type is not registered, while
    # "File exists" means a previous pass already made it.
    err=$(mkdir -p "$GADGET/functions/$fn" 2>&1)
    if [ -n "$err" ]; then
      say "USBGADGET: could not create $fn: $err"
    fi
  done
  err=$(mkdir -p "$GADGET/configs/c.1/strings/0x409" 2>&1)
  [ -n "$err" ] && say "USBGADGET: config directory: $err"
  echo "Redline console" > "$GADGET/configs/c.1/strings/0x409/configuration" 2>/dev/null
  # Linking a function into a configuration is what makes it real:
  # without the link the configuration is empty and the bind fails.
  #
  # The target of the link must be absolute. configfs resolves the
  # target of a symlink at the moment the link is made, against the
  # working directory of the process that made it - not against the
  # directory the link lives in. A relative target of "functions/acm"
  # therefore resolves to "/functions/acm" and the link fails with
  # ENOENT, which leaves a configuration with no functions in it: that
  # is the error the phone printed, and no amount of retrying fixes it.
  for fn in acm.usb0 acm.usb1; do
    err=$(ln -s "$GADGET/functions/$fn" "$GADGET/configs/c.1/$fn" 2>&1)
    if [ -n "$err" ]; then
      # Second try: the same link, but made from inside the gadget
      # directory, which is how the classic gadget scripts do it and
      # works with a target that is relative to the link's parent.
      err2=$(cd "$GADGET" && ln -s "functions/$fn" "configs/c.1/$fn" 2>&1)
      if [ -z "$err2" ]; then
        say "USBGADGET: linked $fn (relative)"
      else
        say "USBGADGET: could not link $fn: $err / $err2"
      fi
    else
      say "USBGADGET: linked $fn"
    fi
  done
  GADGET_BUILT=yes
  say "USBGADGET: description built (configs/c.1: $(ls "$GADGET/configs/c.1" 2>/dev/null | tr '\n' ' '))"
  return 0
}

make_gadget() {
  [ "$GADGET_MADE" = yes ] && return 0
  [ -n "$UDC_NAME" ] || return 1
  build_gadget || return 1

  # The bind is the one step that cannot be quietly retried: the error
  # it leaves in the kernel log is the answer to the gadget question.
  # Say which UDC is being asked, so "udc ... failed to start redline"
  # has a known cause.
  say "USBGADGET: binding $UDC_NAME"
  if echo "$UDC_NAME" > "$GADGET/UDC" 2>/dev/null; then
    say "USBGADGET: bound to $UDC_NAME"
    GADGET_MADE=yes
    return 0
  fi
  # Only the first refusal gets a line. The retry loop below runs every
  # five seconds and the screen has one page: a summary that scrolls
  # itself away is worse than no summary.
  [ "$BIND_REFUSED" = yes ] || say "USBGADGET: bind to $UDC_NAME refused"
  BIND_REFUSED=yes
  return 1
}
if [ -n "$UDC_NAME" ]; then
  make_gadget
else
  say "USBGADGET: no UDC or no configfs"
fi

# --- the USB console ----------------------------------------------------
#
# The ACM function only creates its serial device once the host has
# configured the gadget, so the device appears late - or never, if the
# bind failed. A shell on it is the root shell over USB, which is the
# thing this whole gadget effort is for, so the watcher starts now and
# waits for the device rather than the other way round.
(
  while true; do
    sleep 2
    for t in /dev/ttyACM0 /dev/ttyACM1; do
      [ -c "$t" ] || continue
      # One shell per port, ever.
      [ -e "/tmp/.shell${t##*/}" ] && continue
      : > "/tmp/.shell${t##*/}" 2>/dev/null
      say "USBGADGET: $t is there"
      # The log on the port the host is reading, so the host sees the
      # same answer as the screen without a photograph. In the
      # background: a write to a port no host has opened yet can block,
      # and the watcher must keep watching.
      ( tail -n 60 "$LOGFILE" 2>/dev/null > "$t" 2>/dev/null ) &
      # A banner, so the host sees what the port is before the prompt.
      {
        echo ""
        echo "Redline 7.2 - mainline Linux on a Galaxy S10e."
        echo "This is a root shell on the phone, over USB."
        echo ""
      } > "$t" 2>/dev/null
      sh -c 'exec sh' < "$t" > "$t" 2>&1 &
    done
  done
) &

# --- storage ------------------------------------------------------------
#
# The UFS controller is built into the kernel, so the phone's own
# storage appears as /dev/sda without any module loading. It is the
# difference between an initramfs and a system: something that outlives
# the boot, and somewhere for a root filesystem to live.
#
# The partitions are mounted read-only. The phone is a working device
# with the user's own data on it, and a bring-up kernel has no business
# writing to it.
STORAGE=none
mkdir -p /mnt/disk
for d in /dev/sda /dev/sda[0-9]*; do
  [ -b "$d" ] || continue
  say "STORAGE: $d"
  for fs in ext4 f2fs ext2; do
    if mkdir -p "/mnt/disk/$fs" 2>/dev/null &&
       mount -t "$fs" -o ro "$d" "/mnt/disk/$fs" 2>/dev/null; then
      STORAGE="$d ($fs)"
      say "STORAGE: $d mounted read-only as $fs"
      break
    fi
  done
done
say "STORAGE: $STORAGE"

# What the USB stack thinks it is doing. The full summary is printed at
# the very end of the init, where the screen still shows it; this early
# copy is here so that the answer survives an init that dies before it
# gets that far.
say "--- USB state ---"
for u in /sys/class/udc/*; do
  [ -e "$u" ] || continue
  say "  udc $(basename "$u") state=$(cat "$u/state" 2>/dev/null)"
done
for r in /sys/class/usb_role_switch/*; do
  [ -e "$r" ] || continue
  say "  role_switch $(basename "$r") role=$(cat "$r/role" 2>/dev/null) default=$(cat "$r/default_role" 2>/dev/null)"
done

# Keep it a device. The port can change its mind when the cable moves,
# and a gadget is only useful on a controller that is a device.
(
  while true; do
    force_device_role
    # If the controller only showed up after the port was talked into
    # being a device, the gadget still has to be made.
    if [ "$GADGET_MADE" != yes ]; then
      for u in /sys/class/udc/*; do
        if [ -e "$u" ]; then UDC_NAME=$(basename "$u"); break; fi
      done
      [ -n "$UDC_NAME" ] && make_gadget
    fi
    sleep 5
  done
) &

# The tty nodes appear once the function is created and the device node
# is picked up by devtmpfs.
i=0
while [ $i -lt 10 ] && [ ! -c /dev/ttyGS0 ]; do
  sleep 1
  i=$((i+1))
done
ls -l /dev/ttyGS* 2>/dev/null
echo "MARKER: USBGADGET_READY" > "$OUT" 2>/dev/null

# Port 0: the kernel log, as text, forever. Reading /dev/kmsg starts at
# the oldest message still in the ring, so the host sees the whole boot
# and then everything after it.
if [ -c /dev/ttyGS0 ] && [ -c /dev/kmsg ]; then
  (
    while true; do
      cat /dev/kmsg 2>/dev/null | while IFS= read -r line; do
        printf '%s\n' "$line" > /dev/ttyGS0 2>/dev/null || break
      done
      sleep 1
    done
  ) &
fi

# Port 1: a shell. With this the phone can be told to go back to the
# download port without anyone touching the keys.
if [ -c /dev/ttyGS1 ]; then
  (
    while true; do
      sh -i < /dev/ttyGS1 > /dev/ttyGS1 2>&1
      sleep 1
    done
  ) &
fi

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
say "MARKER: INIT_COMPLETE looping forever (hold Power to exit)"
echo "MARKER: INIT_COMPLETE" > "$OUT" 2>/dev/null
if [ -n "$LOG" ]; then
  cat /proc/kmsg >> "$LOG" &
  echo "SDLOG: kmsg streaming to $LOG"
fi
sync

# --- leaving the log where the host can read it ---------------------------
#
# A screen can only be read by a person with a camera. The handset has
# a partition Android never touches (dqmdbg: GPT partition 22, 16 MiB
# of raw space, outside every filesystem), so the init writes the log
# there and the host reads it back with adb after putting the stock boot
# back. The first four bytes of that partition are a flag: if the host
# writes "RD01" there before flashing this image, the phone writes its
# log and then hands itself back to the download port, and the whole
# round trip needs nobody's hands at all. The flag itself is read and
# cleared at the top of this script, not here - see "$REPORT".
# The log itself is written late, after the mount has been tried - see
# log_to_host below. Writing it here was the reason a failed mount left
# no evidence anywhere: this block ran before the mount, so the log
# never contained its result, and the hand-off could never be triggered
# by a failure it had not yet seen. Collect the scratch partition now,
# write later.
# The scratch partition is dqmdbg, GPT entry 22. Ask the GPT link first:
# on this SoC the UFS host enumerates as sd*, not mmcblk*, and a scan of
# /dev/mmcblk* alone finds nothing at all - the log was never written on
# the handset for exactly that reason.
TARGET="$SCRATCH"
if [ -z "$TARGET" ]; then
  for d in /dev/mmcblk* /dev/sd?; do
    [ -b "$d" ] || continue
    for p in "$d"p* "$d"[0-9]*; do
      [ -b "$p" ] || continue
      n=${p##*[!0-9]}
      sz=$(cat "/sys/class/block/$(basename "$p")/size" 2>/dev/null)
      if [ "$n" = "22" ] && [ "$sz" = "32768" ]; then
        TARGET="$p"
      fi
    done
  done
fi

# write_scratch_log -- put the current state on dqmdbg.
#
# Split out of log_to_host because a *successful* boot needs it too, and
# that was the gap that cost a whole flash: stage 1 handed the phone to
# the ROM with switch_root, which discards the initramfs and with it
# every line this script had written, and dqmdbg still held the previous
# build's log. A host then had no way to tell "the hand-over worked and
# Android crashed later" from "the hand-over never happened".
write_scratch_log () {
  [ -n "$TARGET" ] || return 1
  {
    echo "REDLINE-LOG-V1"
    echo "stage: $1"
    echo "kernel: $(uname -a)"
    echo "cmdline: $(cat /proc/cmdline)"
    echo "ROM_WHY: $ROM_WHY"
    echo "COLLECT: $COLLECT"
    cat "$LOGFILE"
  } > /tmp/redline-out.txt 2>/dev/null
  # Offset 64 KiB: the flag lives at the start of the partition.
  dd if=/tmp/redline-out.txt of="$TARGET" bs=4096 seek=16 conv=notrunc 2>/dev/null
  sync
  say "LOGDUMP: wrote $(wc -c < /tmp/redline-out.txt) bytes to $TARGET ($1)"
}

# log_to_host -- write everything we know to dqmdbg, and decide whether
# to hand the phone back to the download port so the host can read it.
# Called after the mount has been attempted, so that the log holds
# the result of that attempt.
RETURN=""
log_to_host () {
  say "--- leaving the log for the host ---"
  dmesg >> "$LOGFILE" 2>/dev/null
  if [ -n "$TARGET" ]; then
    write_scratch_log "shell"
    # The flag was read and cleared at the top of this script; report it.
    if [ "$REPORT" = 1 ]; then
      say "LOGDUMP: the host asked for a report - handing back to the download port"
      RETURN=download
    fi
    # A boot that failed at the mount is worth reporting without being
    # asked: the log is on dqmdbg, and the next step is to put the phone
    # back on the download port so the host can read it, rather than
    # leave it in a shell nobody is watching.
    if [ "$COLLECT" = 1 ]; then
      say "LOGDUMP: the mount failed - handing back to the download port so the host can read this"
      RETURN=download
    fi
  else
    say "LOGDUMP: no scratch partition found (no dqmdbg, no mmcblk*/sd* p22 of 32768 sectors)"
  fi
}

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
# arm_handoff -- decide whether this boot will return to the download
# port. Reads $RETURN, which log_to_host sets, so it must be called after
# the mount has been tried and the log written - not here. Defined now,
# called later.
arm_handoff () {
if grep -qs 'handoff=download' /proc/cmdline 2>/dev/null || [ "$RETURN" = download ]; then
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
}

# --- the USB summary, last ------------------------------------------------
#
# This is the last thing on the screen, so it is what a photograph of the
# phone shows. It has to answer, in one page, the question the whole
# gadget effort exists for: is the phone a USB device yet, and if not,
# why not.
#
# The three answers that matter:
#   - "udc: none"                  the controller never registered a UDC
#   - "udc=..." with a role of      the controller is there, but it is a
#     "none"                         host, or nothing asked it to be a
#                                    device
#   - "udc=... state=configured"  the gadget bound, so the host should
#                                 see the phone
say "--- USB summary ---"
for u in /sys/class/udc/*; do
  [ -e "$u" ] || continue
  say "  udc $(basename "$u") state=$(cat "$u/state" 2>/dev/null)"
done
[ -n "$UDC_NAME" ] || say "  udc: none"
for r in /sys/class/usb_role_switch/*; do
  [ -e "$r" ] || continue
  say "  role_switch $(basename "$r") role=$(cat "$r/role" 2>/dev/null) default=$(cat "$r/default_role" 2>/dev/null)"
done
[ -d /sys/class/usb_role_switch ] || say "  role_switch: none"
for p in /sys/class/typec_port/*; do
  [ -e "$p" ] || continue
  say "  typec_port $(basename "$p") role=$(cat "$p/role" 2>/dev/null) data=$(cat "$p/data_role" 2>/dev/null) connected=$(cat "$p/connected" 2>/dev/null) orient=$(cat "$p/orientation" 2>/dev/null)"
done
for drv in /sys/bus/i2c/drivers/max77705-usbc \
           /sys/bus/platform/drivers/dwc3 \
           /sys/bus/platform/drivers/exynos-dwc3 \
           /sys/bus/platform/drivers/phy-exynos5-usbdrd; do
  [ -d "$drv" ] || continue
  say "  driver $(basename "$drv"): $(ls "$drv" 2>/dev/null | tr '\n' ' ')"
done
say "  typec chip: $(ls /sys/bus/i2c/devices/13-0025 2>/dev/null | tr '\n' ' ')"
say "  storage: ${STORAGE:-none}"
say "  block devices: $(ls /dev/sda* 2>/dev/null | tr '\n' ' ')"
say "--- USB log ---"
dmesg | grep -iE 'dwc3|xhci|usb|phy|max77705|typec|role|gadget' | tail -n 30

# --- stage 1: hand the boot over to a ROM --------------------------------
#
# This is the point where the bring-up kernel stops being a bring-up.
# Until now the phone has been proving it can run; from here it has to
# run somebody's /init.
#
# What a first stage has to do is narrow. Android's /init runs as
# stage 2 and expects /system, /vendor, /product, /odm and /system_ext to
# be there already, mounted read-only, because its own fstab only knows
# about /data and the rest of the read-write world. Their fstype is not
# in the bootloader: vendor/etc/fstab lists erofs for some and ext4 for
# others, and an image is free to swap them. Try both, in that order.
#
# If any of this fails the boot does not stop: it falls back to the
# shell, and says why. A phone that reaches a root shell with the reason
# on the console is worth more than a phone that panics on a missing
# mount.
ROM=""
ROM_WHY=""

rom_try_mount () {
  local dev="$1" dir="$2" t
  for t in ext4 erofs f2fs; do
    mount -t "$t" -o ro "$dev" "$dir" 2>/dev/null || continue
    echo "$t"
    return 0
  done
  return 1
}

# ---------------------------------------------------------------------
# The super partition, composed the way Android's init composes it.
#
# /dev/sda25 is not a filesystem and never was. It is the *container*:
#
#     0     .. 4 KiB        LpMetadataGeometry (magic 0x616c4467)
#     4 KiB .. 8 KiB        geometry backup
#     8 KiB .. 8+1 MiB      LP_A metadata  (magic 0x414c5030, "LP_A")
#     ...                    backups of each slot
#     first_logical_sector   the logical partitions themselves
#
# and system, vendor, product, odm and system_ext are dm-linear slices of
# it, described only in that metadata. Reading sda25 directly returns
# zeros for exactly that reason - everything lives past the reserved
# area, at sector 2048 on this phone - and a mount attempt there can only
# ever fail. The old code did not know this and reported "did not mount".
#
# The layout below is LpMetadataHeader from
#   system/core/fs_mgr/liblp/include/liblp/metadata_format.h
# read little-endian, every field the width that header says:
#
#   0  magic u32      4  major u16    6  minor u16   8  header_size u32
#   12 header_checksum u8[32]        44 tables_size u32
#   48 tables_checksum u8[32]
#   80 partitions   { u32 offset, u32 num_entries, u32 entry_size }
#   92 extents      { ... }          104 groups     { ... }
#   116 block_devices { ... }
#
# A partition entry is name[36] then u32 attributes, first_extent_index,
# num_extents, group_index. An extent is u64 num_sectors, u32 target_type,
# u64 target_data, u32 target_source; target_type 0 is dm-linear and
# target_data is the starting sector inside the container.
# ---------------------------------------------------------------------

# le_u32 <file> <offset> -- one little-endian 32-bit word, decimal.
le_u32 () {
  dd if="$1" bs=1 skip="$2" count=4 2>/dev/null | od -An -tu4 | tr -d ' '
}

# le_u64 <file> <offset>
le_u64 () {
  local lo hi
  lo=$(le_u32 "$1" "$2") || return 1
  hi=$(le_u32 "$1" "$(( $2 + 4 ))") || return 1
  echo $(( lo + hi * 4294967296 ))
}

# lp_note -- a diagnostic that survives a command substitution.
#
# lp_compose is called as $(lp_compose ...), which captures its stdout in
# a subshell. A plain `say` there would be swallowed, which is why the
# first attempt at this debugging produced no evidence at all: the
# parser ran, failed, and said nothing anyone could read. Write to the
# log file and the console directly - those are file descriptors, not
# captured stdout, so they get through.
lp_note () {
  echo "LP: $*" >> "$LOGFILE" 2>/dev/null
  echo "LP: $*" > "$OUT" 2>/dev/null
}

# lp_compose <container> <metadata-offset> <partition> <mountpoint> --
# mount one logical partition taken from the container's metadata, and
# echo the filesystem type. Returns non-zero and says why if the
# metadata does not describe it.
lp_compose () {
  local dev="$1" meta="$2" want="$3" dir="${4:-/system}" hdr hsz magic major
  hdr=/tmp/.lp_hdr; : > "$hdr" 2>/dev/null || hdr=/run/.lp_hdr
  dd if="$dev" bs=1 skip="$meta" count=256 2>/dev/null > "$hdr" || {
    lp_note "cannot read metadata at $meta of $dev"; return 1; }
  magic=$(le_u32 "$hdr" 0)
  lp_note "magic=$magic (want 1095520304) at $meta of $dev"
  if [ "$magic" != "1095520304" ]; then   # 0x414c5030, "LP_A"
    lp_note "metadata at $meta is not LP (magic $magic)"
    rm -f "$hdr"; return 1
  fi
  major=$(dd if="$hdr" bs=1 skip=4 count=2 2>/dev/null | od -An -tu2 | tr -d ' ')
  hsz=$(le_u32 "$hdr" 8)
  # Table descriptors are relative to the end of the header, and each
  # entry has its own size - read it, never assume it.
  local poff pnum psz eoff enum esz
  poff=$(le_u32 "$hdr" 80); pnum=$(le_u32 "$hdr" 84); psz=$(le_u32 "$hdr" 88)
  eoff=$(le_u32 "$hdr" 92); enum=$(le_u32 "$hdr" 96); esz=$(le_u32 "$hdr" 100)
  rm -f "$hdr"
  lp_note "version $major, hsz=$hsz, $pnum parts of $psz, $enum extents of $esz"

  local i name first num ext_off
  i=0
  while [ "$i" -lt "$pnum" ]; do
    name=$(dd if="$dev" bs=1 skip=$(( meta + hsz + poff + i * psz )) count=36 2>/dev/null | tr -d '\000')
    lp_note "partition $i is '$name'"
    if [ "$name" = "$want" ]; then
      # first_extent_index sits at +40, num_extents at +44
      local ent=$(( meta + hsz + poff + i * psz ))
      local eidx en
      eidx=$(dd if="$dev" bs=1 skip=$(( ent + 40 )) count=4 2>/dev/null | od -An -tu4 | tr -d ' ')
      en=$(dd if="$dev" bs=1 skip=$(( ent + 44 )) count=4 2>/dev/null | od -An -tu4 | tr -d ' ')
      lp_note "$want is partition $i, $en extent(s) from $eidx"
      # One extent is the normal case and needs no device mapper: a loop
      # device over the container at the extent's byte offset is the
      # standard way to mount a filesystem that starts partway into a
      # device, and it is what Android itself would do.
      #
      # ext4's own sb= option is not usable here, and the reason is worth
      # writing down so nobody tries it again: ext4_load_super computes
      # logical_sb_block = s_sb_block * EXT4_MIN_BLOCK_SIZE and then
      # do_div(logical_sb_block, blocksize), which divides the byte offset
      # by the block size and passes the quotient to
      # ext4_sb_bread_unmovable as a *block number within the device*.
      # The remainder is used only as an offset inside the first buffer.
      # An offset of one full block or more is therefore discarded, so
      # sb= can slide within a block and no further.
      if [ "$en" = "1" ]; then
        local eo=$(( meta + hsz + eoff + eidx * esz ))
        local start secs bytes sizelimit loop
        # Extents are in 512-byte sectors, and so is losetup's -o.
        start=$(dd if="$dev" bs=1 skip=$(( eo + 12 )) count=8 2>/dev/null \
                | od -An -tu8 | tr -d ' ')
        secs=$(dd if="$dev" bs=1 skip="$eo" count=8 2>/dev/null \
               | od -An -tu8 | tr -d ' ')
        bytes=$(( start * 512 ))
        sizelimit=$(( secs * 512 ))
        # The magic at the offset the metadata predicts, before any mount
        # is attempted: if this is not 53ef nothing else here can help.
        lp_note "$want: sector $start = byte $bytes, size $(( secs / 2048 )) MiB, magic=$(dd if="$dev" bs=1 skip=$(( bytes + 1080 )) count=2 2>/dev/null | od -An -tx1 | tr -d ' \n') (want 53ef)"
        loop=$(losetup -f 2>/dev/null)
        if [ -z "$loop" ]; then
          lp_note "no free loop device (losetup -f said nothing)"
          return 1
        fi
        # busybox losetup accepts only c d P o: f a r - no --sizelimit.
        # That is fine: the filesystem is bounded by the container, which
        # ends exactly where the next slice begins, and mounting reads
        # nothing past the superblock and the group descriptors anyway.
        if ! lp_out=$(losetup -o "$bytes" "$loop" "$dev" 2>&1); then
          lp_note "losetup -o $bytes on $loop from $dev failed: ${lp_out:-<no output>}"
          return 1
        fi
        lp_note "loop device is $loop"
        [ -d "$dir" ] || mkdir -p "$dir" 2>/dev/null
        # All three, in this order, because this ROM mixes them: system,
        # product, odm and system_ext are ext4, vendor is erofs (its
        # superblock magic e2e1f5e0 sits at +1024). erofs first costs one
        # failed mount on the ext4 ones and is right on vendor; ext4
        # first is right on four of five. Neither order is free, so try
        # them and let the filesystem say which it is.
        local t
        for t in ext4 erofs f2fs; do
          if mount -t "$t" -o ro "$loop" "$dir" 2>>"$LOGFILE"; then
            echo "$t"
            return 0
          fi
        done
        lp_note "no filesystem mounted $loop on $dir (magic at +1080=$(dd if="$dev" bs=1 skip=$(( bytes + 1080 )) count=2 2>/dev/null | od -An -tx1 | tr -d ' \n'), at +1024=$(dd if="$dev" bs=1 skip=$(( bytes + 1024 )) count=4 2>/dev/null | od -An -tx1 | tr -d ' \n'))"
        losetup -d "$loop" 2>/dev/null
        return 1
      fi
      lp_note "$want spans $en extents, which needs device mapper"
      return 1
    fi
    i=$(( i + 1 ))
  done
  lp_note "no partition named $want in the metadata"
  return 1
}

# lp_find_super -- the block device carrying the LP metadata. PROP and
# the device tree name it, and by-name links agree; try them in order.
lp_find_super () {
  local d
  for d in /dev/block/by-name/super /dev/block/by-name/system /dev/sda25; do
    [ -b "$d" ] || { lp_note "no $d"; continue; }
    # Say where it really points. by-name is a symlink the bootloader
    # made, and on this phone by-name/system is the super container, so
    # a stale or unexpected target here is worth seeing in the log.
    lp_note "$d -> $(readlink -f "$d" 2>/dev/null)"
    echo "$d"
    return 0
  done
  return 1
}


# The ROM is found by the one thing a bootable Android root cannot
# boot without: init. Everything else is downstream of it.
#
# It is mounted at /rom, not /system, and that is not a preference. This
# image is built to be the filesystem root: /init is a 16-byte symlink to
# /system/bin/init and /bin is a symlink to /system/bin, both absolute.
# Mounted at /system those links point back into themselves, which is why
# an earlier attempt mounted the image correctly, found no init and
# unmounted it again. Stage 1 ends with switch_root, exactly as the live
# ROM does when it mounts this same image at /.
ROMROOT=/rom
if [ ! -d "$ROMROOT" ]; then
  mkdir -p "$ROMROOT" 2>/dev/null
elif mountpoint -q "$ROMROOT" 2>/dev/null; then
  ROM_WHY="$ROMROOT is already a mount"
fi

if [ -d "$ROMROOT" ] && [ -z "$ROM_WHY" ]; then
  # 1. A filesystem that was attached before we got here - a dm device
  #    the bootloader composed, named after what it carries. Never
  #    guess by number: dm-0 is the ROM's root here and dm-41 is /data,
  #    and either would mount fine and be the wrong thing.
  # 2. The GPT label the device tree publishes.
  # 3. The partition the bootloader says it writes ROM installs to.
  SYS_DEV=""
  for d in /dev/block/dm-*; do
    [ -b "$d" ] || continue
    case "$(cat "/sys/block/$(basename "$d")/dm/name" 2>/dev/null)" in
      system) SYS_DEV="$d"; break ;;
    esac
  done
  for d in /dev/block/by-name/system /dev/disk/by-partlabel/system /dev/sda25; do
    [ -n "$SYS_DEV" ] && break
    [ -b "$d" ] || continue
    SYS_DEV="$d"
  done
  if [ -z "$SYS_DEV" ]; then
    ROM_WHY="no system partition to mount"
  else
    # Whatever by-name calls "system" here is the super container, not a
    # filesystem: system is a dm-linear slice recorded in its metadata.
    # Ask the metadata where that slice starts, then mount the container
    # at that offset - mounting the container's start cannot work and
    # used to waste the boot finding that out.
    if SUPER_DEV=$(lp_find_super 2>/dev/null); then
      # 12288 = 8 KiB reserved + one 4 KiB geometry block: the first LP_A
      # slot. 8192 would be the geometry backup, kept as an echo of the
      # layout rather than a guess.
      if FSTYPE=$(lp_compose "$SUPER_DEV" 12288 system "$ROMROOT" 2>/dev/null); then
        say "LP: the ROM root is mounted from $SUPER_DEV via its metadata"
        # The image is the filesystem root, so init is at /init in it
        # (a symlink to /system/bin/init) or at /system/bin/init. Both
        # are inside $ROMROOT, and both resolve correctly once
        # switch_root has made $ROMROOT the root.
        if [ -x "$ROMROOT/system/bin/init" ]; then
          INIT_PATH=/system/bin/init
          say "LP: the image carries system/bin/init"
        elif [ -x "$ROMROOT/init" ]; then
          INIT_PATH=/init
          say "LP: the image carries init at its root"
        else
          INIT_PATH=""
          say "LP: no init in the image - listing it below"
          ls "$ROMROOT" 2>/dev/null | head -20 > "$OUT" 2>/dev/null
        fi
        ROM_WHY=""
      else
        say "LP: could not mount system from metadata, falling back"
        lp_note "system did not mount; the reasons are above"
        # Ask here as well as in the loop below. A boot that fails at the
        # mount is the interesting one, and it must not sit silently in a
        # shell whose screen nobody is standing in front of.
        COLLECT=1
      fi
    else
      say "LP: no super device found (looked for by-name/super, by-name/system, /dev/sda25)"
      COLLECT=1
    fi
    if [ ! mountpoint -q "$ROMROOT" 2>/dev/null ]; then
      FSTYPE=$(rom_try_mount "$SYS_DEV" "$ROMROOT") || ROM_WHY="$SYS_DEV did not mount as ext4 either"
    fi
  fi
fi

# When that last resort fails there is one useful question and this is it:
# what is actually on the block devices? Every mount attempt at sda25 came
# back refused, and the guesswork after that is which slice holds the
# filesystem, whether the bootloader composed a dm device to carry it, and
# where by-name points - none of which is visible from a single line that
# says "did not mount". So say it once, from the device, and stop guessing.
rom_probe () {
  local d n t
  say "PROBE: by-name entries:"
  if [ -d /dev/block/by-name ]; then
    for d in /dev/block/by-name/*; do
      [ -e "$d" ] || continue
      say "PROBE:   $(basename "$d") -> $(readlink -f "$d" 2>/dev/null || echo ?)"
    done
  else
    say "PROBE:   /dev/block/by-name does not exist"
  fi
  say "PROBE: dm devices:"
  for d in /dev/block/dm-*; do
    [ -b "$d" ] || continue
    say "PROBE:   $(basename "$d") = $(cat "/sys/block/$(basename "$d")/dm/name" 2>/dev/null || echo ?)"
  done
  say "PROBE: block devices with a recognised filesystem:"
  for d in /dev/block/sda* /dev/block/dm-* /dev/block/mmcblk*; do
    [ -b "$d" ] || continue
    # blkid is in the busybox set; it reads the superblock, not the mount
    # table, so this works on a device nothing has been able to mount.
    t=$(blkid -o value -s TYPE "$d" 2>/dev/null)
    n=$(blkid -o value -s LABEL "$d" 2>/dev/null)
    [ -n "$t" ] && say "PROBE:   $d type=$t label=${n:--}"
  done
  say "PROBE: the device that was chosen: ${SYS_DEV:-none}, FSTYPE=${FSTYPE:-none}"
  for d in /dev/block/sda25 /dev/block/by-name/system; do
    [ -b "$d" ] || { say "PROBE:   $d is not a block device"; continue; }
    # ext4 puts its magic 0xEF53 at 0x438, f2fs at 0x400 - reading 8 bytes
    # from each tells us which, if either, without a mount to disagree.
    say "PROBE:   $d @0x400=$(dd if="$d" bs=1 skip=1024 count=4 2>/dev/null | od -An -tx1 | tr -d ' \n') @0x438=$(dd if="$d" bs=1 skip=1080 count=2 2>/dev/null | od -An -tx1 | tr -d ' \n')"
  done
}

if [ -n "$ROM_WHY" ] && [ -n "$SYS_DEV" ]; then
  rom_probe
fi

if [ -z "$ROM_WHY" ] && [ -z "$INIT_PATH" ]; then
  ROM_WHY="no init in the image on $SYS_DEV ($FSTYPE)"
  say "LP: neither \$ROMROOT/system/bin/init nor \$ROMROOT/init exists after the mount"
  ls "$ROMROOT" 2>/dev/null | head -20 > "$OUT" 2>/dev/null
  umount "$ROMROOT" 2>/dev/null
fi

if [ -z "$ROM_WHY" ]; then
  # /system/bin/init is a hard problem of its own: it is a dynamically
  # linked ELF, it wants Android's bionic libs, and those live in the
  # ROM's /system/lib64. The linker in this initramfs is busybox's, which
  # has never heard of them. Do the two things that make it possible:
  # put the ROM's linker at its recorded path, and mount the rest of the
  # read-only world where stage 2 expects to find it.
  for pair in "vendor:/vendor" "product:/product" "odm:/odm" "system_ext:/system_ext"; do
    name=${pair%%:*}
    dir="$ROMROOT${pair##*:}"
    # These live in the same container, as sibling slices of the same
    # metadata. Mount them the same way the root was mounted: a loop
    # device at the extent the metadata gives. A bare mount of the
    # container would read the reserved area and fail, which is what
    # this used to do. They go under $ROMROOT so that switch_root makes
    # them /vendor, /product and so on, where a first-stage Android
    # mount would find them already present.
    if [ -n "$SUPER_DEV" ] && \
       lp_compose "$SUPER_DEV" 12288 "$name" "$dir" >/dev/null 2>&1; then
      say "STAGE1: $name mounted from $SUPER_DEV via its metadata"
      continue
    fi
    say "STAGE1: $name not in the metadata - trying the device names"
    dev=""
    # The dm name identifies the payload; the GPT label is the fallback;
    # never a bare partition number, which is how a vendor mount
    # silently becomes product.
    for d in /dev/block/dm-*; do
      [ -b "$d" ] || continue
      case "$(cat "/sys/block/$(basename "$d")/dm/name" 2>/dev/null)" in
        "$name") dev="$d"; break ;;
      esac
    done
    for d in "/dev/block/by-name/$name" "/dev/disk/by-partlabel/$name"; do
      [ -n "$dev" ] && break
      [ -b "$d" ] && dev="$d"
    done
    [ -d "$dir" ] || mkdir -p "$dir" 2>/dev/null
    if [ -n "$dev" ]; then
      t=$(rom_try_mount "$dev" "$dir") || say "STAGE1: $name did not mount from $dev"
    else
      say "STAGE1: $name not found - stage 2 may mount it itself"
    fi
  done
  # The dynamic linker is named by the ELF's PT_INTERP, not found through
  # PATH. Read the interpreter instead of guessing which path a given
  # Android version uses: on this ROM /system/bin/init asks for
  # /system/bin/bootstrap/linker64, which is a plain file in the system
  # image - no symlink needed. If a ROM asks for something else, and it
  # is not there, the exec will fail and say so, which is more useful
  # than a symlink to a path nothing reads.
  INTERP=$(sed -n 's/.*program interpreter: \(.*\)\]/\1/p' "$ROMROOT$INIT_PATH" 2>/dev/null | head -n 1)
  if [ -n "$INTERP" ] && [ ! -e "$ROMROOT$INTERP" ]; then
    say "STAGE1: $INTERP (the interpreter $INIT_PATH asks for) is missing from the image"
  elif [ -n "$INTERP" ]; then
    say "STAGE1: $INIT_PATH asks for $INTERP, present in the image"
  fi
  # S-Boot leaves /dev/block/bootdevice -> the UFS host behind; we do not.
  # Android's first-stage mount resolves partitions through it, and a
  # stage-2 that inherits our namespace will look for it too. Recreate it
  # from ro.boot.boot_devices when it is absent - one symlink, and the
  # absence is silent otherwise.
  # The host name is needed twice - for the bootdevice link and for the
  # by-name directory below - so take it out of the branch. The cmdline
  # may carry the short form (13d60000.ufs) or the device-tree path
  # (soc@0/13d60000.ufs); the last component is the host either way.
  BOOTDEV=$(sed -n 's/.*androidboot\.boot_devices=\([^ ]*\).*/\1/p' /proc/cmdline 2>/dev/null | head -n 1)
  BOOTDEV=${BOOTDEV##*/}
  if [ ! -e /dev/block/bootdevice ]; then
    if [ -n "$BOOTDEV" ] && [ -d "/dev/block/platform/$BOOTDEV" ]; then
      mkdir -p /dev/block 2>/dev/null
      ln -sfn "platform/$BOOTDEV" /dev/block/bootdevice 2>/dev/null \
        && say "STAGE1: /dev/block/bootdevice -> platform/$BOOTDEV"
    else
      say "STAGE1: no /dev/block/bootdevice (boot_devices=${BOOTDEV:-unset})"
    fi
  fi
  # Android names its partitions through
  #   /dev/block/platform/<host>/by-name/<label>
  # and that directory is normally built by ueventd from the device
  # tree's firmware/android/fstab node. This kernel's DTS has no such
  # node, so ueventd coldboots, finds nothing to name, and every
  # physical partition stays unavailable: on the first boot that reached
  # Android, fs_mgr skipped /metadata, /cache, /efs, /sec_efs and
  # /userdata with "No such file or directory", mounted a read-only /data,
  # and bpfloader's failure rebooted the phone.
  #
  # Build the directory here instead. The labels are the GPT ones the
  # kernel already publishes as PARTNAME for each block device, so this
  # copies what the medium says rather than inventing a table, and it is
  # idempotent: a ROM that ships its own node gets the same links.
  #
  # Two roots, because the ROM's fstab uses the host path and older
  # Android uses the bootdevice one:
  #   /dev/block/platform/13d60000.ufs/by-name/<label> -> ../../<dev>
  #   /dev/block/by-name/<label>                       -> ../<dev>
  link_by_name () {
    local base="$1" up="$2" n=0 d name disk
    mkdir -p "$base" 2>/dev/null || return 1
    # Prefer the kernel's own PARTNAME: it is what ueventd would use, so
    # it is by definition the name Android expects.
    for d in /sys/class/block/sd*; do
      [ -e "$d" ] || continue
      [ -e "$d/partition" ] || continue
      name=$(cat "$d/uevent" 2>/dev/null | sed -n 's/^PARTNAME=//p' | head -n 1)
      [ -n "$name" ] || continue
      ln -sfn "$up$(basename "$d")" "$base/$name" 2>/dev/null && n=$((n + 1))
    done
    # Fall back to the GUID partition table on the medium. Entry i of the
    # table is 128 bytes at LBA 2 and describes sd<disk><i+1>; its name
    # is 72 bytes of UTF-16LE at +56, and every label on this phone is
    # ASCII, so dropping the zero bytes turns it back into text. This
    # exists because the kernel is not guaranteed to publish PARTNAME,
    # and a boot that reached Android without it had no /data at all.
    if [ "$n" -eq 0 ]; then
      for disk in /dev/sda /dev/sdb; do
        [ -b "$disk" ] || continue
        local num i nm
        num=$(dd if="$disk" bs=1 skip=$(( 512 + 80 )) count=4 2>/dev/null \
              | od -An -tu4 | tr -d ' ')
        [ -n "$num" ] || continue
        say "STAGE1: $disk has no PARTNAME; reading $num GPT entries"
        i=0
        while [ "$i" -lt "$num" ]; do
          nm=$(dd if="$disk" bs=1 skip=$(( 1024 + i * 128 + 56 )) count=72 2>/dev/null \
               | tr -d '\000' | sed 's/[[:space:]]*$//')
          if [ -n "$nm" ]; then
            ln -sfn "$up$(basename "$disk")$((i + 1))" "$base/$nm" 2>/dev/null \
              && n=$((n + 1))
            say "STAGE1:   $nm -> $(basename "$disk")$((i + 1))"
          fi
          i=$((i + 1))
        done
        break
      done
    fi
    say "STAGE1: $base: $n by-name links"
  }
  link_by_name "/dev/block/platform/$BOOTDEV/by-name" "../../"
  link_by_name /dev/block/by-name ../
  # The image is the filesystem root, so it has to become the root. That
  # is what switch_root is for, and it is what makes the absolute
  # symlinks inside the image resolve: /init -> /system/bin/init and
  # /bin -> /system/bin point at paths that only mean anything once the
  # image is /. Mounting it at /system instead - which is what this did -
  # makes both links point back into themselves, so the mount succeeds
  # and every path inside it is empty or missing. That was build 257: a
  # clean ext4 mount of the right slice, and no init to exec.
  #
  # switch_root discards the initramfs, moves $ROMROOT to /, chroots and
  # execs. From here the kernel has exactly one PID 1, and it is the
  # ROM's.
  export ANDROID_ROOT=/system
  export ANDROID_DATA=/data
  say "STAGE1: $FSTYPE on $SYS_DEV carries $INIT_PATH"
  say "STAGE1: mounts: $(mount | grep -E " $ROMROOT" | tr '\n' '|' | cut -c1-160)"
  say "STAGE1: switch_root $ROMROOT $INIT_PATH"
  echo "MARKER: STAGE1_SWITCH_ROOT" > "$OUT" 2>/dev/null
  # switch_root will not cross the root without these inside it, and
  # they must be real directories in the new root, not symlinks to the
  # initramfs we are about to discard.
  for d in dev proc sys; do
    [ -d "$ROMROOT/$d" ] || mkdir -p "$ROMROOT/$d" 2>/dev/null
  done
  # Write the log *before* crossing over. switch_root deletes the
  # initramfs, so anything not already on dqmdbg is gone, and the host
  # is left unable to distinguish a hand-over that worked from one that
  # never ran. A boot that reaches here leaves a log saying so.
  write_scratch_log "switch_root"
  sync
  # No bind mounts: with the image as /, /system/lib64 is simply the
  # image's own system/lib64, which is where the ROM keeps it.
  #
  # The shell is gone the moment this exec succeeds, so the exit is not
  # guarded with a test that could never run: switch_root either replaces
  # this process or returns non-zero having said why on stderr, which
  # goes to the console and to LOGFILE.
  exec switch_root "$ROMROOT" "$INIT_PATH" 2>>"$LOGFILE"
fi

say "STAGE1: staying in the bring-up shell - $ROM_WHY"
say "STAGE1: image root=$(ls "$ROMROOT" 2>/dev/null | tr '\n' ' ' | cut -c1-140)"
echo "MARKER: STAGE1_SHELL: $ROM_WHY" > "$OUT" 2>/dev/null

# The mount has been tried and it failed - that is why this line is
# reachable at all. Write the log now, when it holds the result, and let
# the hand-off decide whether this boot returns to the download port on
# its own. Doing this earlier, before the mount, wrote a log that could
# not explain the failure and a hand-off that could not be armed by one.
log_to_host
arm_handoff

# Arm the way back before exec can take the shell away.
#
# The hand-off used to live inside the shell loop below, which is exactly
# the shell that `exec` replaces when stage 1 succeeds. So the moment
# init started, the phone lost the only thing that could send it back to
# the download port, and a host with no console could not recover it. Arm
# it as a separate process that exec cannot reach: if the ROM's init is
# healthy it will have taken over the device before the timer expires
# (Android reboots itself, or runs for as long as the battery lasts), and
# if init dies on its feet this returns the phone.
if [ "$HANDOFF" = download ] && [ -z "$ROM_WHY" ]; then
  (
    slept=0
    while [ "$slept" -lt 150 ]; do
      sleep 5
      slept=$((slept + 5))
      # Stand down unless PID 1 is still our shell. "Still ours" is a
      # narrow match: the shell that runs this script, or busybox sh.
      # Everything else - the ROM's init, a crash, an empty cmdline -
      # means stage 1 is no longer holding the phone and the watchdog has
      # nothing to recover.
      cur=$(tr '\0' ' ' < /proc/1/cmdline 2>/dev/null)
      case "$cur" in
        */build-test-initramfs*|*/busybox\ sh*) ;;
        *) exit 0 ;;
      esac
    done
    /bin/reboot-cmd download
  ) >/dev/null 2>&1 &
  HANDOFF_WD=$!
  echo "MARKER: HANDOFF_WATCHDOG armed (pid $HANDOFF_WD, survives exec)" > "$OUT" 2>/dev/null
fi

n=0
while true; do
  n=$((n+1))
  echo "ALIVE $n" > /dev/kmsg 2>/dev/null
  # Why we are still in the shell rather than inside a ROM, on every
  # beat: it is the difference between "no ROM installed" and "a ROM is
  # installed and stage 1 cannot reach it", and the two want different
  # work.
  echo "STAGE1: shell - $ROM_WHY" > "$OUT" 2>/dev/null
  # The reason, on every beat: the console keeps the last lines only,
  # so a one-off line at boot is gone by the time anybody looks.
  echo "HANDOFF: $HANDOFF ($HANDOFF_WHY)" > "$OUT" 2>/dev/null
  # Rewrite the log every few beats. The first write happens once, just
  # after the mount; if the boot keeps running (a hand-off that could not
  # arm, say) the host still needs the latest state rather than a
  # snapshot from three minutes earlier.
  if [ $((n % 6)) -eq 0 ] && [ -n "$TARGET" ]; then
    {
      echo "REDLINE-LOG-V1"
      echo "kernel: $(uname -a)"
      echo "cmdline: $(cat /proc/cmdline)"
      echo "ROM_WHY: $ROM_WHY"
      echo "COLLECT: $COLLECT"
      echo "HANDOFF: $HANDOFF ($HANDOFF_WHY)"
      cat "$LOGFILE"
    } > /tmp/redline-out.txt 2>/dev/null
    dd if=/tmp/redline-out.txt of="$TARGET" bs=4096 seek=16 conv=notrunc 2>/dev/null
  fi
  # Every tenth beat, the details of why: the command line the kernel
  # actually got, the modes the reboot driver published, and what the
  # kernel said about them.
  # Every twentieth beat, not every tenth, and to the log ring only:
  # the USB summary above is what a photograph of the screen has to
  # show, and a status dump on the console hides the answer.
  if [ $((n % 20)) -eq 0 ]; then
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
    } > /dev/kmsg 2>/dev/null
  fi
  [ -n "$LOG" ] && sync
  # Give the kernel time to settle, then hand over. Thirty beats are
  # two and a half minutes: long enough that the whole boot is done,
  # short enough that the host is not left waiting.
  if [ "$HANDOFF" = download ] && [ "$n" -ge 30 ]; then
    echo "MARKER: HANDOFF_DOWNLOAD" > "$OUT" 2>/dev/null
    # The last thing the phone shows before it goes back to the
    # download port is the answer to the USB question. Re-print it,
    # so the console's own kernel messages have not pushed it away.
    say "--- USB summary (before the hand-off) ---"
    for u in /sys/class/udc/*; do
      [ -e "$u" ] || continue
      say "  udc $(basename "$u") state=$(cat "$u/state" 2>/dev/null)"
    done
    [ -n "$UDC_NAME" ] || say "  udc: none"
    for r in /sys/class/usb_role_switch/*; do
      [ -e "$r" ] || continue
      say "  role_switch $(basename "$r") role=$(cat "$r/role" 2>/dev/null)"
    done
    say "  typec_port: $(ls /sys/class/typec_port 2>/dev/null | tr '\n' ' ')"
    say "  functions: $(ls /sys/kernel/config/usb_gadget/*/functions 2>/dev/null | tr '\n' ' ')"
    say "  configs: $(ls /sys/kernel/config/usb_gadget/*/configs/c.1 2>/dev/null | tr '\n' ' ')"
    dmesg | grep -iE 'dwc3|udc|configfs|gadget|acm' | tail -n 8
    sync
    sleep 2
    # The helper only comes back if the reboot syscall was refused.
    # Its exit code is the clue, so capture it instead of shrugging.
    # Ask more than once: a single refusal used to strand the phone in a
    # shell whose console the host could no longer open, with no way
    # back to the download port at all.
    htry=0
    while [ "$htry" -lt 5 ]; do
      /bin/reboot-cmd download
      HRC=$?
      echo "HANDOFF: reboot-cmd returned rc=$HRC (attempt $((htry + 1)))" > "$OUT" 2>/dev/null
      if [ "$HRC" -ne 0 ]; then
        echo "MARKER: HANDOFF_FAILED rc=$HRC attempt=$((htry + 1))" > "$OUT" 2>/dev/null
        htry=$((htry + 1))
        sleep 5
        continue
      fi
      break
    done
    [ "$HRC" -ne 0 ] && echo "MARKER: HANDOFF_GAVE_UP rc=$HRC" > "$OUT" 2>/dev/null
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
