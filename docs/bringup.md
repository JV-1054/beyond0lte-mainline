# Bring-up

How to take the built image from this repository onto the handset, and how
to get evidence back out of it. Nothing here has been done on the device
yet — this is the procedure, not a report.

## 1. Get the artifacts

A green `build-beyond0lte` job publishes `Image`, the device tree blob,
`beyond0lte-test-initramfs.cpio.gz`, `boot.img`, `kernel.config`,
`modules.tar.xz` and `SHA256SUMS`. Verify them before anything else:

```sh
sha256sum -c SHA256SUMS
```

Then check the boot image the way the bootloader will read it:

```sh
perl scripts/verify-avb.pl boot.img
perl scripts/verify-boot-img.pl boot.img --artifacts .
```

`verify-avb.pl` reads the AVB footer and the vbmeta blob, and recomputes
the hash over the image to prove the footer describes this image and not
something else. `verify-boot-img.pl` re-parses the image as S-Boot and
uniLoader will: the boot header, the uniLoader entry point, the kernel
image header and banner, the embedded device tree, the memory map against
the device tree's memory and reserved regions, and the initramfs. A
failure here is a build failure; do not flash it.

## 2. Build the flash archive

Odin v3.14.4 rejects the usual `tar` and `tar.md5` that tools produce:
it reports `md5 error! Binary is invalid` for archives with a trailing md5
or with GNU tar's 10240-byte block padding, which are legal tar files. It
accepts one layout only: 512-byte headers, data padded to 512, exactly
1024 bytes of zero terminator, and no trailer.

```sh
perl scripts/package-odin.pl --out boot.tar boot.img
```

The script writes that layout, verifies the terminator and prints the md5
of the archive body. Check it yourself; the checksum in the file name is
not in the file.

## 3. Put the phone in download mode

```sh
adb reboot download
```

Odin shows the port as `0:[COMx]`. Do not flash from ordinary Android
mode; Odin will refuse and the phone will not be in the right state.

## 4. Flash

In Odin: `AP` → select `boot.tar` → tick `Auto Reboot` → `Start`. Odin
reports `PASS` and the phone reboots into the flashed image.

One member only: `boot.img`. The device tree and the initramfs live
inside that image, so the other partitions are not touched and the
rollback image stays valid.

## 5. What the boot should look like

The test initramfs prints markers through the console and through
`/dev/kmsg`, where the kernel log ring picks them up:

| Marker | Meaning |
| --- | --- |
| `ICDBG3: INIT ENTERED` | PID 1 is running; mount and console setup worked |
| `WDLOG: petting loop running` | The watchdog is being fed, so the SoC will not reset |
| `WDLOG: missing` | The watchdog device was not found — the petter is not effective |
| `MARKER: INIT_COMPLETE` | The bring-up steps finished |
| `ALIVE 1` | The heartbeat loop; the kernel is up and staying up |

`ALIVE 1` is the one that matters. Anything less means the boot stopped
before the initramfs settled.

The screen shows the console (`console=tty0`, simple-framebuffer), and
`pause_on_oops=1` freezes the first oops on the screen instead of letting
the watchdog reset the SoC, so a photo of the screen is worth more than
a guess.

## 6. Reading the evidence back

The kernel keeps the last boot in DRAM: three 16 KiB ramoops rings for
the console, for pmsg and for the dmesg, with compression off so the
records stay readable.

That memory does not survive a power cut. It does survive a reboot, which
means the way to read it is: boot the test image, then reboot into a
recovery that has `adb`, and read the rings from there:

```sh
adb shell 'ls -l /sys/fs/pstore/'
adb shell 'cat /sys/fs/pstore/pmsg-ramoops-0'
adb shell 'cat /sys/fs/pstore/console-ramoops-0'
adb shell 'cat /sys/fs/pstore/dmesg-ramoops-0'
```

Do not hold the power button to restart the phone to get there: that is a
power cut, and the records are gone with the DRAM. Use a warm reboot.

### Reading it back while it is still running

The rings are a way of reading the log *after* the fact. While the kernel
is running, the only channel is the framebuffer console, which means a
photograph of the screen. That is workable and it is what this project
has been doing, but it is the reason for the USB gadget.

