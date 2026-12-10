# Device harvest

Ground truth read off the handset this port targets. Everything here was
captured from a running device; nothing is guessed.

| | |
| --- | --- |
| Device | Samsung Galaxy S10e, `SM-G970F` (`beyond0lte`) |
| System at harvest time | LineageOS 16, `samsung/lineage_beyond0lte/beyond0lte:16/BP4A.251205.006/36f9342c05` (userdebug) |
| Harvest | 2026-12-09/10, stock Android 16 userdebug build |
| Kernel | vendor 4.14 `samsung/lineage_beyond0lte` |

The firmware build is not incidental: the memory map, the panel and the
carveouts in the device tree come from this build's handover device tree,
and a phone on a different firmware may hand over differently.

## Files

| File | What it is |
| --- | --- |
| `cmdline.txt` | Kernel command line the vendor kernel booted with |
| `iomem.txt` | `iomem` output: the physical memory map, as the kernel sees it |
| `dmesg.txt` | Full boot log of a vendor kernel boot, first line to last |
| `running-kernel.config` | The vendor kernel's own configuration |
| `dt.tar.gz` | The live device tree, dumped from `/sys/firmware/devicetree` |
| `dtb-stock.dtb` | The partition device tree blob |
| `dtbo-idx6.dtb` | The sixth device tree overlay |
| `partitions.txt` | `by-name` partition list with sizes |
| `mounts.txt` | Mount table of the running system |
| `getprop.txt` | Full property dump of the running system |
| `device-inventory.txt` | Devices the vendor kernel exposes |
| `probe-inventory.txt` | Probe results per subsystem |
| `cpuinfo.txt`, `ps.txt`, `platform.txt`, `power-supply.txt`, `thermal.txt`, `thermal-zones.txt`, `input.txt`, `iio.txt`, `byname.txt`, `vendor-firmware.txt`, `battery-uevent.txt`, `clk.txt`, `debugfs.txt` | The rest of the probe inventory |
| `boot-partition-sha.txt` | SHA-256 of the boot partition, taken while it was known good |
| `MANIFEST.sha256` | Checksums of every file in this directory |

`MANIFEST.sha256` covers the files in this directory only:

```sh
sha256sum -c MANIFEST.sha256
```

## Not in the repository

The raw partition images are not redistributed. They are vendor binaries,
they are large, and they are reproducible from the firmware build named
above. Their hashes are recorded so anyone with that firmware can confirm
they have the same ones:

| Blob | SHA-256 (first 16) |
| --- | --- |
| Boot partition, known good | `3aced501484bf038` |
| Boot partition image | `c6e6601ea34237d4` |
| DTB partition image | `7bdb1a0b41a343d1` |
| DTO partition image | `0a8c04e6c20fd88f` |
| VBMeta partition image | `1c457ceec83d09c1` |

The known-good boot image is the rollback target. Flashing it back
restores a bootable phone; [the bring-up guide](../docs/bringup.md) has the
procedure.

## Why these numbers matter

The high DRAM banks sit at `0x880000000`, not at `0x100000000`. A device
tree that guesses the second one passes every structural check and dies on
the first memory access. The memory map in `iomem.txt` and the handover
device tree in `dt.tar.gz` are the sources for the numbers in
`arch/arm64/boot/dts/exynos/exynos9820-beyond0lte.dts`.
