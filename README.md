# Redline 7.2

Mainline **Linux 7.2-rc2** for the **Samsung Galaxy S10e** (SM-G970F, Exynos 9820,
`beyond0lte`).

This repository is the kernel tree itself. Every push runs the full pipeline:
config gate, QEMU boot gate, kernel build, test initramfs, and the packaged
`boot.img`.

> **Status: pre-first-boot.** The kernel, the S10e device tree and the boot
> image are built reproducibly in CI and verified by automated gates. The
> first flash to the handset has not happened yet; nothing in this document
> claims a subsystem works on the S10e until it has been read back from the
> device.

## What here is ours, and what is inherited

The tree is upstream mainline Linux 7.2-rc2 plus the Exynos 9820 bring-up
work of [Redminote11tech/exynos9820-mainline-android](https://github.com/Redminote11tech/exynos9820-mainline-android),
which boots Android 16 on the Galaxy S10+/S10. That base is used as-is; not
a single line of it was rewritten for the S10e beyond what the device actually
needs.

The S10e-specific work in this repository:

| Area | Where | What |
|---|---|---|
| Device tree | `arch/arm64/boot/dts/exynos/exynos9820-beyond0lte.dts` | S10e memory map, panel geometry, carveouts, boot args |
| Kconfig | `arch/arm64/configs/beyond0lte-android.fragment` | identity, KernelSU, pstore rings, Wi-Fi/BT off |
| Boot image | `.circleci/config.yml`, `scripts/package-boot-img.py` | uniLoader payload, reproducible `boot.img` |
| Test initramfs | `scripts/build-test-initramfs.sh` | bring-up checklist `/init` with watchdog petting |
| Verification | `scripts/verify-boot-img.pl`, `scripts/check-s10e-config.sh`, `scripts/check-dts-structure.pl` | gates that fail loudly instead of silently |
| CI | `.circleci/config.yml` | validate + QEMU + build |

### S10e specifics taken from the device, not guessed

* **DRAM: 6 GB in five banks** — `0x80000000+0x3ab00000`, `0xc0000000+0x20000000`,
  `0xe1900000+0x1e700000`, `0x880000000+2 GB`, `0x900000000+2 GB`. The high
  banks sit at `0x880000000`, *not* at `0x100000000`; a phantom bank there is an
  instant boot failure.
* **Panel: 2280x1080** (stock dmesg: `xres 1080 yres 2280`), panel `s6e3ha9`.
  The base tree sizes the framebuffer carveout and the DECON IOMMU mapping for
  the 1440x3040 S10/S10+, so both are overridden for the S10e.
* **Carveouts** — EL2 early memory at `0x97e000000`, the two camera ION heaps at
  `0x98200000`/`0x99000000`, and the firmware rdx bootdev region at
  `0x880000000+0xad00000`, all taken from the stock handover device tree.
* **Ramoops** — `0xeb308000` with three 16 KiB rings (console, pmsg, compress
  off), so a panic survives to the next boot and can be read back.
* **Watchdog** — S-Boot arms the cluster watchdog; `s3c2410_wdt.tmr_atboot=0`
  lets the mainline driver stop it at probe and the test initramfs pets it
  afterwards.

## CI pipeline

| Job | What it proves | Time |
|---|---|---|
| `validate` | base config + S10e fragment merge to the expected `.config` (every symbol prints PASS/FAIL), and the DTB compiles | ~2 min |
| `test-initramfs-qemu` | the bring-up `/init` really boots and reaches its `ALIVE` heartbeat, on a real aarch64 kernel under QEMU | ~5 min |
| `build-beyond0lte` | kernel, modules, DTB, test initramfs, uniLoader payload, packaged `boot.img` | ~20 min |

The build job requires both gates. Nothing is flashed automatically.

## Artifacts

`build-beyond0lte` stores:

* `Image` — the kernel (`7.2.0-rc2-beyond0lte-mainline-s10e`)
* `exynos9820-beyond0lte.dtb` — the S10e device tree
* `beyond0lte-test-initramfs.cpio.gz` — the bring-up initramfs
* `kernel.config` — the effective configuration
* `boot.img` — the uniLoader-payload boot image
* `modules.tar.xz` — out-of-tree modules

`boot.img` is passed through `scripts/verify-boot-img.pl`, which re-parses it
the way S-Boot and uniLoader will, and cross-checks every embedded blob
against the artifact it came from.

### Flashing

The boot image is a uniLoader payload. Flash it with Odin in the usual
download-mode flow, **keep the rollback boot image at hand** — the currently
known-good one is pinned by hash in `device-data/sda14-boot-current.bin`
(sha256 `3aced501…`). If a new boot does not come up, reflash that; the phone
is not bricked by a bad kernel.

## Bring-up heritage

The Exynos 9820 mainline work this is built on:

- [chiffathefox/exynos-9820-mainline-linux](https://github.com/chiffathefox/exynos-9820-mainline-linux)
- [tannerbruhn/exynos-9820-mainline-linux](https://github.com/tannerbruhn/exynos-9820-mainline-linux)
- [omnipha/linux-samsung-s10-exynos9820](https://github.com/omnipha/linux-samsung-s10-exynos9820)
- [pulpoff/linux-beyond0lte](https://github.com/pulpoff/linux-beyond0lte)
- [Redminote11tech/exynos9820-mainline-android](https://github.com/Redminote11tech/exynos9820-mainline-android)

KernelSU Next, Mesa Panfrost/PanVK, `drm_hwcomposer`, `minigbm` and the Exynos
9820 community U-Boot work are likewise credited upstream.

## Keywords

Redline, Redline 7.2, Samsung Galaxy S10e, SM-G970F, beyond0lte, Exynos 9820,
mainline Linux 7.2, KernelSU, pstore, ramoops, simple-framebuffer, DECON,
uniLoader, Odin, device tree, boot.img.