The DWC3 controller was already in the device tree, enabled, in peripheral
mode, with the combo PHY next to it. What was missing was the far side of
the cable: nobody owned the Type-C port, so no role was ever negotiated
and no 5 V reached the connector.

The S10e carries the same max77705 USB-C/PD part as the S10+ (the vendor
device tree puts it at `0x66` on `hsi2c45`, which is the address the base
tree already uses), so the porting of that chip's firmware applies here
unchanged: the charger at `0x69` owns the OTG VBUS regulator, the Type-C
function at `0x25` owns the port, and the DWC3 is told to switch roles
through the `usb-role-switch` property.

On top of that the test initramfs creates a CDC-ACM gadget and binds it
to the controller:

```sh
# what the phone looks like on the host
ls /dev/ttyACM*
```

Two ports come up:

| Port | What it is |
| --- | --- |
| `ttyACM0` | the kernel log, mirrored from `/dev/kmsg` as plain text |
| `ttyACM1` | a root shell on the phone |

The log port turns "photograph the screen" into "read the log". The shell
port turns "hold a key to get to the download port" into "type
`/bin/reboot-cmd download`". Both are guarded: if the controller does
not come up, the initramfs says so and carries on.

#### Why the gadget did not appear

The first gadget build flashed cleanly, booted, and the host saw nothing:
no `VID_04E8`, no COM port, not even a device that failed to enumerate.

The phone was in LineageOS at the time, rooted, which turned out to be
the most useful thing in the room: the vendor device tree could be read
out of the running kernel, and the Type-C chip could be talked to
directly.

The chip answers on two I2C addresses on the PMIC bus. The PMIC itself is
at `0x66`, the charger at `0x69`, and the Type-C function at `0x25` - the
last one is not in the vendor device tree, because the vendor's MFD driver
makes it a child of the PMIC instead, but it is there, and it answers:

```sh
adb shell 'echo 13-0025 > /sys/bus/i2c/drivers/dummy/unbind'
adb shell 'i2cget -y 13 0x25 0x0a'
```

Two registers tell the whole story:

| Register | Value | Meaning |
| --- | --- | --- |
| `CC_STATUS0` (`0x0a`) | `0xb1` | low bits `001`: the port is the Type-C **source** |
| `PD_STATUS1` (`0x0d`) | `0x47` | `DFP` clear: the data role is a **device** |

So the chip knew the phone was a USB device: it had run the role swap in
the session before and was still reporting it.

The driver did not read it that way. It took the attach handler's word
for the data role - host, because the port sources VBUS - and only
corrected it when a PD interrupt said the role had changed. A boot that
finds the cable already plugged in gets no such interrupt: the attach
happened before the driver was listening. The role stayed host, the DWC3
was switched to host mode, and **a controller in host mode registers no
UDC at all**, so the gadget had nothing to bind to. The phone was not
broken and the gadget was not wrong; the port had decided that the phone
was in charge, and the controller had believed it.

Three fixes, in the order they belong:

1. the driver asks the firmware for the data role on every resync,
   instead of waiting for an interrupt that may never come;
2. the initramfs asks the role switch for a device *before* it waits for
   a UDC, and again while it waits;
3. the gadget is made again if the controller turns up late, and the role
   is re-asserted in the background, because the port changes its mind
   when the cable moves.

#### What the screen said about it

The phone runs a console on the panel, so the log can be photographed.
The photograph that settled the question was of the *bottom* of the
console, and it said:

```
usb 1-1: new high-speed USB device number 4 using xhci_hcd
usb 1-1: USB disconnect
usb 1-1: new high-speed USB device number 5 using xhci_hcd
usbcore: redline: couldn't find an available UDC or it's busy
configfs-gadget.redline: probe with driver configfs-gadget.redline failed with error -22
```

Two things are in there. `xhci_hcd` is the **host** half of the DWC3:
the phone was a host, enumerating the machine it was plugged into, and
doing it over and over - the disconnect and the next device number are
the same cable, tried again. And `-22` is `EINVAL` from
`usb_gadget_probe`, which is what says "there is no UDC to bind to".

