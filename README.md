<div align="center">
  <img src="assets/icon.svg" width="96" height="96" alt="Mainline Linux for the Galaxy S10e">
</div>

<h1 align="center">Mainline Linux 7.2 — Galaxy S10e</h1>

<p align="center">
  Mainline Linux 7.2 for the Samsung Galaxy S10e (<code>SM-G970F</code> / <code>beyond0lte</code>)<br>
  Reproducible CI builds, device tree, and bring-up artifacts for Exynos 9820.
</p>

<p align="center">
  <a href="https://app.circleci.com/pipelines/github/JV-1054/beyond0lte-mainline"><img src="https://img.shields.io/badge/CircleCI-Pipeline-343434?style=flat-square&logo=circleci&logoColor=white" alt="CircleCI pipeline"></a>
  <a href="https://github.com/JV-1054/beyond0lte-mainline"><img src="https://img.shields.io/badge/Kernel%20Source-GitHub-critical?style=flat-square&logo=github&logoColor=white" alt="Kernel source repository"></a>
  <img src="https://img.shields.io/badge/Device-Galaxy%20S10e%20%2F%20beyond0lte-E3000F?style=flat-square" alt="Device Galaxy S10e">
  <img src="https://img.shields.io/badge/Kernel-Linux%207.2--rc2-0078D6?style=flat-square" alt="Kernel Linux 7.2-rc2">
  <img src="https://img.shields.io/badge/SoC-Exynos%209820-E3000F?style=flat-square" alt="SoC Exynos 9820">
  <img src="https://img.shields.io/badge/Status-Pre--first--flash-FFB300?style=flat-square" alt="Status pre-first-flash">
  <img src="https://img.shields.io/badge/Root-KernelSU-2E7D32?style=flat-square" alt="Root KernelSU">
</p>

