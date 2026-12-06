# Samsung Galaxy S10+ (Exynos 9820 / beyond2lte) Mainline Linux 7.2 Kernel for Android 16

Booting an unmodified Android 16 custom ROM (Project Infinity X) on the Samsung Galaxy S10+ (SM-G975F, Exynos 9820, `beyond2lte`) using a 100% mainline Linux 7.2-rc2 kernel, custom U-Boot multi-boot with safe one-shot DSU, open-source Mesa 26.3.1 Panfrost / PanVK Mali-G76 GPU drivers, mainline V4L2 MFC hardware video decoding, zero-copy Exynos 9820 DECON KMS, true Suspend-to-RAM (`SYS_SLEEP`), and full Broadcom BCM4375 Wi-Fi 6.

## Highlights

- **Bootloader (Custom U-Boot + Safe One-Shot DSU Multi-Boot):** Custom Exynos 9820 U-Boot packaged into `/dev/block/by-name/boot` with an embedded 1000x800 AMOLED splash logo, large `32x64` centered boot menu, 10-second auto-boot to Normal Boot, Recovery/Download/PowerOff entries, backup kernel fallback (`/cache/boot/Image.bak`), and a static pre-`/init` wrapper (`android/tools/preinit_dsu.c`) ensuring DSU boots are strictly one-shot and never lock out the main ROM
- **Kernel:** Mainline Linux 7.2-rc2 (`aarch64`, built with LLVM/Clang) + **KernelSU Next v3.4.2** (UAPI 5, working manager + root) + `CONFIG_DM_SNAPSHOT=y` (DSU support)
- **Android 16 ROM:** Boots the real encrypted `/data` partition (`fscrypt` + `dm-default-key` + TEEGRIS `tzdev` + UFS `scsi_srpmb`) without modifying `/system` or `/vendor` permanently (all Mesa/HWC/gralloc/codec/firmware overrides live in a read-only RAM `overlayfs` from `/cache/mainline-gpu`)
- **Display (Zero-Copy 60 Hz KMS + Brightness):** Native `exynos9820-decon-kms` handover driver (`1440x3040 @ 60 Hz`) scanning out directly through `SysMMU_DPUD0` with hardware TE vblank interrupts (`GIC SPI 183`), PSR, hardware R/B channel swap in GF0 IDMA, and S6E3HA9 DSIM0 brightness (`0xB1` AOR) + `DISPLAY_OFF`/`DISPLAY_ON` DPMS
- **Audio (Stereo Speakers):** Firmware-less Exynos 9820 `ABOX` (`exynos9820-abox`), Cirrus Logic Madera `CS47L93` codec, dual `CS35L40` speaker amplifiers (`S32_LE` TDM slot width fix), `pd_aud` TZPC SMC restore, `CLKOUT0` 26 MHz MCLK, and a minimal open-source Android Primary Audio HAL (`android/audio_hw_exynos9820.c`)
- **Hardware Video Decoding (MFC v13 + Mainline V4L2 OMX HAL):** Mainline `s5p-mfc` v13 (`188d0000.video-codec`) with `CMU_MFC` runtime PM, dual `sysmmu_mfc0`/`sysmmu_mfc1` IOMMUs, `pd_mfc` TZPC SMC restore, and `allow_cache_hints` CPU-cached (`V4L2_MEMORY_FLAG_NON_COHERENT`) capture buffers, paired with our open-source mainline V4L2 stateful M2M decoder HAL (`android/exynos_v4l2_omx.cpp` + `android/overlay-configs/media_codecs.xml`) and 32-bit/64-bit `minigbm` NV12 DMABUF support for H.264, HEVC, VP8, and VP9 hardware decoding on `/dev/video0`
- **Ultrasonic In-Display Fingerprint (`qbt2000`):** Qualcomm QBT2000 driver ported to Linux 7.2 (`drivers/fingerprint/`) with Secure-World `SPI1` (`PERIC0 USI00`) clocks, TEEgris (`tzdev`) trustlet integration, and `s6sy761` touchscreen FOD trigger bridge (full enrollment and unlock working)
- **Haptics, Power & Thermal:** Custom open-source AIDL v2 Vibrator HAL (`android/vibrator_mainline.c`) driving `max77693-haptic` (`EV_FF` / `FF_RUMBLE`), plus mainline `powerhint.json` (CPU + Panfrost devfreq boost) and `thermal_info_config.json` (6 live thermal zones)
- **GPU (OpenGL ES 3.1 + Vulkan 1.3):**
  - Non-coherent Exynos 9820 Mali-G76 Panfrost kernel support (AArch64 stage-1 page tables + `GPU_COHERENCY_ENABLE` non-coherent programming after reset, 0 GPU faults)
  - Full vendor Mali-G76 DVFS scaling (`156 MHz` to `702 MHz`) via ACPM IPC
  - Mesa 26.3.1 Panfrost OpenGL ES 3.1 + **PanVK Vulkan 1.3** (`vulkan.mali.so`) + `drm_hwcomposer` (HWC3) + 32-bit/64-bit `minigbm` (`BO_USE_SCANOUT` on NV12)