A controller in host mode registers no UDC at all, so the gadget had
nothing to bind to, and that was the whole story of the missing phone
on the host.

#### Why the controller was a host

Three separate things had to be true for the phone to be a device, and
none of them were.

**The Type-C driver never probed.** The driver looks for the role
switch from the connector node, with
`fwnode_usb_role_switch_get()`. That function looks in two places: the
connector's *parent*, and a `usb-role-switch` phandle in the connector
itself. The connector was a child of the Type-C chip on the I2C bus,
and it had no phandle, so the lookup found nothing and the probe
failed with "role switch". A port with no driver is a port with no
CC handling, no power role and no VBUS control, and the connector node
now names the switch it belongs to:

```dts
connector {
        compatible = "usb-c-connector";
        usb-role-switch = <&usbdrd_dwc3>;
```

**A missing switch should not be fatal.** The chip manages the CC
lines, the power role and the USB-C state machine perfectly well
without a controller to switch, so refusing to probe over a missing
switch leaves the port *unmanaged*, which is worse than a controller
that cannot change its mind. The driver warns now and carries on.

**The controller was an OTG controller.** With `dr_mode = "otg"` the
DWC3's OTG block reads the ID status of a cable that is not there and
hands the port to the host side. The result was a phone that sources
VBUS into the machine it is plugged into, enumerates it, and repeats.
It is a plain device now:

```dts
&usbdrd_dwc3 {
        dr_mode = "peripheral";
```

The Type-C port still owns the CC lines and the 5 V, and the phone
still draws its power from the host; the controller just stops having
an opinion about it.

#### Reading the answer off the screen

The log is long and the screen keeps one page, so the initramfs prints
its verdict last: the UDC and its state, the role switch and its role,
the Type-C port's state, which drivers bound, and the last thirty
lines of the kernel log that mention USB. One photograph of the bottom
of the console then says whether the gadget bound.

#### The handset has no storage in this kernel

The log used to leave the phone by photograph. The next step was to have
the phone write the log somewhere the host can read, and the obvious
place was a scratch partition - `dqmdbg`, GPT partition 22, 16 MiB of raw
space that Android never touches.

The kernel has no storage driver at all: the S10e is UFS, not eMMC, and
there is no UFS driver in the tree and no UFS node in the device tree.
So there is no `/dev/mmcblk*p22` to write to, and that log channel has
nothing to write to. What is left is the ramoops region the device tree
already reserves for the vendor's debug snapshot (`0xeb308000`), which
the kernel fills with the console continuously and the vendor's kernel
reads back as `/sys/fs/pstore/console-ramoops-0`.

#### A failed mount now reports itself

Two things stopped that log from ever explaining a failure, and both are
fixed in `scripts/build-test-initramfs.sh`.

The log was written *before* the mount was tried, so the file on
`dqmdbg` could not contain the mount result, and the hand-off back to the
download port could not be armed by a failure it had not yet seen. The
mount now runs first; `log_to_host()` follows it and writes `ROM_WHY`,
the collect flag, the hand-off state and the whole log. The shell loop
refreshes it every six beats, so a boot that keeps running reports where
it currently stands rather than a snapshot from three minutes earlier.

The parser's diagnostics were also being swallowed. `lp_compose` is
called inside `$( )`, so anything it echoed went into a captured
subshell and reached neither the console nor the log - the parser could
run, fail, and leave no trace. `lp_note()` writes to the log file and
`/dev/console` directly, which are file descriptors rather than captured
stdout, and now records the metadata magic, every partition name walked,
the extent chosen, and the ext4 magic at the predicted offset *before*
the mount is attempted.

A mount failure also arms the hand-off by itself, without the `RD01`
flag: the boot writes its log and returns to the download port, so a
failed boot reports without anyone standing over the phone.

#### What the rings turn out to hold

The rings are not emptied by a reboot, so the first thing the test
initramfs prints after a flash is the console of the system that ran
before it. On the handset that was the stock Android, and its log ended
with a soft lockup in the Broadcom WiFi driver:

