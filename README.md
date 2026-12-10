<div align="center">
  <img src="assets/icon.svg" width="96" height="96" alt="Mainline Linux for the Galaxy S10e">
</div>

<h1 align="center">Mainline Linux 7.2 — Galaxy S10e</h1>

<p align="center">
  Linux 7.2-rc2 for the Samsung Galaxy S10e (<code>SM-G970F</code> / <code>beyond0lte</code>)<br>
  Exynos 9820 bring-up: device tree, configuration, boot image, gated in CI.
</p>

<p align="center">
  <a href="https://app.circleci.com/pipelines/github/JV-1054/beyond0lte-mainline"><img src="https://circleci.com/gh/JV-1054/beyond0lte-mainline.svg?style=shield" alt="CircleCI"></a>
  <img src="https://img.shields.io/badge/linux-7.2--rc2-0078D6?style=flat-square&logo=linux&logoColor=white" alt="Linux 7.2-rc2">
</p>

> [!WARNING]
> **Bring-up kernel — this has never run on the handset.**
> Every line below that claims a working subsystem was checked on a real
> aarch64 kernel under QEMU or at build time. Nothing was verified on the
> device, because nothing was flashed. Read [Status](#status) before you
> touch hardware, and keep a stock boot image at hand for the rollback.

## Status

| Area | State |
| --- | --- |
| CI pipeline | Operational — config gate, QEMU boot gate, kernel build, package assembly |
| Kernel tree | Verified at build time — release string, configuration assertions, DTB markers |
| `/init` bring-up logic | Verified on a real aarch64 kernel under QEMU, reaching the `ALIVE` heartbeat |
| Device boot | **Not validated** — no flash has been performed |
| Rollback image | Stock boot image kept outside this tree, hash-pinned and Download-Mode tested |
| Flashable package | None yet — CI publishes raw build outputs for bring-up testing |

A green pipeline proves the sources, device tree, configuration and packaging
agree with each other. It says nothing about hardware support.

## Highlights

- **Right memory map.** Five DRAM banks, straight from the stock handover
  device tree — including the high banks at `0x880000000`, where the obvious
  guess is wrong.
- **Bring-up logic under test.** The `/init` that mounts the root, pets the
  watchdogs and survives a panic is booted under QEMU on every push, not
  eyeballed on the phone.
- **Reproducible artifacts.** One commit in, one `boot.img` out, with
  checksums and an image verifier that re-parses the result the way the
  bootloader will.

## Overview

This repository is the kernel tree. It is upstream Linux 7.2-rc2 plus the
Exynos 9820 bring-up work of
[`Redminote11tech/exynos9820-mainline-android`](https://github.com/Redminote11tech/exynos9820-mainline-android),
used as it stands — the S10e gets its own device tree, its own configuration
fragment and its own boot image, and none of the S10+ bring-up was rewritten
for it.

Everything lives in one tree, so the kernel, the device tree and the packaged
image can never drift apart: every push rebuilds and re-verifies all three.

## Kernel

| | |
| --- | --- |
| Device | Samsung Galaxy S10e (`SM-G970F`, `beyond0lte`) |
| SoC | Exynos 9820, arm64 |
| Release | `7.2.0-rc2-beyond0lte-mainline-s10e` |
| Base config | `exynos9820-beyond2lte-android_defconfig` + `arch/arm64/configs/beyond0lte-android.fragment` |
| Toolchain | Clang/LLVM 18 on Ubuntu 24.04 |
| Device tree | `arch/arm64/boot/dts/exynos/exynos9820-beyond0lte.dts` |

The build fails loudly if the release string, the build identity or any
asserted configuration option moves.

## Device facts

Read off the handset — stock handover device tree, stock kernel log, boot
memory map — not guessed. The bank layout below is the single most common
way to brick this device.

| Fact | Value |
| --- | --- |
| DRAM | 6 GB in **five** banks: `0x80000000+0x3ab00000`, `0xc0000000+0x20000000`, `0xe1900000+0x1e700000`, `0x880000000+2 GB`, `0x900000000+2 GB` |
| Panel | 2280x1080 (`s6e3ha9`); stock dmesg reports `xres 1080 yres 2280` |
| Framebuffer | `0xca000000`, carveout and DECON IOMMU mapping sized for the S10e panel |
| Carveouts | EL2 early memory `0x97e000000`, camera ION heaps `0x98200000` / `0x99000000`, firmware rdx bootdev `0x880000000+0xad00000` |
| Ramoops | `0xeb308000`, three 16 KiB rings, compression off — a panic survives to the next boot |
| Watchdog | S-Boot arms the cluster watchdog; `s3c2410_wdt.tmr_atboot=0` lets the mainline driver stop it, and the test initramfs pets it afterwards |

## Components

| Component | Configuration | Notes |
| --- | --- | --- |
| Root — KernelSU | `CONFIG_KSU=y` | In-tree KernelSU Next, enabled in the S10e fragment |
| Sensor hub — BCM4775 | `CONFIG_IIO_BCM4775_SHUB=y` | RAM patch firmware pulled at build time from a pinned LineageOS commit and shipped in the test initramfs |
| Crash capture | `CONFIG_PSTORE_RAM=y`, `CONFIG_PSTORE_CONSOLE=y`, `CONFIG_PSTORE_PMSG=y` | Compression off, so the rings stay readable on the device |
| Storage | `CONFIG_MMC_DW_EXYNOS=y` | Driver present; the S10e device tree has no microSD host node, so no card is enumerated |
| Console | `console=tty0`, `loglevel=7` | Every `/init` line lands in a capture buffer |
| Wi-Fi / Bluetooth | Disabled in the boot fragment | No firmware ships in the test build; re-enabled once firmware is packaged |
| Display | DECON handover, framebuffer sized for the S10e panel | Left off for the first bring-up boot — picture comes after the kernel runs |
| Bootloader payload | uniLoader `b562da46f625979f91ef2cd30242d90721d0d185` | `beyond0lte` board support patched in; assembled by `scripts/package-boot-img.py` |

## Pipeline

Every push runs three gates, in this order:

1. **`validate`** — merge the base config with the S10e fragment and assert
   every required option, each check printing PASS/FAIL and any offender
   printing the offending line; structurally check the device tree; compile
   the DTBs.
2. **`test-initramfs-qemu`** — build the test initramfs and boot it on a
   real aarch64 kernel under QEMU: it must mount `/dev`, pet the watchdogs,
   print its markers and reach the `ALIVE` heartbeat.
3. **`build-beyond0lte`** — build kernel, modules, DTB and initramfs; pack
   the uniLoader payload into `boot.img`; re-parse that image with
   `scripts/verify-boot-img.pl` and cross-check every embedded blob against
   the artifact it came from — before Odin ever sees it.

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
| `beyond0lte-test-initramfs.cpio.gz` | Minimal BusyBox initramfs: modules plus sensor-hub firmware |
| `boot.img` | uniLoader payload assembly — **test only, never validated on device** |
| `kernel.config` | Resolved kernel configuration |
| `modules.tar.xz` | Loadable kernel modules |

> [!NOTE]
> A checksum proves a file survived the trip. It does not prove the kernel
> boots.

## Repository layout

| Path | Contents |
| --- | --- |
| `.circleci/config.yml` | The three gates: config/DTB validation, QEMU boot test, kernel and image build |
| `arch/arm64/boot/dts/exynos/exynos9820-beyond0lte.dts` | Device tree |
| `arch/arm64/configs/beyond0lte-android.fragment` | Configuration fragment |
| `scripts/build-test-initramfs.sh` | Test initramfs builder (bring-up `/init`) |
| `scripts/package-boot-img.py` | `boot.img` assembler (uniLoader payload plus S10e header) |
| `scripts/package-odin.sh` | Odin BOOT package writer (tar plus md5 trailer) |
| `scripts/verify-boot-img.pl` | Host-side S-Boot/uniLoader image simulator |
| `scripts/check-s10e-config.sh` | Configuration gate, shared by both CI jobs |
| `scripts/check-dts-structure.pl` | Device tree structure checker |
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
7.2-rc2, device tree, boot.img, uniLoader, Odin, KernelSU, pstore, ramoops,
simple-framebuffer, DECON, microSD, sensor hub, BCM4775, bring-up.
