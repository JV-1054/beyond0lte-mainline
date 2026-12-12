<div align="center">
  <img src="assets/icon.svg" width="96" height="96" alt="Redline 7.2 for the Galaxy S10e">
</div>

<h1 align="center">Redline 7.2 — Galaxy S10e</h1>

<p align="center">
  Linux 7.2-rc2 for the Samsung Galaxy S10e.<br>
  One tree: kernel, device tree, configuration, boot image.
</p>

> [!IMPORTANT]
> **Bring-up kernel. It boots, and it stays up, on the handset — but it is
> not a phone yet.** There is no userspace: the device runs a BusyBox
> initramfs that pets the watchdogs and counts. No Android, no touch, no
> radio. What is proven is the kernel itself: the bootloader hands over,
> the console comes up, the memory map is right, the watchdog is fed.
> Read [Status](#status) first, and keep the known-good boot image within
> reach for the rollback.

## Status

| Area | State |
| --- | --- |
| CI pipeline | Runs config, QEMU boot, kernel build and package assembly. The cheap gate is meant to skip the build for prose; it decides, but whether it *skips* is not yet proven — the answer has never crossed a job boundary successfully until now |
| Kernel tree | Verified at build time — release string, configuration assertions, DTB markers |
| Bring-up `/init` | Verified on a real aarch64 kernel under QEMU, reaching the `ALIVE` heartbeat |
| Device boot | The kernel runs on the handset; the boot image is flashed, the boot partition is restorable from `adb`, and the phone comes back |
| Hand-off | Works, but the flag was never consumed on this SoC until now (see below) |
| **Booting a ROM** | **Not yet** — `/system` is now located from the `super` partition's own metadata and mounted at its real offset; whether `/system/bin/init` runs from there is the open question; see [`docs/bringup.md` §8](docs/bringup.md) |
| Rollback image | The handset's own boot image, hash-pinned and checked against the device |
| Flashable package | `redline-flash.tar` — one member, `boot.img`, published by CI with `SHA256SUMS` |

A green pipeline proves the sources, the device tree, the configuration and
the packaging agree with each other. It says nothing about the hardware.
The hardware has now been asked separately, and answered.

## Proven on the handset

| Claim | How it was checked |
| --- | --- |
| The bootloader hands over to this kernel | The flashed image boots and the phone leaves the USB bus; `ICDBG3: INIT ENTERED` has been read off the screen console |
| The memory map and the console are right | `uname -a`, `/proc/cmdline`, `Freeing unused kernel memory: 1664K`, `No soundcards found.` |
| The watchdog stays fed | `WDLOG: petting /dev/watchdog0`, `WDLOG: petting loop running`, `PET n` every two seconds |
| The boot image can be put back | `adb pull` of `boot`, `dd` back from a rooted Android or recovery, hash checked round trip |
| The flash itself is repeatable | `scripts/odin-auto.ps1` drives the real Odin window and reads its verdict: `All threads completed. (succeed 1 / failed 0)` |
| **The log hand-off actually fires** | **Fires.** The hand-off completed on the flashed image and the marker stream is live over USB (`VID_04E8&PID_6860`, `REDLINE 7.2`). Reading it back out of `sda22` is still unproven — the old scan missed that partition, and the fix has not been re-read |

The interesting one is the hand-off, and it has two halves. The reboot was
refused with `-EINVAL` for a long time, because the helper passed
`LINUX_REBOOT_MAGIC1` where the kernel wanted `LINUX_REBOOT_MAGIC2` —
`672274793`, not `0xfee1dead`. The console never said so, because the
helper swallowed the return value. That is fixed. The second half is why
it fired when nobody asked: the scratch partition was looked for at
`mmcblk*p22` and this SoC's UFS host enumerates as `sd*`, so the init
could not write the log or read the flag — and the flag was cleared only
on the hand-off path, so a boot that died earlier left it armed and the
next boot went to the download port by itself. Both are fixed, and the
phone has since been restored from `adb` with the pinned image.

What that leaves is not a kernel problem: see
[`docs/bringup.md` §8](docs/bringup.md). The init now has a stage 1: it
finds `/system/bin/init` on a ROM's `system`, mounts the read-only
partitions around it and `exec`s it, or stays in the shell and says why
on every heartbeat.

Stage 1 could not have been reached at all until recently: the kernel was
never told where a root was. S-Boot builds the command line from the boot
image header, uniLoader does not fill that header in, and neither the
header nor the device tree named a `root=`, so nothing was mounted and the
kernel never ran the initramfs's `/init`. Both now say
`root=/dev/sda25 rootwait init=/init`, the first two asserted on both by
the config gate. That is the change the next flash tests, and whether it
hands over is still unproven.

One thing that flash is expected to expose rather than prove: `init`
takes its properties from `/system/etc/prop.default`, and this ROM ships
no such file anywhere, so `ro.boot.*` has nothing to seed it. If stage 1
execs the ROM's `init` and Android then fails to find its own root, that
is the gap — not the hand-over, which by then has already worked.

## Overview

This repository is the kernel tree: upstream Linux 7.2-rc2 plus the Exynos
9820 bring-up work of
[`Redminote11tech/exynos9820-mainline-android`](https://github.com/Redminote11tech/exynos9820-mainline-android),
used as it stands. The S10e gets its own device tree, its own configuration
fragment and its own boot image; none of the S10+ bring-up was rewritten for
it.

Kernel source, device tree, configuration and CI live in one tree, so they
cannot drift apart: every push rebuilds and re-verifies all of them.

## Kernel

| | |
| --- | --- |
| Device | Galaxy S10e (`SM-G970F`, `beyond0lte`) |
| SoC | Exynos 9820, arm64 |
| Release | `7.2.0-rc2-beyond0lte-mainline-s10e` |
| Base config | `exynos9820-beyond2lte-android_defconfig` + `arch/arm64/configs/beyond0lte-android.fragment` |
| Toolchain | Clang/LLVM 18 on Ubuntu 24.04 |
| Device tree | `arch/arm64/boot/dts/exynos/exynos9820-beyond0lte.dts` |

The build fails loudly if the release string, the build identity or any
asserted configuration option moves.

## Device facts

Read off the handset — handover device tree, vendor kernel log, boot memory
map — not guessed. The sources are in [`device-data/`](device-data/), and the
first attempt's failure modes are in
[`docs/history/`](docs/history/).

| Fact | Value |
| --- | --- |
| DRAM | 6 GB in **five** banks: `0x80000000+0x3ab00000`, `0xc0000000+0x20000000`, `0xe1900000+0x1e700000`, `0x880000000+2 GB`, `0x900000000+2 GB` |
| High banks | At `0x880000000`, **not** `0x100000000` — a phantom bank there is an instant boot failure |
| Panel | 2280x1080 (`s6e3ha9`); the vendor kernel reports `xres 1080 yres 2280` |
| Framebuffer | `0xca000000`, carveout and DECON IOMMU mapping sized for the S10e panel |
| Carveouts | EL2 early memory `0x97e000000`, camera ION heaps `0x98200000` / `0x99000000`, firmware rdx bootdev `0x880000000+0xad00000` |
| Ramoops | `0xeb308000`, three 16 KiB rings, compression off — a panic survives to the next boot |
| Watchdog | S-Boot arms the cluster watchdog; `s3c2410_wdt.tmr_atboot=0` lets the mainline driver stop it, and the test initramfs pets it afterwards |
| USB-C | max77705 USB-C/PD part: PMIC at `0x66`, charger at `0x69` with the OTG VBUS regulator, Type-C function at `0x25`; the DWC3 controller is at `0x10c00000` with the combo PHY at `0x10b00000` |
| Boot modes | The device tree carries the bootloader's reboot-mode node at `0x080c` of the PMU system controller: `mode-download`, `mode-charging`, `mode-recovery`, `mode-bootloader` |

## Components

| Component | Configuration | Notes |
| --- | --- | --- |
| Root — KernelSU | `CONFIG_KSU=y` | In-tree KernelSU Next, enabled in the S10e fragment |
| Sensor hub — BCM4775 | `CONFIG_IIO_BCM4775_SHUB=y` | RAM patch firmware pulled at build time from a pinned LineageOS commit and shipped in the test initramfs |
| Crash capture | `CONFIG_PSTORE_RAM=y`, `CONFIG_PSTORE_CONSOLE=y`, `CONFIG_PSTORE_PMSG=y` | Compression off, so the rings stay readable on the device |
| Storage | `CONFIG_MMC_DW_EXYNOS=y` | Driver present; the S10e device tree has no microSD host node, so no card is enumerated |
| Console | `console=tty0`, `loglevel=7` | Every `/init` line lands in a capture buffer |
| USB device | `CONFIG_USB_DWC3_EXYNOS=y`, `CONFIG_USB_CONFIGFS=y`, `CONFIG_USB_CONFIGFS_ACM=y` | The test initramfs binds a CDC-ACM gadget: one port carries the kernel log as text, the other a root shell |
| Wi-Fi / Bluetooth | Disabled in the boot fragment | No firmware ships in the test build; re-enabled once firmware is packaged |
| Display | DECON handover, framebuffer sized for the S10e panel | Left off for the first bring-up boot — picture comes after the kernel runs |
| Bootloader payload | uniLoader `b562da46f625979f91ef2cd30242d90721d0d185` | `beyond0lte` board support patched in; assembled by `scripts/package-boot-img.py` |

## Pipeline

Every push runs the gates below. The last one costs half an hour of 4-vCPU
box time, so a cheap job decides first whether this commit can have changed
anything it is built from.

0. **`plan-build`** — `scripts/needs-kernel-build.sh` diffs the commit
   against its parent and answers one question: does this change touch
   anything the kernel or the boot image is made of? Prose, card renders
   and `docs/` do not, so those pushes end here in about twenty seconds.
   It fails open — no usable base, a failed diff, an unrecognised path all
   mean *build* — and it names the file that made it answer yes. The answer
   is written to `params.json` and handed straight to the continuation as
   `pipeline.parameters.run-kernel-build`, in the same job. That is the
   documented shape: `parameters` accepts a path to a JSON file.

   Two earlier versions of this hand-over did not work, and both failed
   *quietly*, which is why they are recorded here. The answer was first
   posted as a GitHub check run and read back by a second job — which
   needs a `GITHUB_TOKEN` this project does not have, so nothing was
   posted and the reader fell through to "build" on every commit. Then it
   was carried in a workspace between the two jobs, where it has no reason
   to cross anything at all. One job needs neither a credential nor a
   workspace, so there is no longer a boundary for the answer to fail to
   cross. If this ever stops skipping, check that `plan-build` reached
   `continuation/continue` before suspecting the classifier.

1. **`validate`** — merge the base config with the S10e fragment and assert
   every required option, each check printing PASS/FAIL and any offender
   printing the offending line; structurally check the device tree; compile
   the DTBs.
2. **`test-initramfs-qemu`** — build the test initramfs and boot it on a
   real aarch64 kernel under QEMU: it must mount `/dev`, pet the watchdogs,
   print its markers, reach the `ALIVE` heartbeat, and reach a stage-1
   decision that names why it stayed in the shell.
3. **`build-beyond0lte`** — build kernel, modules, DTB and initramfs; pack
   the uniLoader payload into `boot.img`; re-parse that image with
   `scripts/verify-boot-img.pl` and cross-check every embedded blob against
   the artifact it came from — before Odin ever sees it.

The gates are described in `.circleci/continue-config.yml`; the decision is
`config.yml`, a `setup: true` config, because CircleCI resolves a workflow's
`when` at config compilation time and a condition cannot read an environment
variable, so a job cannot pass its answer to the next one any other way.
That needs the project setting *Advanced → Enable dynamic config using setup
workflows*.

The build job publishes its outputs: `Image`, the DTB, the initramfs,
`boot.img`, `redline-flash.tar`, `SHA256SUMS`, the resolved configuration
and the modules. What CI produces is exactly what gets flashed.

The gates exist because silent failures cost hours: a `grep` without a file
argument reads stdin and hangs a job with an empty log, one stray brace in a
device tree surfaces as a `dtc` error twenty minutes in, and `/dev/kmsg`
drops writes past a rate limit without a word. All three are now caught in
seconds, with the failing line printed.

Nothing is flashed automatically, and a failing build is never re-run
unchanged.

## Artifacts

| Artifact | Contents |
| --- | --- |
| `Image` | Kernel image (`7.2.0-rc2-beyond0lte-mainline-s10e`) |
| `exynos9820-beyond0lte.dtb` | Device tree blob |
| `beyond0lte-test-initramfs.cpio.gz` | Minimal BusyBox initramfs: modules, sensor-hub firmware, the hand-off helper and the USB gadget |
| `boot.img` | uniLoader payload assembly — **flashed and booted on the handset** |
| `redline-flash.tar` | The flash archive: one member, `boot.img`, for Odin |
| `SHA256SUMS` | Checksums for every artifact; checked locally before every flash |
| `kernel.config` | Resolved kernel configuration |
| `modules.tar.xz` | Loadable kernel modules |

## Flashing

The whole procedure is in [`docs/bringup.md`](docs/bringup.md). In short:

```sh
sha256sum -c SHA256SUMS          # the artifact is what it claims to be
scripts/verify-avb.pl  boot.img  # the AVB footer matches the stock salt
scripts/verify-boot-img.pl boot.img
powershell -File scripts/odin-auto.ps1 -ApFile redline-flash.tar   # drives Odin
```

`scripts/odin-auto.ps1` drives the real Odin window — it clicks the AP
button, loads the archive, presses Start and reads the verdict out of
Odin's own log (`All threads completed. (succeed 1 / failed 0)`). It is
the repository's own tooling because the flash is the one step where
being wrong is expensive.

The rollback is the handset's own boot image, hash-pinned in
`device-data/boot-partition-sha.txt`.

## What comes next

| Step | Why |
| --- | --- |
| Where `/system` really is | Answered: a `dm-linear` slice of `super`, described only in its LP metadata — sector 2048 on this ROM |
| Confirm the log hand-off | The scratch partition is now found as `sda22`; one boot should leave `REDLINE-LOG-V1` in it |
| Watch stage 1 decide | One flash shows whether it finds `/system/bin/init`; `STAGE1_SHELL: <why>` names the blocker |
| Touch panel and input | The phone becomes usable rather than merely alive |
| `/data` unlock | It is file-based encrypted; without Android's `init` there is no user data, only a bring-up boot |
| Wi-Fi and Bluetooth | The vendor `bcmdhd` is out of the question; mainline `brcmfmac` does not support the BCM4375, so this is the long one |

## Repository layout

| Path | Contents |
| --- | --- |
| `.circleci/config.yml` | Setup config: decides whether this commit needs the expensive gates, then continues the pipeline |
| `.circleci/continue-config.yml` | The gates: config/DTB validation, QEMU boot test, kernel and image build |
| `scripts/needs-kernel-build.sh` | Decides whether a commit can have changed the kernel or the boot image |
| `arch/arm64/boot/dts/exynos/exynos9820-beyond0lte.dts` | Device tree |
| `arch/arm64/configs/beyond0lte-android.fragment` | Configuration fragment |
| `scripts/build-test-initramfs.sh` | Test initramfs builder (bring-up `/init`) |
| `scripts/reboot-cmd.c` | Freestanding aarch64 helper that asks the bootloader for the download port |
| `scripts/package-boot-img.py` | `boot.img` assembler (uniLoader payload plus S10e header) |
| `scripts/package-odin.pl` | Odin flash-archive writer |
| `scripts/package-avb.pl` | AVB hash footer writer |
| `scripts/verify-avb.pl` | Checks the AVB footer against the stock salt |
| `scripts/verify-boot-img.pl` | Host-side S-Boot/uniLoader image simulator |
| `scripts/odin-auto.ps1` | Drives the real Odin window and reads its verdict |
| `scripts/check-s10e-config.sh` | Configuration gate, run by `validate` |
| `scripts/check-dts-structure.pl` | Device tree structure checker |
| `device-data/` | The device harvest: command line, memory map, kernel log, device tree, probes |
| `docs/bringup.md` | Flash procedure, expected boot markers, evidence readback, the hand-off, rollback |
| `docs/history/` | The first attempt: what failed, why, and the patches that went with it |
| `spec-card.html` | One-page device and project summary (`spec-card.png` is its render) |
| `ci-gates-card.html` | One-page description of the CI gates (`ci-gates-card.png` is its render) |
| `assets/icon.svg` | Project icon |

## Attribution

| Source | Role |
| --- | --- |
| [Juniper](https://github.com/JV-1054) | S10e port and tooling |
| `torvalds/linux` | Upstream Linux 7.2-rc2 |
| [`Redminote11tech/exynos9820-mainline-android`](https://github.com/Redminote11tech/exynos9820-mainline-android) | Exynos 9820 bring-up base |
| [chiffathefox/exynos-9820-mainline-linux](https://github.com/chiffathefox/exynos-9820-mainline-linux) | Original Exynos 9820 mainline work |
| [tannerbruhn/exynos-9820-mainline-linux](https://github.com/tannerbruhn/exynos-9820-mainline-linux) | BCM4775 `brcmfmac` PCIe IPC fixes, GPU OPP table, reserved-memory findings |
| [omnipha/linux-samsung-s10-exynos9820](https://github.com/omnipha/linux-samsung-s10-exynos9820) | Non-coherent Mali-G76 Panfrost patch, `debug_snapshot`/`ect` reservations |
| [pulpoff/linux-beyond0lte](https://github.com/pulpoff/linux-beyond0lte) | `exynos9820-decon-kms` zero-copy handover KMS |
| [uniLoader](https://github.com/ivoszbg/uniLoader) by ivoszbg | Bootloader payload (GPLv2), pinned |
| LineageOS Exynos 9820 kernel material | Sensor-hub firmware source; fetched at build time, never committed |

Upstream kernel, driver and firmware code keeps its original licences; see
the patch headers and the pinned upstreams.

## Keywords

Samsung Galaxy S10e, SM-G970F, beyond0lte, Exynos 9820, mainline Linux,
Redline 7.2,
7.2-rc2, device tree, boot.img, uniLoader, Odin, KernelSU, pstore, ramoops,
simple-framebuffer, DECON, sensor hub, BCM4775, USB gadget, CDC-ACM,
DWC3, max77705, USB-C, reboot-mode, bring-up.