```
INFO: task kworker/u16:2 blocked for more than 120 seconds.
  bcmdhd_h2d_block_tmo+0x14/0x40
  mtd_blktrans_erase+0x40/0x60
  mtd_erase+0x50/0x60
```

That trace is not ours, and it is worth being precise about why, because
the version string in the middle of it is ours: the ramoops console is
one ring in DRAM, and the new kernel keeps appending where the old one
stopped, so the two logs end up in one continuous buffer and are read
back as one file.

The driver itself is not in this kernel at all. The stock kernel has
`CONFIG_BCM4375=y` and ships `bcmdhd_101_16`; this tree has neither the
symbol nor the source (`brcmfmac` is off, and `bcmdhd_h2d_block_tmo`,
`hci_bdwrite` and `ptko` appear nowhere in it), and the test initramfs
ships three modules: `dm-crypt`, `ttynull` and `efivarfs`.

So the way to read the console of a previous boot is the way the rings
are meant to be read, and the noise in it belongs to whoever ran before
us.

### Getting back without a person

The Exynos 9820 device tree carries a reboot-mode node (`exynos9820.dtsi`,
offset `0x080c` in the PMU system controller) with the four magics the
bootloader understands: `mode-download`, `mode-charging`, `mode-recovery`
and `mode-bootloader`. `CONFIG_SYSCON_REBOOT_MODE=y` is in the base
configuration, and the driver publishes the modes it found at
`/sys/class/reboot-mode/syscon-reboot-mode/reboot_modes`. The attribute
is called `reboot_modes`, not `modes` — see
`Documentation/ABI/testing/sysfs-class-reboot-mode-reboot_modes` — and
the class device is named after the driver.

The register is written by the reboot notifier, so a running kernel can
hand the phone over:

```sh
reboot recovery   # boot recovery - what has adb
reboot download   # back to the download port for Odin
```

The command string is looked up in the device tree, no sysfs write is
needed, and no human has to hold a key combination. A warm reboot keeps
the ramoops rings alive, so this is also the way to collect the previous
boot's console log without power cycling the handset.

#### The reboot magics are not what they look like

`reboot download` from a shell does not work: BusyBox's `reboot` applet
calls `reboot(RB_AUTOBOOT)`, which reaches `kernel_restart()` with no
command string at all, so the notifier looks for "normal" and writes
nothing. Only `LINUX_REBOOT_CMD_RESTART2` carries a string, so the
hand-off uses `scripts/reboot-cmd`, a freestanding helper that raises
that one syscall.

The helper has to get the magics right, and the second one is not
symmetric with the first:

```c
#define LINUX_REBOOT_MAGIC1  0xfee1dead    /* 4294961197 */
#define LINUX_REBOOT_MAGIC2  672274793     /* 0x28121969  */
```

`include/uapi/linux/reboot.h` gives `LINUX_REBOOT_MAGIC2` as `672274793`.
Passing `0xfee1dead` for it — the obvious guess, since that is what
magic1 is — makes the kernel return `-EINVAL` before it ever looks at
the command string, so the reboot never happens. The kernel accepts
`LINUX_REBOOT_MAGIC2` plus the three architecture variants
`MAGIC2A`/`MAGIC2B`/`MAGIC2C` and nothing else.

A refused syscall is invisible if the helper does not say so: the old
helper swallowed the return value and exited, so the console showed a
hand-off that was armed and then failed, with no reason. The helper now
prints the errno on the console and leaves a non-zero exit code, and the
init script reports it as `HANDOFF_FAILED rc=<n>`.

#### What the host sees at each stage

The three states of the handset are told apart by what appears on the
USB bus:

| The host sees | What it means |
| --- | --- |
| `SAMSUNG Mobile USB Modem` on a COM port | the phone is in the download port |
| `SAMSUNG Android ADB Interface` | a rooted Android is running, `adb` works |
| `VID_04E8&PID_6860`, two COM ports | the mainline kernel's CDC-ACM gadget |
| nothing at all | the mainline kernel is running, and the gadget is not |

