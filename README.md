# DotKernel — Samsung Galaxy J7 Prime (SM-G610F)

LineageOS 18.1 kernel for the Galaxy J7 Prime / J7 Prime 2 (`on7xelte`):
Exynos 7870, Linux **3.18.140**, ARM64.

This repository holds the **build setup** only — the kernel source itself
lives in its own repository
([EXYNOS7870-Kernel-3.18](https://github.com/TheGreatestTech/EXYNOS7870-Kernel-3.18)),
and every push to its `main` branch triggers a new build and release here.

The output is a **flashable `boot.img`** — not a zip, not an AnyKernel3
package.  The stock ramdisk and the DTBH table (one DTB per board revision)
are preserved byte for byte; only the kernel payload and the DTB slots are
replaced.

## What is in this repository

```
.github/workflows/build-kernel.yml   CI: build on push, publish a release
scripts/build-kernel.sh              the build script (also usable locally)
scripts/make_bootimg.py              builds boot.img from the stock layout
scripts/check_bootimg.py             validates the result against the stock image
reference/boot.img                   stock boot.img, used as layout template
release-body.md                      template for the release notes
```

## Build with GitHub Actions

Push to `main` (or use **Actions → Build DotKernel → Run workflow**).

The build also runs **automatically every Sunday at 04:30 UTC (10:00 IST)**.
That weekly run is what picks up new BakaSU releases, so a fresh boot image
with the current KernelSU is always available.

The workflow:

1. checks out the kernel source and its BakaSU submodule,
2. updates **BakaSU to the tip of its upstream `main` branch** — a new
   KernelSU release is picked up automatically, without touching the kernel
   repository,
3. downloads and verifies the AOSP GCC 4.9 toolchain,
4. builds the kernel and assembles the boot image,
5. attaches `boot.img`, `SHA256SUMS` and `build.log` to a GitHub release
   tagged `DotKernel-<version>-<timestamp>`.

A specific kernel commit can be built from the workflow_dispatch menu
(`kernel_ref`).

The release notes and `build-info.txt` always state which BakaSU commit went
into the kernel (`ksu_commit=`), so a release can be traced even though the
submodule follows upstream.

Every run — push, schedule or manual — publishes a release and uploads the
build as an artifact. To change the weekly time, edit the `schedule:` entry
in `.github/workflows/build-kernel.yml` (it is UTC).

### What is cached

Everything that is downloaded is cached, so a run only pays for what actually
changed:

| Cache | Size | Key |
|---|---|---|
| `toolchains/gcc-4.9` | 74 MB | the expected compiler hash — a different toolchain can never be mixed up |
| `source/.git` | 192 MB | the kernel git objects, including the KernelSU submodule objects |
| `~/.cache/ccache` | 165 MB | kernel commit + BakaSU commit + toolchain hash |

The compiler cache is **restored before the build and saved after it**, so it
keeps growing instead of freezing on the first build. Only the git object
store is cached, never the working tree — the tree is checked out fresh on
every run, so a cached tree can never be stale.

A cold run (no caches) takes about 8 minutes; with warm caches the same
build finishes in roughly one to two minutes.  There is deliberately no
"free runner disk space" step: it deletes Docker images and the Android SDK
that this build never uses, and it costs more time than the build itself.

## Build locally

```sh
git clone --recurse-submodules https://github.com/TheGreatestTech/EXYNOS7870-Kernel-3.18.git source
# or, if the submodule does not come along:
git -C source submodule update --init --recursive

bash scripts/build-kernel.sh
```

The script downloads the toolchain into `toolchains/gcc-4.9` on first use.
Requirements: `make bc bison flex perl python3 cpio gzip xz` and a C
compiler; `ccache` is used automatically when it is installed.

Useful environment variables:

| Variable | Meaning |
|---|---|
| `SRC` | kernel source directory (default `source/`) |
| `OUT` | output directory (default `out/`) |
| `TC` | toolchain directory (default `toolchains/gcc-4.9`) |
| `JOBS` | parallel jobs (default `nproc`) |
| `BUILD_STAMP` | timestamp in the file name (default: now, UTC) |
| `SOURCE_DATE_EPOCH` | reproducible-build timestamp (default: kernel HEAD date) |
| `USE_CCACHE=0` | build without ccache |
| `UPDATE_KSU=0` | build with the KernelSU commit recorded in the kernel repo instead of the upstream tip |
| `KSU_BRANCH` | upstream KernelSU branch to track (default `main`) |

### KernelSU / BakaSU

KernelSU lives in the kernel tree as a git submodule.  By default every
build updates it to the tip of the upstream branch, so a new BakaSU release
is picked up without any action:

```
==> KernelSU: updating to the tip of main
  ok: KernelSU: 963810b7a144 (kernel: hook/arm32: fix KSU_PMD_TO_PHYS ...)
```

The commit that ended up in the kernel is written to `build-info.txt` as
`ksu_commit=` and shown in the release notes.  Set `UPDATE_KSU=0` to build
with the exact submodule commit that is recorded in the kernel repository
instead — fully pinned, at the cost of never picking up new upstream
commits.

The result lands in `out/`:

```
DotKernel-3.18.140-<timestamp>-boot.img
DotKernel-3.18.140-<timestamp>-boot.txt   (build info)
SHA256SUMS  build-info.txt  build.log  release-body.md  kernel.config
```

## Flash

1. Reboot into TWRP.
2. **Install → Install Image →** select the `boot.img` **→ Boot**.
3. Reboot to system.

Do not use Odin or an AnyKernel3 zip with this device.  Keep a backup of the
current boot partition before flashing.

## Verify after boot

```bash
adb shell 'uname -a'
adb shell 'cat /sys/devices/system/cpu/cpu0/cpufreq/scaling_governor'
adb shell 'grep overlay /proc/filesystems'                             # nodev overlay
adb shell 'su -c id'                                                   # uid=0
```

## What this kernel contains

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
  tree) by apps such as UsbAudioBridge. The legacy Android composite gadget
  stays enabled because the ROM's vendor init scripts configure
  MTP/adb/rndis via `/sys/class/android_usb`; the kernel lets configfs take
  the UDC when requested and rebinds the legacy gadget when the app turns
  UAC2 off
- **Hot-path debug overhead off** — `CONFIG_SCHED_DEBUG`,
  `CONFIG_SCHEDSTATS`, `CONFIG_DEBUG_UID_CPUTIME` and `CONFIG_SLUB_DEBUG`
  are not set
- **Reproducible builds** — the same source revision always produces the same
  binary, so a release can be verified by its hash

## Rollback

Flash any earlier `DotKernel-*-boot.img` from a previous release via
TWRP → Install Image → Boot.

## Known landmines

**Do not turn the eBPF stack off.**  The kernel tree carries a 5.4 eBPF
backport that was originally made for Android 12, and it looks like dead
weight on an Android 11 ROM — but it is not.  The ROM ships
`/system/etc/bpf/netd.o`, AOSP's `bpfloader` loads it at `post-fs-data`,
and the ROM's own init script says:

> netd will just block until bpfloader finishes and sets the
> `bpf.progs_loaded` property

With `CONFIG_BPF_SYSCALL` off, `bpf()` returns `ENOSYS`, the loader fails
with *"### CRITICAL FAILURE LOADING BPF PROGRAMS ###"*, the property is
never set, **netd blocks forever**, the watchdog fires and the device
reboots — Android starts, goes black and the phone restarts, over and
over.  The build checks require `CONFIG_BPF_SYSCALL`, `CONFIG_BPF_JIT`,
`CONFIG_CGROUP_BPF`, `CONFIG_NET_CLS_BPF` and `CONFIG_SOCK_CGROUP_DATA`
so this cannot happen again silently.

The ROM's `ro.kernel.ebpf.supported=false` in the vendor `build.prop` is a
red herring — the loader still runs and still has to set the property.

**The UDC is shared with the legacy `android_usb` gadget.**  The ROM's vendor
`init.samsungexynos7870.usb.rc` configures USB through
`/sys/class/android_usb/android0/*` and has no `sys.usb.config=none` handler,
so `CONFIG_USB_G_ANDROID=y` is required and `CONFIG_USB_CONFIGFS` stays off.
The legacy `android_usb` composite driver, however, claims UDC
`13600000.dwc3` for its whole lifetime, which made every configfs bind fail
with `-EBUSY`.

The kernel now carries a handoff: when a configfs gadget writes a UDC name
and the attach fails with `-EBUSY`, `configfs` calls
`android_usb_release_udc()`.  That disconnects the legacy composite and
unregisters its driver but keeps the legacy function devices and
`/sys/class/android_usb/android0/f_*` attributes alive.  When the ROM next
writes the legacy sysfs attributes (after the app disables UAC2),
`android_usb_ensure_bound()` re-probes the driver, reuses the existing
function devices (no second `register_filesystem`/`misc_register`) and keeps
the userspace-programmed manufacturer/product/serial strings.  The workflow
checks both helpers are present in the source tree.

**`/sys/kernel/debug` must stay available.**  The ROM's ramdisk `init`
writes to `/sys/kernel/debug/tracing/trace_marker`, so `CONFIG_DEBUG_FS`
has to remain enabled even though the scheduler debug options are off.
