# Bring-up and first test

Procedure notes for the first successful build. Keep the device untouched until
boot and recovery have been validated separately — this is a read-only checklist,
not a flashing plan.

## Sensor-hub firmware

The BCM4775 hub boots from ROM and needs its RAM patch on every power-up. The
driver loads exactly `brcm/bcm4775-shub.patch`, so the file name must match:

```sh
cp bcm4775-shub.patch /lib/firmware/brcm/bcm4775-shub.patch
```

(For a rooted shell this is done with `adb shell su -c 'cp …'`; the exact
transfer method depends on the test setup.)

If the file is missing, the driver retries loading and the hub stays idle.
Sensors (accelerometer, light, proximity, barometer, grip) come up once the
file is present. A missing patch does not by itself block boot.

## Test initramfs

`redline-test-initramfs.cpio.gz` is a minimal busybox rootfs containing
the kernel modules and the sensor-hub firmware already installed at
`/lib/firmware/brcm/bcm4775-shub.patch` (no manual copy needed for this
test path). Modules ship as built (`.ko.zst` on this config); the kernel
decompresses them on load. Its `/init` prints the banner, config,
modules, devicetree, firmware, IIO, and dmesg checks below, then
loops forever with the console left as-is (hold Power to exit). It
mounts pstore and dumps the previous boot's records first, so boot
the test image twice: the second boot prints the first boot's
console tail.