```sh
Get-CimInstance Win32_SerialPort | Select-Object DeviceID,Name
#   DeviceID Name
#   -------- ----
#   COM5     SAMSUNG Mobile USB Modem
```

There is a faster way into the download port when a rooted Android is
running: `adb shell reboot download` reaches the same bootloader
decision without any of this machinery, and it is a good way to prove
that the hardware and the bootloader do what the device tree says they
do. Once the gadget works, `reboot download` from the USB shell does
the same thing, so the loop needs no hands at all.

## 7. Rollback

If the test image does not come up, flash the known-good boot image back
to the same AP slot. Its hash is pinned in
[`device-data/boot-partition-sha.txt`](../device-data/boot-partition-sha.txt)
and the partition images are listed in
[`device-data/README.md`](../device-data/README.md); package it with the
same script and flash it like any other AP archive.

With a rooted Android running, the partition can be restored without any
of that: pull `boot` once while the phone is healthy, push it back from
`adb` if a test boot leaves the phone somewhere awkward, then `adb
reboot`. That is the shortest loop for kernel work, and it needs
`adb root` — in recovery `adbd` is already root, in Android it is not.

## 8. Booting a real ROM on this kernel

Everything up to here proves the kernel runs. Booting *into* a ROM is a
different question, and the answer depends on what is on storage, not on
the kernel. Read off a live handset (LineageOS 23, Android 16):

| Partition | `by-name` target | Content |
| --- | --- | --- |
| `sda25` | `system` | the **super container**: LP metadata at byte 12288, slices from sector 2048 |
| `sda26` | `vendor` | `ext4`, `LABEL="vendor"`, mounted — and an erofs slice inside the container |
| `sda27` | `product` | `ext4`, `LABEL="product"`, mounted |
| `sda29` | `omr` | `ext4`, mounted at `/metadata` |
| — | `super` | **no such link exists**; the container is reached as `sda25` |

There is no separate `system` block device. `sda25` is a super container
whose LP metadata describes five logical partitions, and `system` is the
first of them at sector 2048. This was established by reading the
metadata with our own kernel (magic `1095520304` at byte 12288, version
10, five partitions of 52 bytes, five extents of 24), not by guessing at
byte offsets.

On the live ROM the root is `/dev/block/dm-0`, `dm/name` is `system`,
and it is an ext4 filesystem with `block_size` 4096, `block_count`
274932 and its superblock magic `53ef` at `+1080` — that is, the same
slice stage 1 mounts, reached through device mapper instead of a loop
device. So `dm-0` is that slice, and `/system` is a directory on it, not
a separate partition.

That question used to be open, because it needs a read only the kernel
can make: every `dd` of `sda25` from the running ROM returns an I/O
error and prints uninitialised buffer content, which is how a first
attempt at this produced a plausible-looking but wrong offset for
`vendor`. It is settled now — the metadata is read by our own kernel
during stage 1, and the five slices and their types are measured above.

The kernel side is ready for whatever is there:

| Needed to mount an Android root | Config |
| --- | --- |
| UFS host controller and PHY | `SCSI_UFSHCD`, `SCSI_UFS_EXYNOS`, `PHY_SAMSUNG_UFS` |
| ext4 and f2fs | `EXT4_FS`, `F2FS_FS`, `F2FS_FS_COMPRESSION` |
| dm-linear for super, dm-verity | `BLK_DEV_DM`, `DM_VERITY` |
| fscrypt, inlinecrypt | `FS_ENCRYPTION`, `CRYPTO_XTS` |

What used to be missing was a hand-over. The test initramfs mounted
`/proc`, `/sys`, the gadget and a shell, then looped `ALIVE` forever. It
now has a stage 1:

### The stage-1 hand-over

After the USB summary, before the heartbeat, the init looks for a ROM.
The test is a real `init` in the image — a bootable Android root cannot
boot without it, and everything else is downstream of it.

The search order is the part that matters, because the naive version is
dangerous. `dm-0` on this handset is the ROM's own root and `dm-41` is
`/data`; both mount perfectly and one of them is `/data`. So a device is
never chosen by number:

