# DotKernel for Samsung Galaxy J7 Prime (SM-G610F)

LineageOS 18.1 kernel for `on7xelte` — Exynos7870, Linux 3.18.140, ARM64 —
built with the AOSP `aarch64-linux-android` GCC 4.9 toolchain.

| | |
|---|---|
| Version | `@KERNEL_RELEASE@` |
| Boot image | `@BOOTIMG_NAME@` |
| SHA-256 | `@SHA256@` |
| Source commit | `@KERNEL_COMMIT@` |
| KernelSU | `@KSU_COMMIT@` |
| Toolchain | @TOOLCHAIN_VERSION@ |
| Built | @BUILD_DATE@ UTC |

## Flash

1. Reboot into TWRP.
2. **Install → Install Image →** select `@BOOTIMG_NAME@` **→ Boot**.
3. Reboot to system.

Do not use Odin or an AnyKernel3 zip with this device. The file above is a
complete boot image, not a kernel zip. It keeps the stock ramdisk and the
DTBH table with one DTB per board revision.

## What's included

- **BakaSU** (KernelSU fork) with manual hooks:
  `CONFIG_KSU=y`, `CONFIG_KSU_MANUAL_HOOK=y`
- **Static SELinux symbol exports** — `CONFIG_KALLSYMS_ALL` is *not* set; the
  11 symbols BakaSU's manual hooks need are exported directly and checked at
  build time
- **The eBPF stack stays enabled** — the ROM runs AOSP's `bpfloader` and
  loads `netd.o`, and `netd` blocks until `bpf.progs_loaded` is set.
  Without `CONFIG_BPF_SYSCALL` the loader fails, the property is never set,
  netd blocks and the watchdog reboots the device into a bootloop
- **USB Audio Class 2.0 gadget (UAC2)** — `CONFIG_USB_F_UAC2=y`, usable
  through the configfs gadget (`configfs.o` is part of `libcomposite` in this
  tree). The legacy Android composite gadget stays enabled because the ROM's
  vendor init scripts configure MTP/adb/rndis via `/sys/class/android_usb`;
  the kernel lets configfs take the UDC from it and rebinds it on teardown
- **Hot-path debug overhead off** — `CONFIG_SCHED_DEBUG`,
  `CONFIG_SCHEDSTATS`, `CONFIG_DEBUG_UID_CPUTIME` and `CONFIG_SLUB_DEBUG`
  are not set
- **Reproducible builds** — the same source revision always produces the same
  binary, so a release can be verified by its hash

## Verify after boot

```bash
adb shell 'uname -a'
adb shell 'cat /sys/devices/system/cpu/cpu0/cpufreq/scaling_governor'
adb shell 'grep overlay /proc/filesystems'                             # nodev overlay
adb shell 'su -c id'                                                   # uid=0
```

## Rollback

Flash any earlier `DotKernel-*-boot.img` from a previous release via
TWRP → Install Image → Boot.

`SHA256SUMS` and the full `build.log` are attached to this release.