CI also assembles `boot.img`: a uniLoader payload (Image + device DTB +
this test ramdisk embedded as blobs, beyond0lte board support in
`patches/0003-uniloader-beyond0lte.patch`) packed with the S10e header
parameters measured from the phone (v1 layout, 2048-byte pages, kernel
`0x10008000`, ramdisk `0x11000000`, tags `0x10000100`). That assembly
was flashed once on 2026-12-08 (V2 test initramfs, CI build #52) and
froze before `/init` — see "V2 test-boot freeze" below. That stock
rollback was validated and used to restore the phone. Flash nothing
else until a verified stock rollback image is in hand; see the
release notes.

## V2 test-boot freeze (2026-12-08)

CI build #52 (V2 test initramfs) froze on the simple-framebuffer
console right after these lines, with no `MARKER: INIT_START`:

- `brcmfmac ... brcmf_pcie_setup: Dongle setup failed`
- `ieee80211 phy0: brcmf_fw_crashed: Firmware has halted or crashed`

Facts, not theory: the test initramfs ships no `brcmfmac4375-pcie`
firmware (stock `/vendor/firmware` has `bcmdhd_sta.bin_b1`,
`nvram.txt_CS01_semco_b1`, `bcmdhd_clm.blob` under different names),
so the built-in driver's `request_firmware_direct()` fails at once
and takes the `fw_crashed` -> coredump -> `bus_reset` work path;
that work is never cancelled before the driver is released. Also,
the DECON handover driver removed the simpledrm aperture before
validating the bootloader handover, so a failed DECON probe leaves
no console at all. Which of the two froze the screen is not proven —
a photo cannot distinguish a dead kernel from a dead console — so
both paths are removed from the test boot:

- `CONFIG_BRCMFMAC` is off in the test kernel until WiFi firmware
  packaging exists (see `configs/beyond0lte-kaze.fragment`).
- `patches/0004-decon-validate-before-aperture.patch` validates the
  DECON handover and finishes every fallible probe step before
  removing the simpledrm aperture, and raises the boot loglevel to
  8 so probe messages stay visible.
- `/init` mounts pstore (V2 never mounted it, so its pstore dump
  printed nothing) and syncs before looping.
- `/init` also captures logs to a microSD card when one is present
  (exFAT or FAT32): full boot `dmesg`, the pstore dump, and a live
  `/proc/kmsg` stream appended to `redline-boot.log`, synced every
  5 s. The file survives watchdog resets and rollback, so the boot
  log can be read offline instead of photographed off the console.
- The pinned DT had no microSD host node at all (dwmmc driver
  built-in but no node, so no card ever enumerated — V4's capture
  never stood a chance). `patches/0005-dwmmc2-microSD-node.patch`
  adds the `dwmmc2@13d00000` host modeled on the stock 4.14 node
  harvested from a running phone, plus the SD2 pinctrl groups;
  `/init` waits up to 10 s for the card to appear.
- Failure pause: `patches/0006-pause-on-failure-bootargs.patch`
  returns console loglevel to 4 (short readable tail; ring buffer
  and SD capture still record everything), adds `pause_on_oops=1`
  so the screen freezes at the first oops for a photo, and
  `s3c2410_wdt.tmr_atboot=1` so the cluster watchdog starts at
  probe and the core pets it (`HANDLE_BOOT_ENABLED`) instead of
  S-Boot's short timer resetting the SoC mid-debugging. `/init`
  also pets `/dev/watchdog` every 5 s when present.

The `samsung-pinctrl ... invalid alias id 7` (probe `-2`) and the
PCIe port-service `-22` errors in the same photo are not the freeze:
pinctrl controller 7 (VTS) is deliberately absent from the driver
and nothing on this board references its pins. The V2 boot left no
usable log behind: two later boots overwrote the ramoops/pstore
records (a long-press power cut also loses DRAM).

## V5 test result (CI #75, flashed 2026-12-09)

V5 booted past the V2 freeze point again (no brcmfmac crash, DECON
console alive) and then reset like V3/V4. No `redline-boot.log`
appeared on the microSD: the dwmmc2 host probed and died instantly —

    dwmmc_exynos 13d00000.dwmmc2: error -EBUSY: can't request region
    for resource [mem 0x13d00000-0x13efffff]

The stock 2 MiB reg window harvested for 0005 overlaps the UFS
(0x13d50000+) and PCIe (0x13ed0000+) register blocks inside the same
FSYS1 window; UFS claims its regs first, so mainline's
`devm_ioremap_resource` EBUSYs. Stock 4.14 tolerates the overlap
(plain ioremap, no region request). The console head survived in
the ramoops DRAM region and was read back from Lineage recovery's
pstore (`pmsg-ramoops-0`, 1234 B, ends at the dwmmc failure) — the
first on-device log of a test boot recovered without a photo.

Fix in V6: patch 0007 shrinks dwmmc2 reg to 0x10000 (the DW_MSHC
register block needs <4 KiB; UFS starts at +0x50000). The verifier
gained a sibling-reg-overlap check that flags exactly this (V5 DTB
fails it, V3/V4 pass; syscon/system-controller/sram window
providers excluded by design).

## V6 test result (CI #78, flashed 2026-12-09)

Still resets in a loop and still no `redline-boot.log`, so /init's SD
path never ran. The flashed image was byte-verified on-device
(SHA256 of the boot partition matches #78). The fresh pstore record
is shorter than V5's (1015 B vs 1234 B) and ends at the exynos-usi
probe failure (0.495802 s) — in V5 the dwmmc2 -EBUSY came immediately
after that line (0.709994 s), so V6 dies inside the dwmmc2 probe
itself (no more -EBUSY; the probe hangs before printing). With
loglevel=4 the record carries no info-level breadcrumbs.

V7 is a pure bisect, not a fix: patch 0008 disables dwmmc2 and
restores loglevel=8. If the boot then reaches /init and stays up
(/init pets the watchdog), the hang is in dwmmc2 probe (clock-tree
suspects: biu's parent is dout_fsys1_bus, and the SDCLKIN gate
between the DOUT divider and the IP is never opened by mainline
dw_mmc). If it still resets at the same point, the culprit is the
next driver after dwmmc and the loglevel=8 pstore record will name it.

## V7 test result (CI #81, flashed 2026-12-09)

Still reboot-loops, but the on-screen log gets much further than
V3–V6 — with dwmmc2 disabled the boot passes the point where V6
died inside dwmmc2 probe. So the reset is NOT (only) dwmmc2:
something after it in initcall order hangs or oopses. The recovery
pstore record this time is `dmesg-ramoops-0.enc.z` (5,283 B)
instead of a readable pmsg: the loglevel=8 boot crashed/oopsed,
ramoops wrote a compressed dmesg dump (CONFIG_PSTORE_COMPRESS=y),
and the recovery kernel presents it raw as .enc.z — no
deflate/lz4/zstd stream in it decodes locally, so the culprit is
not yet named. Small loglevel=4 records (V5/V6) stayed readable
as pmsg.

V8 keeps the bisect (dwmmc2 still disabled, loglevel=8) and fixes
the channel: CONFIG_PSTORE_COMPRESS=n so crash records are stored
plain, plus initcall_debug so the console record ends at the last
initcall entered. pause_on_oops stays — a frozen oops screen is
worth photographing before the watchdog resets the SoC.

## V8 test result (CI #84, flashed 2026-12-09)

Still loops; screen log much longer (initcall_debug). Byte-verified
#84 on-device. Recovery pstore: V7's .enc.z untouched, plus a new
plain pmsg-ramoops-0 (1,730 B) — but its content is the recovery
kernel's own adbd pmsg spam, not our console: the verbose
initcall_debug console record was evicted/overwritten in the small
ramoops ring before readout. Verbose logs lose; quiet logs survive
(V5/V6 loglevel=4 records read back fine).

V9 goes quiet again (loglevel=4, initcall_debug off) with channel
fixes stacked: PSTORE_COMPRESS=n (from V8) and pr_err level
breadcrumbs in do_initcall_level (patch 0010, ICDBG lines) so the
small surviving record shows which initcall level death occurs in,
plus the warn/error tail. pause_on_oops freeze: photograph the
screen if it stops.

## V9 test result (CI #87, flashed 2026-12-09)

Byte-verified on-device (#87). The quiet record survived intact
(1,755 B plain pmsg) and ICDBG proves every initcall level
completes: device done at 0.840709 s (exynos-usi -22 was the last
warn before it), late done at 0.934049 s (madera spi0.0 -517
deferred probes in between). No panic/oops lines — death is after
do_initcalls: either a silent hang in wait_for_initramfs /
async_synchronize_full (hung async probe), or /init ran invisibly
at loglevel=4 and the armed cluster watchdog reset the SoC because
the petter never opened /dev/watchdog (single-shot check at /init
start; a deferred wdt probe would miss it forever).

V10 pins the step with ICDBG2 pr_err breadcrumbs after
do_basic_setup, wait_for_initramfs, async_synchronize_full,
mark_readonly and before run_init_process (patch 0011), makes /init
log INIT_START and watchdog state to /dev/kmsg (lands in pstore),
and makes the watchdog petter wait for the node to appear and keep
retrying. dwmmc2 stays disabled.

## V10 test result (CI #94, flashed 2026-12-09)

Byte-verified on-device (#94). ICDBG2 completes the whole
post-initcall chain: after do_basic_setup / wait_for_initramfs /
async_synchronize_full (1.259929 s) / mark_readonly, then "about to
run ramdisk init" (1.260816 s) — and nothing after: no "Failed to
execute" pr_err, no fallback pr_errs, no panic lines in the
console record. Exec of /init either succeeded silently or hung
inside execve. A fresh compressed dmesg dump (5,271 B .enc.z) was
written this time, i.e. something crashed after exec; cribdrag
against the V7 dump found no usable keystream reuse (16-byte common
prefix only). Only three modules ship (dm-crypt, ttynull,
efivarfs), so the insmod loop is a weak suspect. /init kmsg writes
are absent too — either sh never ran them or /dev/kmsg writes fail
(no CONFIG_DEVKMSG symbol in the 7.2 config at all).

V11 stops the watchdog from resetting the evidence:
s3c2410_wdt.tmr_atboot=0 (patch 0012; probe stops the hardware,
and /init no longer opens /dev/watchdog, which would restart it).
/init also drops the insmod loop (diag bisect), shortens the SD
poll, and prints ALIVE n every 5 s on the console. With no watchdog
reset, the boot either reaches the ALIVE loop and stays up, or
freezes on screen for a photo and in pstore.

## V11 test result (CI #97, flashed 2026-12-09)

Byte-verified on-device (#97). Still resets — so the resetter is
not the (stopped) cluster watchdog, unless its probe never binds
and S-Boot's armed timer runs on regardless; a PMIC watchdog is
the other candidate. Record again ends at "about to run ramdisk
init" with a fresh .enc.z crash dump and no ALIVE/INIT_START kmsg
lines. Busybox in the initramfs is ELF64 AArch64 (e_machine 183,
verified locally), so exec arch is fine. No "Failed to execute"
pr_err, console record frozen at the exec line, crash dump
written: the consistent shape is an oops under console_lock on
PID1's first tty0 write — fbcon into DECON atomic commit. Panic
hangs (PANIC_TIMEOUT=0) until a watchdog resets the SoC.

V12 disables CONFIG_DRM_EXYNOS9820_DECON_KMS (console = simplefb
only). If the boot then reaches the ALIVE loop, DECON/fbcon is the
culprit and display bring-up becomes a DECON debug task; if it
still dies at exec, the next suspect is binfmt_script/exec itself.

## S-Boot/uniLoader simulator upgrade (2026-12-09)

`scripts/verify-boot-img.pl` was rewritten from "does the image look
the way the packager wrote it" into an actual S-Boot/uniLoader boot
simulation. New FAIL-level checks (all validated against the archived
V6–V11 images):

- **uniLoader PIC entry header**: branch-over-header opcode, relocation
  target page == TEXT_BASE 0x89000000, self-copy length == kernel_size,
  and the `samsung-beyond0lte` board tag in the payload.
- **Kernel Image**: `ARM\x64` magic at +0x38, text_offset 0, sane
  image_size, and the `Linux version 7.2.0-redline` banner inside the blob.
- **DTB structural correctness** (per Devicetree Spec §2.3.5, cells are
  not inherited from grandparents): every `reg` must be a multiple of
  its parent `#address-cells + #size-cells`; every empty `ranges;` must
  have matching parent/child `#address-cells`; every *enabled*
  `samsung,exynos850-usi` node must carry `samsung,mode` (missing mode
  is exactly the `exynos-usi -22` probe failure seen on device).
- **Full uniLoader memory-map simulation**: TEXT_BASE / RAMDISK_ENTRY
  0x84000000 / PAYLOAD_ENTRY 0x90000000 / framebuffer 0xca000000 spans
  are checked against DT `/memory` and every `no-map`
  `/reserved-memory` node, and pairwise against each other (no
  overlaps, none outside RAM).
- **initramfs exec readiness**: `/init` executable + clean `#!/bin/sh`
  shebang + LF-only, `/bin/sh` present, `/bin/busybox` executable
  static ELF64 AArch64 with no PT_INTERP, valid CPIO `TRAILER!!!`.

Running it over the V11 image exposed real defects in the ET523 DT
fragment that every previous build carried:

- `patches/0001` placed `usi@104500c0` at the DT root, outside
  `/soc@0` (ac=2): its 2-cell `reg` is invalid there, its empty
  `ranges;` mismatches, and the exynos-usi driver probed it and failed
  -EINVAL/-22 (the `exynos-usi` error in every boot record). The node
  was missing `samsung,mode` entirely, so the driver would have failed
  even in place. Fixed: node moved under `&soc` with
  `samsung,mode = <USI_MODE_SPI>`.
- The simulator also corrected two wrong assumptions: the +0x38
  `ARM\x64` magic lives in the *kernel Image*, not the uniLoader blob,
  and sibling reg-overlap detection now groups by parent bus so a
  wider cross-parent window can no longer mask a sibling overlap.

The fixed patch is verified by the simulator only after the next CI
build packages a new boot.img; expect the current V6–V11 archived
images to FAIL the four new DTB checks (that is the simulator working,
not a simulator bug).

## V13 test result (CI #102, flashed 2026-12-09)

First fully readable crash record of the entire series — the recovery
`pmsg-ramoops-0` (4,208 B plain text) captured the whole boot. CI #102
passed the upgraded simulator (0 FAIL) and flashed; the phone froze on
the uniLoader screen with no kernel text.

The record shows the kernel booting normally through the initcall
levels (ICDBG enter/done through `device enter`), then at 0.469 s:

```
Internal error: synchronous external abort: 0000000096000410 [#1] SMP
pc : exynos_usi_configure+0x11c/0x204 (P)   [exynos_usi_enable inlined]
Code: ... 91001108 (b9400108)               <- ldr w8, [x22]  (USI regs)
Call trace: exynos_usi_probe <- platform_probe ... <- do_basic_setup
Kernel panic - not syncing: Attempted to kill init! exitcode=0x0000000b
```

Root cause: the ET523 USI00 node fix worked structurally (the node is
valid, under `/soc`, with `samsung,mode`), and the driver probes it
last among USI nodes. All five pre-existing USI nodes probe cleanly,
then `exynos_usi_probe` on the new node: `clk_bulk_prepare_enable()`
of `pclk/ipclk` returns success, the first `readl(USI_CON)` at
`0x104500c4` takes a synchronous external abort. The gate write lands
but the block still reads dead. In the same boot `cmu_peric0` init
printed `could not enable bus clock bus; err = -2` (0.052 s), so the
gate chain feeding `gout_peric0_usi00_usi_*` is suspect. The five
stock USI nodes survive because S-Boot leaves their blocks ungated;
USI00 (unused by S-Boot) never got powered.

Stock-DT ground truth (harvested base DTB and the applied DTBO,
parsed offline): the stock 4.14 DT has **no USI wrapper at
0x104500c0** — three sibling protocol nodes (`hsi2c@10450000`,
`spi@10450000`, `uart@10450000`, each `reg <0x10450000 0x100>`, all
`disabled` in the base DTB, enabled via DTBO) driven by vendor
USI-v2-aware drivers with their own clock IDs
(`gate_spi_clkipclk_spi` etc.) and `samsung,usi-*-v2` properties
inside the drivers. The mainline `usi@104500c0` wrapper was
pattern-copied from exynosautov9; structurally plausible, empirically
not how this board's block is brought up.

Decision: **isolate the bisect**. `patches/0013` disables the ET523
`usi00_usi` node (keeping the structural fixes — under `&soc`,
`samsung,mode` — so re-enabling is a one-line change). The next flash
is the clean V12 bisect test: DECON KMS off, no fingerprint node. If
it reaches the ALIVE loop, DECON/fbcon is confirmed as the exec-crash
culprit and display bring-up becomes its own task; if it dies at exec
again, DECON is innocent and the next suspect is binfmt/exec. The
ET523/USI00 clock puzzle gets root-caused against the stock kernel
separately (fingerprint is a later bring-up task).

Crash record archived at `device-data/pstore-20261209-v13/`
(pmsg sha256 `22c1cce6…`).

## First test (read-only, over ADB)

After a green CircleCI run, verify on the phone:

1. **Kernel banner:** `uname -a` / `/proc/version` should read
   `Linux version 7.2.0-redline #<n> SMP ... (redline@beyond0lte) ...`.
2. **Config:** expect `CONFIG_KSU=y`, `CONFIG_KPM=y`, `CONFIG_SENSORS_ET5XX=y`,
   and `CONFIG_IIO_BCM4775_SHUB=y` in the running config. Expect
   `CONFIG_DEFAULT_HUNG_TASK_TIMEOUT=60` and `CONFIG_BRCMFMAC` off (see
   "V2 test-boot freeze" above).
3. **Egis:** expect the `etspi@0` node under the SPI1 controller
   (`/sys/firmware/devicetree/base/soc@0/usi@104500c0/spi@10450000/etspi@0`)
   and the driver in `lsmod`/dmesg. Note: this is the side-mounted ET523,
   not ultrasonic.
4. **Sensor hub:** with the firmware file installed, expect the hub to probe
   and IIO devices to appear; without it, expect a clean idle state, not a
   boot failure.
5. **Identity:** `cat /proc/sys/kernel/hostname` should read `redline`.

## Whole-device probe (if a test boot gets that far)

Expected hardware from the device harvest — device/driver names to look
for. Absence is a finding to record, not a boot failure:

- **Display:** DECON/Panfrost; connector under `/sys/class/drm` on
  mainline (the vendor kernel has no DRM class at all)
- **Touchscreen:** `sec_ts` (I2C 4-0048), input name `sec_touchscreen`;
  grip/proximity via SX9330 (`grip_sensor` input)
- **Audio:** `cs35l40` ×2 (I2C 10-0040/41), madera sound card
- **WiFi/BT:** BCM4375 (`wlan0`); BT firmware `bcm4375*.hcd` on stock
- **Camera:** S5K3P9 / S5K2L4 / S5K3J1 sensors, AK737X AF actuators,
  STM32 OIS MCU (I2C fleet from the probe inventory)
- **NFC:** `sec-nfc` (I2C 6-0027)
- **Power:** max77705 charger + fuel gauge, mfc-charger, wireless under
  `/sys/class/power_supply`
- **Storage:** UFS `KLUDG4U1EA-B0C1` (`/sys/block/sda/device/model`)
- **Sensors:** the vendor kernel exposes 35 IIO devices; the 7.2 hub
  should reproduce the core set (accel/gyro/mag/light/proximity/barometer)

Record the results against the CI `BUILD-INFO.txt` for that build
(build number, kernel/KazeSU commits) so each test maps to one artifact set.

## V14 (build #105, rev b2f2618) — kernel booted; reboot loop root-caused

Flashed and looped. For the first time the full post-exec pstore record was
recovered (pmsg-ramoops-0, 1,819 B): all initcall levels completed clean,
`ICDBG2 about to run ramdisk init` at 1.210435 s, then silence. No panic, no
abort, no oops anywhere in the record.

Two config facts explain the silence, and neither is a kernel fault:

1. **`console=tty0` in our DTB bootargs + `CONFIG_VT=y`** — /init's stdout
   (fd 1, inherited /dev/console from devtmpfs) writes into the VT console,
   which has no framebuffer behind it (DECON off). Those writes never reach
   printk, so the pstore console ring shows nothing. `console_on_root_fs`
   opened /dev/console successfully (devtmpfs automount), which is why the
   "unable to open an initial console" warning is also absent.
2. **`/init` echoed to `/dev/kmsg` only for a few early lines**, and those
   were filtered: DTB bootargs say `loglevel=4`, so level-6 info records
   (devkmsg writes) do not reach the console ring.

So the boot reached /init and everything after is invisible, not absent.

**The reboot loop itself: the multistage cluster watchdog.** Stock dmesg
(probed from the running phone) shows the real design: S-Boot arms
`s3c2410-wdt watchdog_cl2` (0x10060000) as a multistage watchdog
(`use_multistage_wdt`, stock DT `timeout-sec = 30`), and userspace
`watchdogd` takes over at 5.03 s and pets it forever. Our initramfs has no
watchdogd; V11 removed the petter because `s3c2410_wdt.tmr_atboot=0` was
expected to disarm bootloader-armed timers. The mainline driver *does* call
`s3c2410wdt_stop()` on probe with `tmr_atboot=0`, and no probe error appears
in the record — but the stop evidently does not disarm the multistage
configuration S-Boot left behind (stock's vendor driver has a dedicated
multistage stop/start path). Result: cl2 counts down unattended and resets
the SoC ~30 s into every boot, in a loop.

Stock-side mining that confirmed the model:
- `dwmmc2@13d00000` (stock base DT): clocks `ciu`+`ciu_gate` (phandle 0x2,
  ids 0x137/0x128), 2 MiB reg window, vendor tuning (`SSC set enable`,
  sample_good bitmaps). For future SD bring-up; node stays disabled.
- Stock panel: `s6e3fa7_beyond0` (dtbo fragment@lcd + fragment@88
  panel-lookup), for the post-boot display task.
- Stock watchdogs: cl0 10050000 `samsung,exynos9-v1-wdt`, cl2 10060000
  `exynos9-v2-wdt` with `use_multistage_wdt`; both `timeout-sec = 30`.

## V15 (build pending) — pet the watchdog, make /init visible

Initramfs-only change, no kernel/DTB delta:
- /init's very first lines echo `ICDBG3: INIT ENTERED` to /dev/kmsg and
  raise `printk` to 7, then pet `/dev/watchdog0/1` immediately (devtmpfs
  automount already populated /dev — before anything slow like mdev), with
  a background 2 s petting loop.
- `exec 1>/dev/kmsg 2>/dev/kmsg` routes all further /init output through
  printk into the pstore console ring.
Expected outcomes: loop stops → watchdog was the only blocker and the
kernel+initramfs are good; loop continues → petting failed and the WDLOG
lines tell us which devices were missing.