1. a `dm-*` device whose `dm/name` is `system` — the bootloader's own
   label for what it composed, which is how a ROM usually arrives;
2. `/dev/block/by-name/system`, then `/dev/disk/by-partlabel/system`;
3. `/dev/sda25`, the partition the bootloader admits it writes to.

Then the filesystem type: `ext4`, `erofs`, `f2fs`, in that order.

`erofs` belongs in that list, and a previous revision removed it for the
wrong reason. The reasoning then was that LineageOS 23.2's
`android_system_core/fs_mgr/fs_mgr.cpp` recognises only `"ext4"` and
`"f2fs"`, so an image this ROM cannot mount itself is not an image it
ships. That is true of *physical* partitions, and it is why `fs_mgr` is
irrelevant here: `vendor` on this phone is a logical partition inside
`super`, mounted by stage 1 before any `fs_mgr` exists. Measured on the
live ROM by loop-mounting each slice at its metadata extent:

```
system      1048576   ext4     adb_keys apex bin
vendor      1145315328  erofs   bin build.prop etc      <- magic e2e1f5e0 at +1024
product     1339514880  ext4    app bin etc
odm         3879829504  ext4    etc lost+found
system_ext  3880878080  ext4    app bin etc
```

So four are ext4 and one is erofs, and no single order avoids a failed
attempt. Trying all three is the honest approach: the failed attempts
cost a statfs each and the filesystem that matches says so itself.
`CONFIG_EROFS_FS=y` is already in
`arch/arm64/configs/exynos9820-beyond2lte-android_defconfig`, so the
kernel can honour it.

If it mounts and the image carries an `init`, stage 1 mounts `vendor`,
`product`, `odm` and `system_ext` the same way - each from its own
extent in the metadata - and then hands the whole thing over with
`switch_root`. `switch_root`, not a plain `exec`, and the difference is
the bug that cost build 257.

**The image is the filesystem root.** It is a system-as-root tree, and
its links are absolute:

```
/init          -> /system/bin/init     16 bytes
/bin           -> /system/bin          absolute symlink
/system/bin/init                       2700336 bytes
```

Mounted at `/system` - which is what stage 1 used to do - both links
point back into the mountpoint they sit inside. The mount itself
succeeds, the superblock is valid, and yet `ls /system` is empty and
every absolute path resolves to nothing, because the kernel follows
`/system/bin` to `/system/bin`, which is inside the same mount, and so
on. That is why an earlier build mounted the right slice of the right
container and then reported "no /system/bin/init". The mount was never
the problem; the mountpoint was.

So the image is mounted at `/rom` and becomes `/` through `switch_root`,
exactly what the live ROM does with the same image. The absolute links
then mean what they were written to mean, `/system/lib64` is the image's
own `system/lib64`, and the bind-mount scaffolding that existed only to
paper over the wrong mountpoint is gone. `switch_root` discards the
initramfs and `exec`s, so from that moment the kernel has one PID 1 and
it is the ROM's.

#### What the first Android boot proved, and where it stopped

That hand-over works. On the first boot after it went in, the console
showed LineageOS 23.2's own `init` running on this kernel:

```
init: Parsing file /system/etc/init/hw/init.rc...
libfs_mgr: Created logical partition system  on device /dev/block/dm-0
libfs_mgr: __mount(source=/dev/block/dm-0,target=/system,type=ext4)=0
libfs_mgr: __mount(source=/dev/block/dm-1,target=/vendor,type=erofs)=0
libfs_mgr: __mount(source=/dev/block/dm-2,target=/product,type=ext4)=0
libfs_mgr: __mount(source=/dev/block/dm-3,target=/odm,type=ext4)=0
libfs_mgr: __mount(source=/dev/block/dm-4,target=/system_ext,type=ext4)=0
init: processing action (post-fs-data)...
```

`fs_mgr` composed all five logical partitions from the super metadata
itself and mounted every one, including the erofs `vendor` - which is
the strongest evidence that `ext4`, `erofs` and `dm-linear` are all
correct in this kernel.

It then stopped, for a reason that had nothing to do with the
filesystems:

