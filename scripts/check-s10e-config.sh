#!/bin/sh
# Assert the S10e (beyond0lte) kernel configuration.
#
# Single source of truth for the config gate: both the validate job and
# the build job call this, so the two can never drift apart again.
#
# Every check prints PASS or FAIL, and the FAIL path shows the offending
# lines. A bare 'grep -Fxq' under 'set -e' aborts a CI job with no
# explanation at all - that is exactly what bit us.
#
# Usage: scripts/check-s10e-config.sh <path-to-.config>

set -u

CONFIG=${1:-out/.config}

if [ ! -r "$CONFIG" ]; then
	printf 'FAIL: config not readable: %s\n' "$CONFIG" >&2
	exit 1
fi

fail=0

# The value must be exactly this line.
require() {
	if grep -Fxq -- "$1" "$CONFIG"; then
		printf 'PASS: %s\n' "$1"
	else
		printf 'FAIL: expected config line: %s\n' "$1" >&2
		printf '      actual: %s\n' \
			"$(grep -m1 -E "^$(printf '%s' "${1%%=*}" | sed 's/[.[\*^$]/\\&/g')=|^# $(printf '%s' "${1%%=*}" | sed 's/[.[\*^$]/\\&/g') is not set$" "$CONFIG" || echo '<missing>')" >&2
		fail=1
	fi
}

# The symbol must not be enabled. It may be absent from .config or
# explicitly unset - both are fine. Only '=y' is a failure.
require_not_enabled() {
	if grep -q -- "^$1=y" "$CONFIG"; then
		printf 'FAIL: %s must not be enabled\n' "$1" >&2
		grep -n -- "^$1" "$CONFIG" >&2 || true
		fail=1
	else
		printf 'PASS: %s not enabled\n' "$1"
	fi
}

require 'CONFIG_ARM64=y'
require 'CONFIG_ARCH_EXYNOS=y'
require 'CONFIG_KSU=y'
require 'CONFIG_MMC_DW_EXYNOS=y'
require 'CONFIG_PSTORE_RAM=y'
require 'CONFIG_PSTORE_CONSOLE=y'
require 'CONFIG_PSTORE_PMSG=y'
require 'CONFIG_SENSORS_ET5XX=y'
require 'CONFIG_LOCALVERSION="-beyond0lte-mainline-s10e"'

# The USB gadget: a CDC-ACM function and the configfs plumbing it is
# built with. Without these there is no console or shell over the
# cable, only the screen.
require 'CONFIG_USB_CONFIGFS=y'
require 'CONFIG_USB_CONFIGFS_ACM=y'
require 'CONFIG_USB_F_ACM=y'
require 'CONFIG_USB_U_SERIAL=y'

# The phone's own storage. Without the UFS controller there is no
# filesystem to put a root on and no place for a log that outlives
# the boot.
require 'CONFIG_SCSI_UFSHCD=y'
require 'CONFIG_SCSI_UFSHCD_PLATFORM=y'
require 'CONFIG_SCSI_UFS_EXYNOS=y'
require 'CONFIG_PHY_SAMSUNG_UFS=y'
require 'CONFIG_EXT4_FS=y'
require 'CONFIG_F2FS_FS=y'
require 'CONFIG_EFI_PARTITION=y'

require_not_enabled CONFIG_PSTORE_COMPRESS
require_not_enabled CONFIG_BRCMFMAC
require_not_enabled CONFIG_LOCALVERSION_AUTO
require_not_enabled CONFIG_BT

# The plain VGA 8x16 font is the one we want. get_default_font() scores
# every built-in font by its .pref value; VGA8x16 is 0 and TER16x32 is
# -1, so VGA8x16 wins on this screen whatever else is built in. That is
# why only VGA8x16 is asserted here: carrying both fonts is harmless,
# and forbidding TER16x32 outright would fail the build for no read-
# ability gain.
require 'CONFIG_FONT_8x16=y'

# The digest is printed unconditionally: when a check above fails, the
# log itself shows what the configuration actually looks like.
printf -- '--- config digest ---\n'
grep -E 'LOCALVERSION|PSTORE|BRCMFMAC|^CONFIG_BT=|KSU|MMC_DW_EXYNOS|ARCH_EXYNOS|ET5XX' \
	"$CONFIG" || printf '(no matching lines)\n'
printf -- '--- end digest ---\n'

# The root has to be named in both boot command lines, not one. S-Boot
# overwrites the device tree's chosen/bootargs with the boot image
# header's command line, so the header is what the kernel normally sees;
# the device tree covers the path where it is not. Shipping root= in only
# one of them leaves a boot with nothing to mount, which cannot be caught
# by booting CI's initramfs - so it is caught here instead.
root_check() {	# <label> <file>
	_r=scripts/package-boot-img.py
	[ "$2" = devicetree ] && _r=arch/arm64/boot/dts/exynos/exynos9820-beyond0lte.dts
	_miss=
	grep -q -- 'root=/dev/sda25' "$_r" || _miss="root=/dev/sda25"
	grep -q -- 'rootwait' "$_r" || _miss="$_miss rootwait"
	grep -q -- 'init=/init' "$_r" || _miss="$_miss init=/init"
	if [ -z "$_miss" ]; then
		printf 'PASS: %s names root=/dev/sda25 rootwait init=/init\n' "$1"
	else
		printf 'FAIL: %s is missing %s in %s\n' "$1" "$_miss" "$_r" >&2
		fail=1
	fi
}
root_check 'boot image header cmdline' bootimg
root_check 'device tree bootargs' devicetree

# The container named in root= is not a filesystem: /system is a
# dm-linear slice of it, recorded only in the LP metadata that stage 1
# parses. If that parser is ever dropped or broken, the boot fails at the
# mount with nothing on screen, so assert the pieces are present.
lp_check() {
	_r=scripts/build-test-initramfs.sh
	_miss=
	grep -q -- '1095520304' "$_r" || _miss="LP_A magic 0x414c5030"
	grep -q -- 'Opt_sb\|sb=' "$_r" || _miss="$_miss ext4 sb= offset"
	[ -s "$_r" ] || _miss="$_miss missing file"
	if [ -z "$_miss" ]; then
		printf 'PASS: stage 1 parses the super metadata for system\n'
	else
		printf 'FAIL: %s does not carry %s\n' "$_r" "$_miss" >&2
		fail=1
	fi
}
lp_check

if [ "$fail" -ne 0 ]; then
	printf 'CONFIG ASSERTIONS FAILED\n' >&2
	exit 1
fi
printf 'ALL CONFIG ASSERTIONS PASSED\n'