> [!WARNING]
> **Experimental bring-up software — do not flash production devices.**
> `boot.img` is a test assembly, not a validated boot image. The kernel has
> never been booted on this handset. Keep a known-good stock boot image at
> hand: the rollback is pinned by hash in `device-data/sda14-boot-current.bin`
> (sha256 `3aced501…`). See [Status](#status) before testing anything on
> hardware.

## Status

| Area | State |
| --- | --- |
| CI build system | Operational — config gate, QEMU boot gate, kernel build, artifact packaging |
| Kernel composition | Verified at build time (release string, config assertions, DTB markers) |
| `/init` bring-up logic | Verified on a real aarch64 kernel under QEMU — reaches the `ALIVE` heartbeat |
| Boot on device | **Not validated** — no flash has been performed yet |
| Stock rollback image | Verified locally (hash + Samsung tar.md5 checked, Download Mode smoke-tested) |
| Flashable package | None — artifacts are raw build outputs for bring-up testing only |

A green CI build proves the kernel source, device tree, configuration, and
packaging are consistent and reproducible. It proves nothing about booting,
runtime features, or hardware support. Those are validated on real hardware,
with logs.

## Overview

This repository **is** the kernel tree: upstream mainline Linux 7.2-rc2 plus
the Exynos 9820 bring-up work of
[`Redminote11tech/exynos9820-mainline-android`](https://github.com/Redminote11tech/exynos9820-mainline-android),
which boots Android 16 on the Galaxy S10+/S10. That base is used as it is —
the Galaxy S10e gets its own device tree, its own configuration fragment and
its own boot image, and nothing in the S10+ bring-up was rewritten for it.

Everything is built and gated in CircleCI on every push, so the kernel, the
device tree, and the packaged `boot.img` always correspond to a stated commit.

## Kernel

| | |
| --- | --- |
| Device / SoC | Samsung Galaxy S10e (`SM-G970F`, `beyond0lte`) · Exynos 9820, arm64 |
| Release | `7.2.0-rc2-beyond0lte-mainline-s10e` (hostname `beyond0lte`) |
| Source | This repository — upstream Linux 7.2-rc2 plus [`Redminote11tech/exynos9820-mainline-android`](https://github.com/Redminote11tech/exynos9820-mainline-android) |
| Configuration | `exynos9820-beyond2lte-android_defconfig` + `arch/arm64/configs/beyond0lte-android.fragment` |
| Toolchain | Clang/LLVM 18 on Ubuntu 24.04 |
| Device tree | `arch/arm64/boot/dts/exynos/exynos9820-beyond0lte.dts` |

The build fails if the kernel release string, the build identity, or any
asserted configuration option does not match expectations.

## Device facts

Taken from the handset — the stock handover device tree, the stock kernel
log and the boot memory map — not guessed:

| Fact | Value |
| --- | --- |
| DRAM | 6 GB in **five** banks: `0x80000000+0x3ab00000`, `0xc0000000+0x20000000`, `0xe1900000+0x1e700000`, `0x880000000+2 GB`, `0x900000000+2 GB` |
| High banks | At `0x880000000`, **not** `0x100000000` — a phantom bank there is an instant boot failure |
| Panel | 2280x1080 (`s6e3ha9`); stock dmesg reports `xres 1080 yres 2280` |
| Framebuffer | `0xca000000`, carveout and DECON IOMMU mapping sized for 2280x1080 |
| Carveouts | EL2 early memory `0x97e000000`, camera ION heaps `0x98200000` / `0x99000000`, firmware rdx bootdev `0x880000000+0xad00000` |
| Ramoops | `0xeb308000`, three 16 KiB rings (console, pmsg, compression off) so a panic survives to the next boot |
| Watchdog | S-Boot arms the cluster watchdog; `s3c2410_wdt.tmr_atboot=0` lets the mainline driver stop it at probe, and the test initramfs pets it afterwards |

## Components

| Component | Configuration | Notes |
| --- | --- | --- |
| Root — KernelSU | `CONFIG_KSU=y` | In-tree KernelSU Next, enabled in the S10e fragment |
| Sensor hub — Broadcom BCM4775 | `CONFIG_IIO_BCM4775_SHUB=y` | RAM patch firmware fetched at build time from a pinned LineageOS commit and shipped in the test initramfs |
| Crash capture | `CONFIG_PSTORE_RAM=y`, `CONFIG_PSTORE_CONSOLE=y`, `CONFIG_PSTORE_PMSG=y` | Compression off, so rings stay readable on the device |
| Storage — microSD host | `CONFIG_MMC_DW_EXYNOS=y` | Gives the test initramfs a log capture channel on a real card |
| Console | `console=tty0`, `loglevel=7` | Every `/init` line is captured for readback |
| Wi-Fi / Bluetooth | **Disabled in the boot fragment** | No firmware is packaged for the test build; the driver is re-enabled once firmware ships |
| Display | DECON handover, framebuffer region sized for the S10e panel | Not enabled in the first bring-up boot — display comes after the kernel boots |
| Bootloader payload | uniLoader `b562da46f625979f91ef2cd30242d90721d0d185` | beyond0lte board support patched in; payload assembled by `scripts/package-boot-img.py` |

## Build pipeline

Every pipeline run performs the same steps, in order:

1. **`validate`** — merge the base defconfig with the S10e fragment and
   assert every required option (each one prints PASS/FAIL, and a failing
   check prints the offending line); structurally check the S10e device tree;
   compile the DTBs.
2. **`test-initramfs-qemu`** — build the test initramfs and boot it on a
   real aarch64 kernel under QEMU. This is where the bring-up `/init` logic
   is proven: it must mount `/dev`, pet the watchdogs, print its markers and
   reach the `ALIVE` heartbeat.
3. **`build-beyond0lte`** — build the kernel, modules, DTB and the test
   initramfs; assemble the uniLoader payload into `boot.img`; verify the
   image with `scripts/verify-boot-img.pl`, which re-parses it the way S-Boot
   and uniLoader will and cross-checks every embedded blob against the
   artifact it came from — before Odin ever sees it.

The build job requires both gates. Nothing is flashed automatically.

The gates exist because silent failures cost hours: a `grep` without a file
argument reads stdin and hangs the job with an empty log, a stray brace in a
device tree only shows up as a `dtc` error twenty minutes in, and
`/dev/kmsg` silently drops writes past a rate limit. All three are now
caught in seconds, with the failing line printed.

## Artifacts

Each successful build publishes an artifact set containing:

| Artifact | Description |
| --- | --- |
| `Image` | Kernel image (`7.2.0-rc2-beyond0lte-mainline-s10e`) |
| `exynos9820-beyond0lte.dtb` | Device tree blob |
| `beyond0lte-test-initramfs.cpio.gz` | Minimal BusyBox initramfs (modules + sensor-hub firmware) |
| `boot.img` | uniLoader payload assembly — **test only, not validated to boot** |
| `kernel.config` | Resolved kernel configuration |
| `modules.tar.xz` | Loadable kernel modules |

> [!NOTE]
> A checksum proves a file was not corrupted in transit. It does not prove
> the kernel boots.

## Safety

> [!CAUTION]
> Do not flash these artifacts as a daily-driver image. There is no installer
> and no validated boot path yet. A test boot requires a verified stock
> rollback image for the exact device variant.

## Repository layout

| Path | Contents |
| --- | --- |
| `.circleci/config.yml` | The three gates: config/DTB validation, QEMU boot test, kernel + boot image build |
| `arch/arm64/boot/dts/exynos/exynos9820-beyond0lte.dts` | The S10e device tree |
| `arch/arm64/configs/beyond0lte-android.fragment` | S10e configuration fragment |
| `scripts/build-test-initramfs.sh` | Test initramfs builder (bring-up `/init`) |
| `scripts/package-boot-img.py` | `boot.img` assembler (uniLoader payload + S10e header) |
| `scripts/verify-boot-img.pl` | Host-side S-Boot/uniLoader boot image simulator |
| `scripts/check-s10e-config.sh` | Configuration gate, shared by both CI jobs |
| `scripts/check-dts-structure.pl` | Device tree structure checker |
| `assets/icon.svg` | Project icon |

## Development

Pushing to `main` triggers CircleCI. The full pipeline runs on every push —
kernel source, device tree, configuration and packaging live in this one
repository, so there is nothing to keep in sync across forks. If a build
fails, read the log and fix the cause; re-running unchanged builds does not
fix deterministic failures.

## Attribution and licensing

| Source | Role |
| --- | --- |
| [Juniper](https://github.com/JV-1054) | S10e port and tooling |
| `torvalds/linux` | Upstream mainline Linux 7.2-rc2 |
| [`Redminote11tech/exynos9820-mainline-android`](https://github.com/Redminote11tech/exynos9820-mainline-android) | Exynos 9820 bring-up base |
| [chiffathefox/exynos-9820-mainline-linux](https://github.com/chiffathefox/exynos-9820-mainline-linux) | Original Exynos 9820 mainline work |
| [tannerbruhn/exynos-9820-mainline-linux](https://github.com/tannerbruhn/exynos-9820-mainline-linux) | BCM4375 `brcmfmac` PCIe IPC fixes, GPU OPP table, reserved-memory findings |
| [omnipha/linux-samsung-s10-exynos9820](https://github.com/omnipha/linux-samsung-s10-exynos9820) | Non-coherent Mali-G76 Panfrost patch, `debug_snapshot`/`ect` reservations |
| [pulpoff/linux-beyond0lte](https://github.com/pulpoff/linux-beyond0lte) | `exynos9820-decon-kms` zero-copy handover KMS |
| [uniLoader](https://github.com/ivoszbg/uniLoader) by ivoszbg | Bootloader payload (GPLv2), pinned |
| LineageOS Exynos 9820 kernel material | Sensor-hub firmware source; fetched at build time, never committed |

Upstream kernel, driver, and firmware code retains its original licenses;
see patch headers and the pinned upstreams.

## Keywords

Samsung Galaxy S10e, SM-G970F, beyond0lte, Exynos 9820, mainline Linux 7.2,
Linux 7.2-rc2, device tree, DTS, boot.img, uniLoader, Odin, KernelSU,
pstore, ramoops, simple-framebuffer, DECON, microSD, dwmmc, sensor hub,
BCM4775, Exynos 9820 mainline, mainline Android, bring-up.