```
libfs_mgr: Skipping '/dev/block/platform/13d60000.ufs/by-name/userdata'
init: mkdir /data/ssh ... failed: Read-only file system
init: Service bpfloader ... failed, shutting down system
init: reboot,netbpfload-missing
```

Android names *physical* partitions through
`/dev/block/platform/<host>/by-name/<label>`, and that directory is
built by `ueventd` from the device tree's `firmware/android/fstab`
node. This kernel's DTS has no such node - see the note in
`exynos9820-beyond0lte.dts` - so `ueventd` coldbooted, found nothing to
name, and `/data`, `/metadata`, `/cache`, `/efs` and `/sec_efs` were all
missing. `/data` then came up read-only, and `bpfloader`, which carries
`reboot_on_failure`, took the phone down.

Stage 1 now builds that directory itself, from each device's `PARTNAME`
and, where the kernel publishes none, straight from the GUID partition
table on the medium. `/dev` is devtmpfs, which is one shared tree, so
the links survive `init` mounting devtmpfs again.

If anything is wrong it stays in the shell and says why, on the console
and on every heartbeat:

| Marker | Meaning |
| --- | --- |
| `MARKER: STAGE1_EXEC` | stage 1 found a ROM and handed the boot to it |
| `MARKER: STAGE1_SHELL: <why>` | it did not, and this is the reason |

The rest of the choreography, for reading a serial log without the
source open:

| Marker | Meaning |
| --- | --- |
| `MARKER: INIT_START` | first write; the kernel ran our `/init` at all |
| `MARKER: INIT_COMPLETE` | the bring-up stages finished in order |
| `MARKER: PSTORE_DUMPED` | the previous boot's pstore files have been dumped to the console — what follows is what the last crash said |
| `MARKER: USBGADGET_READY` | the CDC-ACM gadget came up, so the phone can be logged from without the serial pads |
| `MARKER: HANDOFF_DOWNLOAD` | the boot sat in the shell for the whole window, so it is returning to the download port rather than resetting. Last marker before the host waits |

The reason is the useful half. "no system partition to mount" and
`/dev/block/dm-3 did not mount as erofs, ext4 or f2fs` are different
jobs — the first means no ROM is installed, the second means one is and
stage 1 cannot reach it. QEMU has no ROM, so the CI gate asserts the
shell marker and the *absence* of the exec marker.

For the record, two things stand in the way of a daily-driver boot even
when stage 1 hands over:

- **`/data` is file-based encrypted** (`ro.crypto.type=file`). The keys
  are unwrapped by Android's `init` from `/metadata`, so a BusyBox init
  cannot mount it, and nothing short of the real `init` gets user data.
- **`/system` may be erofs or ext4.** `vendor/etc/fstab*` lists both for
  every dynamic partition, so a stage-1 mount has to try both.

And one gap in the hand-off itself, recorded here because it is the next
thing after `root=` and it is a property problem, not a command-line one.
`init` does not read `/proc/cmdline` for properties; it imports them from
`/system/etc/prop.default`, and **this ROM does not ship that file**. So
the `androidboot.*` words our device tree and `boot.img` header carry
reach only what reads the command line directly - the kernel, and
`fs_mgr`'s own first-stage mount. They do not become `ro.boot.*`.

Two consequences, measured rather than assumed:

- `ro.hardware` stays empty, so `import /init.${ro.hardware}.rc` in
  `init.rc` expands to a path that does not exist. **Harmless here**: this
  ROM ships no `init.exynos9820.rc` either, so the import was always a
  no-op. Worth knowing before "fixing" it.
- `ro.boot.boot_devices` is never set, and first-stage mount resolves
  partitions through `/dev/block/bootdevice/by-name`, a symlink S-Boot
  leaves behind and we do not. Stage 1 recreates it from
  `androidboot.boot_devices`, accepting either spelling
  (`13d60000.ufs` or the device-tree path `soc@0/13d60000.ufs`).

### What reading the raw partitions does not tell you

`dd` from `/dev/block/sdaN` under the running ROM returns zeros for
partitions that demonstrably hold live filesystems — `sda26` (mounted,
`LABEL="vendor"`) reads as zeros exactly like `sda25`. So a zero read
proves nothing about content, and "the `system` partition is
unformatted" was wrong when it was read that way.