- **Power Management (True Exynos 9820 S2R / `SYS_SLEEP` + S2idle):** Full AP SoC + MIF DRAM self-refresh deep sleep (`exynos9820-sleep`, verified 1,927+ consecutive cycles) with EL3 TZPC SMC save/restore (`D_TZPC_DPU` / `D_TZPC_G3D`), `exynos9820-decon-kms` S-Boot pipeline snapshot & cold-restore across `APSOC down`, `exynos9820-abox` `CMU_AUD` Q-channel save, UFS `UFS_PM_LVL_5` fast ~330 ms resume, `pinctrl-exynos` `0x80` analog delay filter fix, `pmucal_lpm_init` CMU handshakes, `pinctrl_alive` EINT-abort during cache clean, `EINT_GPA0_7_WLAN_HOST_WAKE` unmasked in `PMU_EINT_WAKEUP_MASK`, and `KEY_POWER` 2.5s settle guard
- **Bluetooth (`BCM4375B1`):** Mainline `hci_bcm` over `PERIC1` `usi_uart_bt` (`serial1`, `3 Mbps`) loading Murata B1 `BCM4362A2.hcd` + lightweight open-source `HCI_CHANNEL_USER` `libbt-vendor.so` bridge (`android/bt_vendor_mainline.c`) for Android 16
- **Sensors (`BCM4775` Sensor Hub):** Mainline `bcm4775-shub` IIO driver over `PERIC1` `spi17` (`USI16`) + standalone open-source Android AIDL v3 `ISensors` HAL (`android/sensors_mainline.cpp`) providing Accelerometer (Auto-Rotate), Ambient Light (Auto-Brightness), Proximity, and Compass Heading
- **Wi-Fi 6 (802.11ax):** Broadcom BCM4375 (`14e4:4475`) over Exynos 9820 PCIe Gen1 x1 + DWC MSI + `brcmfmac` (rev7 IPC `host_cap` negotiation, `ringupd` skip, D2H XOR sync, DMA barriers, 128-byte random seed, PCIe ASPM L1 disabled, **5-10 ms warm resume across `SYS_SLEEP`** with `WL_REG_ON` kept high, `PCI_D0`/BAR0/BAR2/MSI restore after `PERST#`, OOB `WLAN_HOST_WAKE` `gpa0:7` wakeups, and automatic cold-reset fallback)
- **CPU & RAM:** All 8 CPU cores online (4x Cortex-A55 @ 1.95 GHz, 2x Cortex-A75 @ 2.31 GHz, 2x Exynos M4 @ 2.53 GHz) and full 8 GB RAM (`7.4 GB` usable) with Samsung `debug_snapshot` and `ect` memory carveouts properly reserved
- **Touch, USB-PD Fast Charging & OTG:** Samsung `s6sy761` touchscreen (batched `input_sync()`, reliable I2C probe retry, clean S2idle/S2R resume) and Maxim `max77705-usbc` Type-C/PD controller (`9V` USB-PD fast charging, AICL floor-bug fix, Qi wireless charging ramp, and `usb-role-switch` for hot-replug ADB + USB OTG host mode)

## Current Status

| Subsystem | Status | Notes |
|---|---|---|
| Boot / Encrypted `/data` | Working | `tzdev` + `dm-default-key` + `fscrypt` + `scsi_srpmb` |
| U-Boot + Safe One-Shot DSU | Working | Custom AMOLED splash, `32x64` menu, 10s auto-boot, one-shot DSU wrapper |
| Display (`exynos9820-decon-kms`) | Working | Zero-copy 1440x3040 60 Hz hardware TE VSYNC |
| GPU (Panfrost GLES 3.1 + PanVK 1.3) | Working | Mesa 26.3.1, 156 to 702 MHz DVFS, 0 GPU faults |
| Wi-Fi 6 (`BCM4375` / `brcmfmac`) | Working | 5 GHz 802.11ax, ASPM L1 disabled, 5-10 ms warm resume across `SYS_SLEEP` (`WLAN_HOST_WAKE` `gpa0:7`, 0 reloads) |
| Touchscreen (`s6sy761`) | Working | Smooth multitouch, reliable boot probe |
| All 8 CPU Cores + 8 GB RAM | Working | Exynos M4 cores active, reserved memory fixed |
| USB-PD Fast Charging & Hot-Replug ADB (`max77705-usbc`) | Working | 9V USB-PD contract negotiation, AICL fix, Qi ramp, and `usb-role-switch` (ADB + OTG) |
| Display Brightness & Screen Off (S6E3HA9) | Working | DSIM0 `0xB1` AOR dimming + `0x28`/`0x29` DPMS |
| Stereo Speaker Audio (`ABOX` + `CS35L40`) | Working | `hw:0,1` 48 kHz stereo `S32_LE` + custom Android Audio HAL |
| Hardware Video Decoding (`s5p-mfc` v13) | Working | `/dev/video0` + cached capture buffers (`allow_cache_hints`) + open-source `exynos_v4l2_omx.cpp` HAL (H.264/HEVC/VP8/VP9 -> NV12 DMABUF) + 32/64-bit `minigbm` |
| Ultrasonic Fingerprint (`qbt2000`) | Working | Full enrollment & unlock via TEEgris + `s6sy761` FOD bridge |
| Vibrator / Haptics (`max77693-haptic`) | Working | Custom AIDL v2 `IVibrator` HAL (`EV_FF` / `FF_RUMBLE`) |
| Power & Thermal HALs | Working | Mainline CPU/Panfrost `powerhint.json` + 6 live thermal zones |
| Suspend-to-RAM (`SYS_SLEEP` / `deep`) | Working | Full `APSOC` + `MIF` DRAM self-refresh (560 overnight cycles), DECON cold-restore, UFS `UFS_PM_LVL_5`, `WL_REG_ON` power-cycle, rapid lock/wake hardened |
| S2idle Sleep (`WFI-s2idle` + Wi-Fi `host_wake`) | Working | Optional instant-wake fallback (`exynos9820_sleep.mode=0`) with Wi-Fi `PM_MAX` and `gpa0:7` wake |
| Bluetooth (`BCM4375B1`) | Working | `hci_bcm` `3 Mbps` + custom `HCI_CHANNEL_USER` `libbt-vendor.so` bridge |
| Sensors (`BCM4775` IIO Hub) | Working | Accelerometer (Auto-Rotate), Light, Proximity, Compass via custom AIDL v3 `ISensors` HAL |
| KernelSU Next (`v3.4.2`) + DSU | Working | UAPI 5 + `__sys_setresuid` hook + `CONFIG_DM_SNAPSHOT=y` |
| Camera, RIL, AOD / DT2W | TODO | Planned next milestones |

