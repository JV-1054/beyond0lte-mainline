#!/usr/bin/env python3
"""Assemble an S10e (beyond0lte) boot image around a uniLoader payload.

Header parameters measured on the SM-G970F (installed boot partition,
mainline S10e candidate, and stock G970FXXUHHXJ6 all parse the same way):
Android header v1 (header_size 1648), 2048-byte pages, no second stage,
kernel @0x10008000, ramdisk @0x11000000, tags @0x10000100, second_addr 0,
header_version 1, os_version 0x200001ab (Android 16 patch level, as in
the installed and candidate images), empty board name, cmdline
"androidboot.super_partition=system".

The header is written directly instead of shelling out to mkbootimg:
Ubuntu's /usr/bin/mkbootimg is a Python script that imports the `gki`
module and breaks under pyenv interpreters (ModuleNotFoundError, CI
pipeline #37). The id field follows current AOSP mkbootimg: SHA1 over
kernel(+size), ramdisk(+size), second(empty), recovery_dtbo(empty).
That algorithm reproduces the installed image's id byte-for-byte from
its kernel/ramdisk slots (verified during development).

The ramdisk placed in the boot.img ramdisk field is only there so
S-Boot sees a familiar layout: uniLoader ignores it and boots its
embedded copy (same file passed at payload build time). This image is
UNTESTED: assembly is not boot verification. Do not flash without a
validated rollback image.

Usage: package-boot-img.py <uniLoader-payload> <ramdisk.cpio.gz> <out.img>
"""

import gzip
import hashlib
import pathlib
import struct
import sys

PAGE_SIZE = 2048
KERNEL_ADDR = 0x10008000
RAMDISK_ADDR = 0x11000000
TAGS_ADDR = 0x10000100
HEADER_VERSION = 1
OS_VERSION = 0x200001AB
# The bootloader passes the boot image's command line to the kernel and
# replaces the device tree's chosen/bootargs with it, so this is the only
# place the diagnostics can live if something goes wrong. The stock image
# carries nothing but the super_partition flag; everything below is what
# the bring-up needs: a console on the panel, a log level high enough to
# see, the panic message held on screen, and the cluster watchdog the
# bootloader arms at reset stopped before it fires.
CMDLINE = (
    " androidboot.super_partition=system"
    " androidboot.boot_devices=13d60000.ufs"
    " androidboot.hardware=exynos9820"
    " androidboot.verifiedbootstate=orange"
    " console=tty0"
    " earlycon=s5pv210,mmio,0x10440000"
    " loglevel=7"
    " printk.devkmsg=on"
    " pause_on_oops=1"
    " s3c2410_wdt.tmr_atboot=0"
    # The bootloader gives the kernel this command line, not the device
    # tree's bootargs, so the hand-off request has to be made here to
    # survive the handover.
    " handoff=download"
    # And so does the root, for the same reason. Without it the kernel
    # has nothing to mount and never runs the initramfs's /init. Keep
    # this in step with the device tree's chosen/bootargs: whichever
    # path the handset takes, the kernel has to end up with a root.
    " root=/dev/sda25"
    " rootwait"
    # init is the kernel's own default, but only for an initramfs it can
    # identify as one. Say it: after root= matches, a header that omits it
    # and a device tree that carries it are two different boots, and the
    # drift check only compares what is written down.
    " init=/init"
)
BOOT_PARTITION_SIZE = 57_671_680  # SM-G970F boot partition, measured
SIZE_MARGIN = 2 * 1024 * 1024     # keep 2 MiB headroom, as upstream packager
HEADER_V1_SIZE = 1648


def align_up(n, page=PAGE_SIZE):
    return (n + page - 1) // page * page


def image_id(kernel, ramdisk):
    sha = hashlib.sha1()
    sha.update(kernel)
    sha.update(struct.pack("<I", len(kernel)))
    sha.update(ramdisk)
    sha.update(struct.pack("<I", len(ramdisk)))
    sha.update(struct.pack("<I", 0))  # second (empty)
    sha.update(struct.pack("<I", 0))  # recovery_dtbo (empty, header v1+)
    return sha.digest()


def build_header(kernel_size, ramdisk_size, img_id):
    header = struct.pack(
        "<8sIIIIIIIIII",
        b"ANDROID!",
        kernel_size, KERNEL_ADDR,
        ramdisk_size, RAMDISK_ADDR,
        0, 0,  # second size / addr
        TAGS_ADDR, PAGE_SIZE, HEADER_VERSION, OS_VERSION,
    )
    header += struct.pack("<16s512s", b"", CMDLINE.encode())
    header += struct.pack("<32s", img_id + b"\0" * 12)
    header += struct.pack("<1024s", b"")
    header += struct.pack("<I Q I", 0, 0, HEADER_V1_SIZE)
    assert len(header) == HEADER_V1_SIZE, len(header)
    return header


def main():
    if len(sys.argv) != 4:
        raise SystemExit(__doc__)
    payload, ramdisk_path, output = map(pathlib.Path, sys.argv[1:4])
    if output.resolve() in {payload.resolve(), ramdisk_path.resolve()}:
        raise SystemExit("Output must differ from every input.")
    for p in (payload, ramdisk_path):
        if not p.is_file() or p.stat().st_size == 0:
            raise SystemExit(f"Input missing or empty: {p}")

    # The ramdisk must be a complete gzip stream (it is loaded blind by S-Boot).
    with gzip.open(ramdisk_path, "rb") as g:
        while g.read(1024 * 1024):
            pass

    kernel = payload.read_bytes()
    ramdisk = ramdisk_path.read_bytes()
    header = build_header(len(kernel), len(ramdisk), image_id(kernel, ramdisk))

    final_size = align_up(len(header)) + align_up(len(kernel)) + align_up(len(ramdisk))
    limit = BOOT_PARTITION_SIZE - SIZE_MARGIN
    print(f"BOOT_IMG_ASSEMBLED_UNTESTED: {output}")
    print(f"size: {final_size} bytes (boot partition limit with margin: {limit})")
    print(f'cmdline: "{CMDLINE}"')
    print(f"payload: {len(kernel)} bytes, ramdisk: {len(ramdisk)} bytes")
    if final_size > limit:
        raise SystemExit("Assembled image would exceed the boot partition size; aborted.")

    with output.open("wb") as f:
        f.write(header)
        f.write(b"\0" * (align_up(len(header)) - len(header)))
        f.write(kernel)
        f.write(b"\0" * (align_up(len(kernel)) - len(kernel)))
        f.write(ramdisk)
        f.write(b"\0" * (align_up(len(ramdisk)) - len(ramdisk)))

    sha1 = hashlib.sha1(kernel + ramdisk).hexdigest()[:12]
    print(f"header: version={HEADER_VERSION} kernel_size={len(kernel)} "
          f"ramdisk_size={len(ramdisk)} page={PAGE_SIZE} header_size={HEADER_V1_SIZE} inputs_sha1={sha1}")


if __name__ == "__main__":
    main()