What can be relied on is the bootloader's own command line, which is
what recovery reads when you tap *Install update*:

```
root=/dev/sda25  root=PARTUUID=52444E41-494F-2044-7379-7374656D0000
```

Tell-tale is the second word: `52444E41-494F-2044-7379-7374656D0000`
spells `RDAN-IO-D-sy-stem` in ASCII, so that UUID *is* the partition
labelled `system`. The bootloader points the ROM install at `sda25`,
which leaves no doubt that `sda25` is where a ROM's `/system` belongs.
Its size — 11,673,600 sectors, about 5.6 GiB — is plausible for a
system image, and far too large for `dm-0`'s 2,234,896 sectors.

Why a raw read comes back zero is not established; the UFS host hands
out a wrapped block device and the ROM's mount path does not go through
it unmediated. Treat raw block reads on this device as unreliable and
mount, rather than `dd`, when the question is what is in a partition.

## Traps, from the first attempt

The previous kernel series failed on the phone several times. Each cause is
already handled in this tree, and each is worth remembering:

- **`/dev/kmsg` does not exist until something mounts `devtmpfs`.** The
  initramfs mounts `/proc` and `/dev` before it writes anything, and its
  first line lands in `/dev/console` rather than in `/dev/kmsg`.
- **`console=tty0` writes do not reach printk** when no framebuffer is
  behind the VT. The bring-up code logs to both channels on purpose.
- **`/dev/kmsg` rate-limits and rejects multi-line writes.** One marker
  per write, no newlines inside.
- **S-Boot arms a multistage cluster watchdog.** `s3c2410_wdt.tmr_atboot=0`
  lets the mainline driver stop it, and the initramfs feeds it anyway.
  Without a petter the SoC resets about half a minute into every boot,
  which looks like a hang and is not one.
- **The microSD host hangs during probe** on this board. The device tree
  has no SD host node at all, so the driver never runs.
- **DECON and fbcon are a bad combination during early boot.** The display
  handover stays off for the first boot; the panel driver comes later.
- **The bootloader replaces the device tree's bootargs.** S-Boot builds
  the kernel's command line from the boot image header and writes it over
  `chosen/bootargs`, so diagnostics that live only in the device tree are
  gone by the time the kernel reads it. This bit only once the header
  started carrying `root=`: the device tree alone could not have booted
  anything, because the boot image's line never named a root. The
  console, the log level, the panic timeout, the watchdog stop *and*
  `root=/dev/sda25 rootwait` therefore live in
  `scripts/package-boot-img.py`, with the device tree keeping a matching
  copy for the path where the header line is not used. Two copies is a
  liability, so they are kept identical on purpose and neither is
  decorative.
- **The UFS host enumerates as `sd*`, not `mmcblk*`.** Scans for a
  partition by `mmcblk*pN` find nothing on this SoC. The scratch
  partition is resolved through `/dev/block/by-name/dqmdbg` first for
  that reason, with a `sd*` fallback for the old naming.
- **A flag left armed turns every boot into a download-port boot.** The
  `RD01` report flag in `dqmdbg` used to be cleared only on the hand-off
  path, so a boot that died anywhere else left it set and the *next*
  boot left the USB bus on its own. It is now read and cleared at the
  top of the init, before anything can fail.
- **A diagnostic printed inside `$( )` reaches nobody.** `lp_compose`
  runs in a command substitution, so every `echo` it made was captured
  and thrown away with the subshell. A parser that failed correctly
  still left no evidence on the console or in the log. Diagnostics now
  write to the log file and `/dev/console` through `lp_note`, which are
  descriptors rather than captured stdout.
- **Writing the log before the mount writes a log about nothing.** The
  log block ran ahead of the mount, so `dqmdbg` could never hold the
  mount result and the return-to-download flag could never be armed by
  it. The mount is attempted first, then `log_to_host()` runs.

The full record of those attempts is in
[`docs/history/first-attempt.md`](history/first-attempt.md).