## How It Works (Why `/system` and `/vendor` Stay Untouched)

Stock Samsung Android 16 ROMs ship with proprietary Mali Bifrost (`libGLES_mali.so`), Exynos HWC, Exynos OMX, and vendor kernel expectations. Instead of rebuilding the entire ROM, this port:

1. Boots custom **U-Boot** from `/dev/block/by-name/boot`, which loads `/cache/boot/{Image,exynos9820-beyond2lte.dtb,ramdisk.cpio.gz}` (or `/cache/boot/Image.bak` as fallback).
2. Mounts a small RAM `overlayfs` over `/vendor` from `/cache/mainline-gpu` containing open-source Mesa 26.3.1 (Panfrost GLES + PanVK Vulkan 1.3), `drm_hwcomposer` (HWC3), 32-bit/64-bit `minigbm` gralloc, custom Primary Audio / Vibrator / Sensors / BT / V4L2 MFC OMX HALs, and Broadcom `brcmfmac` firmware symlinks.
3. Keeps `/system`, `/vendor`, and `/data` intact so you can switch back to a stock/LineageOS boot image at any time.

## Repository Layout

- `arch/`, `drivers/`, `kernel/`: Mainline Linux 7.2-rc2 kernel tree with Exynos 9820 Android bring-up patches
- `android/`: Standalone open-source Android 16 HALs (`audio_hw_exynos9820.c`, `bt_vendor_mainline.c`, `vibrator_mainline.c`, `sensors_mainline.cpp`, `exynos_v4l2_omx.cpp`), `overlay-configs/`, and `tools/preinit_dsu.c`

## Credits

Built on top of the Exynos 9820 mainline Linux community work:

- [chiffathefox/exynos-9820-mainline-linux](https://github.com/chiffathefox/exynos-9820-mainline-linux) (Exynos 9820 mainline kernel & U-Boot base)
- [tannerbruhn/exynos-9820-mainline-linux](https://github.com/tannerbruhn/exynos-9820-mainline-linux) (BCM4375 `brcmfmac` PCIe IPC fixes, GPU OPP table, and reserved memory findings)
- [omnipha/linux-samsung-s10-exynos9820](https://github.com/omnipha/linux-samsung-s10-exynos9820) (Gregor Sprint's non-coherent Exynos 9820 Mali-G76 Panfrost patch and `debug_snapshot`/`ect` memory reservations)
- [pulpoff/linux-beyond0lte](https://github.com/pulpoff/linux-beyond0lte) (`exynos9820-decon-kms` zero-copy handover KMS and `SysMMU_DPUD0` DT version support)
- Mesa Panfrost / PanVK, `drm_hwcomposer`, `minigbm`, U-Boot, and KernelSU Next

## Keywords

Samsung Galaxy S10+, SM-G975F, beyond2lte, Exynos 9820, mainline Linux 7.2, Android 16, Project Infinity X, U-Boot, DSU multi-boot, Suspend-to-RAM, S2R, SYS_SLEEP, deep sleep, hardware video decoding, s5p-mfc, V4L2 M2M, OpenMAX, HEVC, H.264, VP9, Panfrost, PanVK, Vulkan 1.3, Mali-G76, Mesa 26, drm_hwcomposer, minigbm, exynos9820-decon-kms, exynos9820-sleep, UFS_PM_LVL_5, BCM4375, brcmfmac, Wi-Fi 6, Exynos M4, TEEGRIS, tzdev, dm-default-key, KernelSU Next, open source Android kernel.
