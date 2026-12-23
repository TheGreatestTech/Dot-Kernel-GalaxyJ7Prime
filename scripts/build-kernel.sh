#!/usr/bin/env bash
# =============================================================================
#  DotKernel build - Samsung Galaxy J7 Prime (on7xelte / SM-G610F)
#  Kernel  : 3.18.140 (EXYNOS7870), arm64
#  ROM     : LineageOS 18.1 (Android 11)
#  Toolchain: AOSP GCC 4.9 (aarch64-linux-android)
#
#  Assumes the kernel source (including the BakaSU submodule) is checked out
#  at $SRC.  The GitHub workflow does that; locally, clone
#  EXYNOS7870-Kernel-3.18 into source/ first (see README.md).
#
#  Produces in $OUT:
#    DotKernel-<version>-<stamp>-boot.img   full boot image (TWRP: Install Image)
#    SHA256SUMS, build-info.txt, build.log, release-body.md, kernel.config
#    arch/arm64/boot/{Image,Image.gz,Image.gz-dtb} and the board DTBs
#
#  The output is a *boot image only*: no AnyKernel3, no zip.  The stock
#  boot.img in reference/ is used as the layout template - its header, its
#  ramdisk and its DTBH table are reproduced byte for byte, only the kernel
#  payload and the DTB slots are replaced.
# =============================================================================
set -Eeuo pipefail

ROOT="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." >/dev/null 2>&1 && pwd)"
SRC="${SRC:-$ROOT/source}"
OUT="${OUT:-$ROOT/out}"
TC="${TC:-$ROOT/toolchains/gcc-4.9}"
JOBS="${JOBS:-$(nproc 2>/dev/null || echo 4)}"
BUILD_STAMP="${BUILD_STAMP:-$(date -u +%Y%m%d-%H%M%S)}"

KERNEL_NAME="${KERNEL_NAME:-DotKernel}"
DEFCONFIG="${DEFCONFIG:-exynos7870-on7xelte_defconfig}"
CROSS_PREFIX="aarch64-linux-android-"

REFERENCE_BOOT="$ROOT/reference/boot.img"
MAKE_BOOTIMG="$ROOT/scripts/make_bootimg.py"
CHECK_BOOTIMG="$ROOT/scripts/check_bootimg.py"
RELEASE_TEMPLATE="$ROOT/release-body.md"

# Release suffix of the kernel itself (CONFIG_LOCALVERSION).  It is part of
# `uname -a`, but it is stripped from the *file name* so the project name does
# not appear twice: "DotKernel-3.18.140-<stamp>-boot.img".
RELEASE_SUFFIX="${RELEASE_SUFFIX:--DotKernel}"

# The stock boot.img carries a raw ARM64 Image in the kernel section and a
# separate "dt" section with a DTBH table (one slot per board revision).
# The boot loader of this device rejects a compressed kernel or a kernel with
# an appended DTB, so nothing else may be flashed.
TOOLCHAIN_URL="${TOOLCHAIN_URL:-https://codeload.github.com/LineageOS/android_prebuilts_gcc_linux-x86_aarch64_aarch64-linux-android-4.9/tar.gz/be79a1c2ee1ff7a110b653a682c236979539acd2}"

# All three paths have to be absolute.  kbuild resolves a relative O=
# against the *source* tree, so "make -C source O=out" writes the objects
# into source/out while the rest of this script reads out/ - the config
# would appear to be missing and the build would fail.
abspath() {
    case "$1" in
        /*) printf '%s\n' "$1" ;;
        *)  printf '%s\n' "$PWD/$1" ;;
    esac
}
SRC="$(abspath "$SRC")"
OUT="$(abspath "$OUT")"
TC="$(abspath "$TC")"

LOG="$OUT/build.log"
START="$(date +%s)"

export TZ="${TZ:-UTC}"
export ARCH=arm64
export SUBARCH=arm64
export CROSS_COMPILE="$TC/bin/$CROSS_PREFIX"
export PATH="$TC/bin:$PATH"
export KBUILD_BUILD_USER="${KBUILD_BUILD_USER:-thegreatesttech1}"
export KBUILD_BUILD_HOST="${KBUILD_BUILD_HOST:-github-actions}"
export KBUILD_BUILD_VERSION="${KBUILD_BUILD_VERSION:-1}"
# ANDROID_MAJOR_VERSION is an env-based Kconfig symbol (the Android version
# letter).  Several drivers gate their options on it, so it must be defined
# or those options are silently dropped.
export ANDROID_MAJOR_VERSION="${ANDROID_MAJOR_VERSION:-r}"
# scripts/setlocalversion appends a "+" to the release string when the
# LOCALVERSION environment variable is *unset* and the source tree is a
# dirty git repository.  Exporting it (even empty) suppresses that, so the
# release stays exactly "3.18.140-DotKernel".
export LOCALVERSION=""

mkdir -p "$OUT"
# Keep the complete console output in build.log as well as in the CI log.
exec > >(tee -a "$LOG") 2>&1

die()  { printf 'error: %s\n' "$*" >&2; exit 1; }
info() { printf '\n==> %s\n' "$*"; }
ok()   { printf '  ok: %s\n' "$*"; }

require_config() {
    grep -qx "$1" "$OUT/.config" || die "config: expected $1"
}
forbid_config() {
    if grep -qx "$1" "$OUT/.config"; then
        die "config: $1 must not be set"
    fi
}

# ---------------------------------------------------------------------------
# Toolchain
# ---------------------------------------------------------------------------
download_toolchain() {
    info "Downloading AOSP GCC 4.9 (aarch64-linux-android)"
    local tmp="$OUT/.toolchain-dl.tar.gz"
    rm -rf "$TC"
    mkdir -p "$TC"
    curl -fL --retry 3 --retry-all-errors --progress-bar \
        -o "$tmp" "$TOOLCHAIN_URL"
    # The archive has a single top level directory; strip it.
    tar -xzf "$tmp" -C "$TC" --strip-components=1
    rm -f "$tmp"
    # The AOSP toolchain ships a few wrapper scripts that expect to be run
    # from a fixed path.  Make sure the real compiler is executable.
    chmod +x "$TC/bin/"* 2>/dev/null || true
    find "$TC/libexec" -type f -exec chmod +x {} + 2>/dev/null || true
}

check_toolchain() {
    if [[ ! -x "$TC/bin/${CROSS_PREFIX}gcc" ]]; then
        download_toolchain
    fi
    [[ -x "$TC/bin/${CROSS_PREFIX}gcc" ]] \
        || die "toolchain missing: $TC/bin/${CROSS_PREFIX}gcc"

    # When the expected hash is known (the CI workflow exports it), verify
    # the compiler.  A changed toolchain silently changes every object, so
    # this has to fail loudly instead of producing an "unknown" kernel.
    if [[ -n "${TOOLCHAIN_GCC_SHA256:-}" ]]; then
        local actual
        actual=$(sha256sum "$TC/bin/${CROSS_PREFIX}gcc" | awk '{print $1}')
        [[ "$actual" == "$TOOLCHAIN_GCC_SHA256" ]] \
            || die "toolchain hash mismatch: expected $TOOLCHAIN_GCC_SHA256, got $actual"
        ok "toolchain verified"
    fi
}

# ---------------------------------------------------------------------------
# ccache
# ---------------------------------------------------------------------------
# ccache cannot be used via CROSS_COMPILE alone, because the kernel's build
# system also calls the assembler, the linker and the preprocessor directly.
# Instead a directory of small wrapper scripts is created and put first in
# PATH:
#
#   * the compiler wrappers exec "ccache <real compiler> $@", so every
#     cross compile goes through the cache;
#   * the remaining binutils wrappers exec the real tool directly, because
#     ccache only caches compiler runs and would only get in the way.
#
# IMPORTANT: CCACHE_CC / CCACHE_COMPILER must NOT be set here.  Those
# variables tell ccache which compiler to use and they *override* the
# compiler given on the command line.  Setting CCACHE_CC to the native gcc
# makes ccache compile every aarch64 source with the x86 gcc, which then
# fails on "-mlittle-endian".
# The wrapper directory lives outside the kbuild output tree, so nothing in
# it can be mistaken for a build product.
CCACHE_WRAP_DIR="$ROOT/.ccache"
CCACHE_ENABLED=0

# Resolve a toolchain binary to the *real* executable behind the AOSP
# wrapper scripts.  The AOSP toolchain ships "<prefix>gcc" as a small script
# that re-execs "real-<prefix>gcc" from the same directory; ccache should be
# pointed at the real ELF binary, otherwise it would have to guess the
# compiler type from a shell script.
resolve_toolchain_bin() {
    local tool="$1"
    local path="$TC/bin/${CROSS_PREFIX}${tool}"
    [[ -e "$path" ]] || return 1

    local resolved base
    resolved="$(readlink -f "$path" 2>/dev/null || printf '%s' "$path")"
    base="$(basename "$resolved")"

    if [[ -x "$TC/bin/real-$base" ]]; then
        printf '%s' "$TC/bin/real-$base"
    else
        printf '%s' "$resolved"
    fi
}

setup_ccache() {
    CCACHE_ENABLED=0
    if [[ "${USE_CCACHE:-1}" == "0" ]]; then
        return 0
    fi
    if ! command -v ccache >/dev/null 2>&1; then
        printf '  ccache not found, building without it\n'
        return 0
    fi
    # Use "ccache -s" as the probe: "ccache -z" would also wipe the
    # statistics, which makes the hit-rate report at the end useless.
    if ! ccache -s >/dev/null 2>&1; then
        printf '  ccache not usable, building without it\n'
        return 0
    fi

    # Resolve the *native* compiler before the wrapper directory is prepended
    # to PATH, otherwise "command -v gcc" would find the wrapper itself and
    # the wrapper would end up calling itself forever.
    local native_gcc native_gxx
    native_gcc="$(command -v gcc || true)"
    native_gxx="$(command -v g++ || true)"

    rm -rf "$CCACHE_WRAP_DIR"
    mkdir -p "$CCACHE_WRAP_DIR"

    # --- cross compilers: these are the ones worth caching ------------------
    local tool real
    for tool in gcc g++ c++; do
        real="$(resolve_toolchain_bin "$tool")" || continue
        cat > "$CCACHE_WRAP_DIR/${CROSS_PREFIX}${tool}" <<EOF
#!/bin/sh
exec ccache "$real" "\$@"
EOF
        chmod +x "$CCACHE_WRAP_DIR/${CROSS_PREFIX}${tool}"
    done

    # --- remaining cross tools: pass straight through ------------------------
    # These are not compilers, so ccache would not cache them anyway.
    for tool in cpp as ld ld.bfd ar nm objcopy objdump objdumpar strip \
                ranlib readelf size strings addr2line c++filt gprof gcov \
                gcov-tool elfedit dwp; do
        real="$(resolve_toolchain_bin "$tool")" || continue
        cat > "$CCACHE_WRAP_DIR/${CROSS_PREFIX}${tool}" <<EOF
#!/bin/sh
exec "$real" "\$@"
EOF
        chmod +x "$CCACHE_WRAP_DIR/${CROSS_PREFIX}${tool}"
    done

    # --- host compiler: the kernel builds scripts/ and tools/ with the
    # native gcc (HOSTCC = gcc), which is resolved through PATH.
    if [[ -n "$native_gcc" ]]; then
        cat > "$CCACHE_WRAP_DIR/gcc" <<EOF
#!/bin/sh
exec ccache "$native_gcc" "\$@"
EOF
        chmod +x "$CCACHE_WRAP_DIR/gcc"
    fi
    if [[ -n "$native_gxx" ]]; then
        cat > "$CCACHE_WRAP_DIR/g++" <<EOF
#!/bin/sh
exec ccache "$native_gxx" "\$@"
EOF
        chmod +x "$CCACHE_WRAP_DIR/g++"
    fi

    # Make ccache hash the paths in the dependency files relative to the
    # project directory.  This has to be the *project root*, not the toolchain
    # directory: the dependency files list the source files and the project
    # headers, and ccache only rewrites paths that live below base_dir.  With
    # the toolchain as base_dir it could not relativise any of them, after
    # which ccache wrongly concluded that the compiler had produced no object
    # file and the build died with "File truncated" or a missing .tmp_*.o.
    export CCACHE_BASEDIR="$ROOT"
    export CCACHE_COMPILERCHECK=mtime

    # The cross compile has to go through the wrapper directory as well.
    # kbuild calls "$(CROSS_COMPILE)gcc" by that exact path, so if
    # CROSS_COMPILE points at the toolchain the cache is bypassed for every
    # single cross compile - only the host tools would be cached.
    export CROSS_COMPILE="$CCACHE_WRAP_DIR/$CROSS_PREFIX"

    export PATH="$CCACHE_WRAP_DIR:$PATH"
    CCACHE_ENABLED=1
}

# ---------------------------------------------------------------------------
# Reproducible builds
# ---------------------------------------------------------------------------
# A few drivers embed __DATE__ / __TIME__ in their source (for example the
# Broadcom WiFi driver prints "DHD_COMPILED on <date> at <time>").  That
# makes the compiled object depend on the wall clock, so every build would
# produce a different kernel binary even from an unchanged source tree.
#
# Both problems disappear when the build is given a fixed timestamp:
# KBUILD_BUILD_TIMESTAMP pins the timestamp that ends up in UTS_VERSION, and
# fixed __DATE__ / __TIME__ definitions pin the ones in the drivers.
#
# NOTE: SOURCE_DATE_EPOCH, the usual way of doing this, does NOT work here.
# It was only implemented in GCC 5.x; the AOSP GCC 4.9 toolchain used for
# this kernel ignores it completely and keeps expanding __DATE__ / __TIME__
# to the wall clock.  The macros therefore have to be overridden on the
# compiler command line.
REPRO_FLAGS=""

resolve_source_date_epoch() {
    if [[ -n "${SOURCE_DATE_EPOCH:-}" ]]; then
        printf '%s' "$SOURCE_DATE_EPOCH"
        return 0
    fi

    local epoch=""
    if [[ -d "$SRC/.git" ]]; then
        epoch=$(git -C "$SRC" log -1 --pretty=%ct 2>/dev/null || true)
    fi
    if [[ -z "$epoch" ]]; then
        # No git metadata: fall back to the newest file in the source tree.
        epoch=$(find "$SRC" -type f -printf '%T@\n' 2>/dev/null \
                | sort -n | tail -1 | cut -d. -f1)
    fi
    printf '%s' "${epoch:-0}"
}

setup_reproducible() {
    local epoch
    epoch="$(resolve_source_date_epoch)"
    export SOURCE_DATE_EPOCH="$epoch"

    # scripts/mkcompile_h puts this verbatim into UTS_VERSION.
    export KBUILD_BUILD_TIMESTAMP="$(date -u -d "@$epoch" '+%a %b %e %H:%M:%S UTC %Y' 2>/dev/null \
        || date -u '+%a %b %e %H:%M:%S UTC %Y')"

    # Pin __DATE__ and __TIME__ to the same moment.
    #
    # The values are deliberately space free and use backslash escaped quotes:
    #
    #   * scripts/checksyscalls.sh invokes the compiler through an unquoted
    #     "$*", which word splits the flags but performs no quote removal.
    #     A value with spaces would be torn apart there, while a value
    #     without spaces stays a single argument;
    #   * the backslashes make the macro a valid string literal in both
    #     cases: the normal build path has the shell strip them, and the
    #     "$*" path hands them to GCC verbatim, where GCC accepts
    #     -D__DATE__=\"...\" as a string literal.
    #
    #   -Wno-builtin-macro-redefined silences the "redefined" warning GCC
    #     emits for the two macros; -Wno-error=date-time downgrades the
    #     -Werror=date-time that kbuild passes, in case a driver adds its own
    #     copy after these flags.
    local macro_date macro_time
    macro_date=$(date -u -d "@$epoch" '+%Y-%m-%d' 2>/dev/null || date -u '+%Y-%m-%d')
    macro_time=$(date -u -d "@$epoch" '+%H:%M:%S' 2>/dev/null || date -u '+%H:%M:%S')

    REPRO_FLAGS="-Wno-builtin-macro-redefined -Wno-error=date-time"
    REPRO_FLAGS="$REPRO_FLAGS -D__DATE__=\\\"$macro_date\\\" -D__TIME__=\\\"$macro_time\\\""
}

# ---------------------------------------------------------------------------
# Repair
# ---------------------------------------------------------------------------
# A build that is interrupted (Ctrl-C, reboot, lost connection) can leave a
# *truncated* generated file behind.  The shell creates the target file before
# the generator writes to it, so an interrupted generator leaves a 0-byte
# file.  kbuild then considers that file up to date and the build fails with
# confusing errors such as "crc32table_le undeclared".
repair_truncated_files() {
    [[ -d "$OUT" ]] || return 0

    local -a stale=()
    local f
    while IFS= read -r f; do
        case "$f" in
            "$OUT"/include/config/*|"$OUT"/include/generated/*) continue ;;
            */modules.*|*/.install) continue ;;
        esac
        stale+=("$f")
    done < <(find "$OUT" -type f -empty 2>/dev/null)

    [[ ${#stale[@]} -eq 0 ]] && return 0

    printf '  removing %d truncated file(s) from a previous interrupted build\n' "${#stale[@]}"
    rm -f "${stale[@]}"
}

# ---------------------------------------------------------------------------
# Configure
# ---------------------------------------------------------------------------
configure_kernel() {
    info "Generating .config from $DEFCONFIG"
    make -C "$SRC" O="$OUT" ARCH=arm64 "$DEFCONFIG"
    make -C "$SRC" O="$OUT" ARCH=arm64 olddefconfig

    # Pin the release string so the local version never changes.
    if ! grep -qx "CONFIG_LOCALVERSION=\"$RELEASE_SUFFIX\"" "$OUT/.config"; then
        "$SRC/scripts/config" --file "$OUT/.config" --set-str LOCALVERSION "$RELEASE_SUFFIX"
    fi
    if ! grep -qx "# CONFIG_LOCALVERSION_AUTO is not set" "$OUT/.config"; then
        "$SRC/scripts/config" --file "$OUT/.config" --disable LOCALVERSION_AUTO
    fi
    make -C "$SRC" O="$OUT" ARCH=arm64 olddefconfig

    grep -qx "CONFIG_LOCALVERSION=\"$RELEASE_SUFFIX\"" "$OUT/.config" \
        || die "CONFIG_LOCALVERSION is not \"$RELEASE_SUFFIX\""

    # Platform and security requirements without which the image will not
    # boot or will lose the features this kernel exists for.
    require_config CONFIG_SECURITY_SELINUX=y
    require_config CONFIG_KSU=y
    require_config CONFIG_KSU_MANUAL_HOOK=y
    require_config CONFIG_ANDROID=y
    require_config CONFIG_OVERLAY_FS=y
    # The quotes are part of the value in .config, so they have to survive
    # the shell: grep compares against the whole line.
    require_config "CONFIG_LOCALVERSION=\"$RELEASE_SUFFIX\""

    # KALLSYMS_ALL is not set on purpose: it would expose every symbol of
    # every module to the whole system.  The 11 SELinux symbols that
    # BakaSU's manual hooks need are exported directly instead.
    forbid_config CONFIG_KALLSYMS_ALL=y

    # Hot-path debug overhead.  These are checked at build time so a change
    # in the defconfig cannot silently reintroduce them.
    forbid_config CONFIG_SCHED_DEBUG=y
    forbid_config CONFIG_SCHEDSTATS=y
    forbid_config CONFIG_DEBUG_UID_CPUTIME=y
    forbid_config CONFIG_SLUB_DEBUG=y

    # The ROM runs AOSP's bpfloader at post-fs-data and loads netd.o,
    # which contains cgroup and sched_cls BPF programs.  netd then blocks
    # until bpfloader sets the "bpf.progs_loaded" property.  Without the
    # eBPF stack in the kernel the loader fails, the property is never set,
    # netd blocks and the watchdog reboots the device - so the stack has to
    # stay enabled, even though the ROM does not use BPF for anything else.
    require_config CONFIG_BPF_SYSCALL=y
    require_config CONFIG_BPF_JIT=y
    require_config CONFIG_CGROUP_BPF=y
    require_config CONFIG_NET_CLS_BPF=y
    require_config CONFIG_SOCK_CGROUP_DATA=y

    # USB Audio Class 2.0 gadget function.  The legacy Android composite
    # gadget has to stay enabled: the ROM's vendor init scripts configure
    # MTP/adb/rndis through /sys/class/android_usb/android0.  configfs.o is
    # part of libcomposite in this tree, so the configfs gadget is built
    # either way; USB_F_UAC2 has no prompt unless patched in Kconfig and
    # olddefconfig would silently drop it (checked at build time).
    require_config CONFIG_USB_G_ANDROID=y
    require_config CONFIG_USB_F_UAC2=y

    ok ".config generated and checked"
}

# ---------------------------------------------------------------------------
# Compile
# ---------------------------------------------------------------------------
build_kernel() {
    info "Compiling kernel"
    local -a make_args=(
        -C "$SRC" O="$OUT" -j"$JOBS" ARCH=arm64
        CROSS_COMPILE="$CROSS_COMPILE"
    )

    # KCFLAGS is assembled here and passed as ONE make command line variable.
    # It must not be exported instead: a variable set on the make command line
    # overrides the environment, so an exported KCFLAGS would silently be
    # ignored.
    local kcflags=""
    # Drop the DWARF debug info (-g) that CONFIG_DEBUG_INFO=y adds.  KCFLAGS
    # is appended to KBUILD_CFLAGS last, so the trailing "-g0" wins and gcc
    # emits no debug sections at all.  Doing it this way (instead of turning
    # CONFIG_DEBUG_INFO off) keeps CONFIG_DECON_EVENT_LOG=y, which *depends*
    # on DEBUG_INFO in the Samsung Kconfig and whose driver would otherwise
    # fail to compile.
    kcflags="-g0"
    # Pin __DATE__ / __TIME__ so the kernel is bit-for-bit reproducible.
    # These flags have to come after -Werror=date-time, which kbuild puts in
    # KBUILD_CFLAGS before KCFLAGS is appended.
    [[ -n "$REPRO_FLAGS" ]] && kcflags="$kcflags $REPRO_FLAGS"
    make_args+=("KCFLAGS=$kcflags")

    # kbuild sets CPP = $(CC) -E, so with ccache in the way the *preprocessor*
    # invocations would also go through ccache.  Two of them matter:
    #
    #   * scripts/Makefile.build's cmd_gensymtypes feeds the preprocessed
    #     source to genksyms, which computes the modversion CRCs.  A
    #     different preprocessed output means different CRCs, so the
    #     __kcrctab in .rodata differs between a ccache and a non-ccache
    #     build.
    #   * cmd_cpp_lds_S preprocesses the linker scripts.  A different output
    #     means a different section layout, which moved the image size by
    #     one 64 KB page.
    #
    # Neither affects the running kernel (the CRC table is only consulted
    # when loading a .ko module and this kernel builds no modules), but it
    # does mean a ccache build is not byte-identical to a non-ccache build.
    # Point CPP at the real compiler so only the actual compilation is
    # cached.
    if [[ "$CCACHE_ENABLED" -eq 1 ]]; then
        make_args+=("CPP=$TC/bin/${CROSS_PREFIX}gcc -E")
    fi

    # The built-in initramfs is embedded into initramfs_data.o with .incbin.
    # ccache only tracks #included files, so it cannot see that the cpio
    # changed and would happily serve a stale object that still embeds the
    # *old* initramfs.  Give that single object a command line that depends
    # on the checksum of the cpio, so the cache entry is invalidated exactly
    # when the initramfs changes.
    local cpio_id_flag
    cpio_id_flag='-DINITRAMFS_CPIO_ID=$(shell sha256sum usr/initramfs_data.cpio.gz 2>/dev/null | cut -c1-16)'
    make_args+=("CFLAGS_initramfs_data.o=$cpio_id_flag")

    # include/generated/compile.h embeds KBUILD_BUILD_TIMESTAMP.  kbuild only
    # regenerates it when the file is missing, so an incremental build after
    # the pinned timestamp changed (new HEAD commit) would otherwise leave
    # the old UTS_VERSION in the image.  Drop it so version.o is rebuilt.
    rm -f "$OUT/include/generated/compile.h"

    # Run make, and give it one automatic retry.  A parallel build of this
    # old toolchain can occasionally lose an object file, and make rebuilds a
    # missing object on the next run without touching the ones that
    # succeeded.  A genuine compile error is deterministic and simply fails
    # again, so the retry costs a few seconds in that case.
    local attempt=1
    until make "${make_args[@]}"; do
        if [[ "$attempt" -ge 2 ]]; then
            printf '\n'
            grep -nE 'error:|Error [0-9]+|undefined reference|No rule to make target|fatal error|truncated' "$LOG" \
                | tail -n 12 | sed 's/^/  | /'
            die "compilation failed (see $LOG)"
        fi
        printf '  compilation failed, retrying once\n'
        attempt=$((attempt + 1))
    done

    ok "kernel compiled"
}

# ---------------------------------------------------------------------------
# Artifacts
# ---------------------------------------------------------------------------
KERNEL_IMAGE=""
KERNEL_RELEASE=""
BOOTIMG=""

verify_artifacts() {
    info "Checking artifacts"
    KERNEL_IMAGE="$OUT/arch/arm64/boot/Image"

    [[ -s "$KERNEL_IMAGE" ]]          || die "missing $KERNEL_IMAGE"
    [[ -s "$OUT/arch/arm64/boot/Image.gz" ]]      || die "missing Image.gz"
    [[ -s "$OUT/arch/arm64/boot/Image.gz-dtb" ]]  || die "missing Image.gz-dtb"

    # The bootloader of this device wants the *raw* Image.  It must carry the
    # ARM64 Image header and must not contain an appended DTB.
    local magic
    magic=$(head -c 4 "$KERNEL_IMAGE" | od -An -tx1 | tr -d ' \n')
    [[ "$magic" == "10000014" ]] || die "Image does not start with the ARM64 Image header"
    dd if="$KERNEL_IMAGE" bs=1 skip=56 count=4 2>/dev/null | grep -q "ARMd" \
        || die "Image is missing the ARM64 magic at offset 56"

    magic=$(head -c 2 "$OUT/arch/arm64/boot/Image.gz-dtb" | od -An -tx1 | tr -d ' \n')
    [[ "$magic" == "1f8b" ]] || die "Image.gz-dtb is not a gzip image"

    ok "artifacts present (Image, Image.gz, Image.gz-dtb)"
}

resolve_release() {
    if [[ -s "$OUT/include/config/kernel.release" ]]; then
        KERNEL_RELEASE=$(tr -d '\n' < "$OUT/include/config/kernel.release")
    fi
    if [[ -z "$KERNEL_RELEASE" ]]; then
        KERNEL_RELEASE=$(make -s -C "$SRC" O="$OUT" ARCH=arm64 kernelrelease 2>>"$LOG" | tail -n1)
    fi
    [[ -n "$KERNEL_RELEASE" ]] || die "could not determine the kernel release"
    ok "kernel release: $KERNEL_RELEASE"
}

# ---------------------------------------------------------------------------
# Boot image
# ---------------------------------------------------------------------------
build_bootimg() {
    info "Building boot image"
    [[ -f "$REFERENCE_BOOT" ]] || die "missing reference boot image $REFERENCE_BOOT"

    local dtb_dir="$OUT/arch/arm64/boot/dts"

    # The DTB names come from the kernel configuration
    # (CONFIG_BUILD_ARM64_APPENDED_DTB_IMAGE_NAMES), so they always match
    # the board revisions the bootloader asks for.
    local names
    names=$(grep "^CONFIG_BUILD_ARM64_APPENDED_DTB_IMAGE_NAMES=" "$OUT/.config" \
        | sed 's/^[^=]*="//; s/"$//')
    [[ -n "$names" ]] || die "CONFIG_BUILD_ARM64_APPENDED_DTB_IMAGE_NAMES is not set"

    local -a dtbs=()
    local n
    for n in $names; do
        local f="$dtb_dir/$n.dtb"
        [[ -s "$f" ]] || die "missing DTB: $f"
        dtbs+=("$f")
    done
    # The stock DTBH table of this device has one slot per board revision;
    # scripts/make_bootimg.py expects exactly that many DTBs.
    [[ ${#dtbs[@]} -eq 3 ]] \
        || die "expected 3 board DTBs, found ${#dtbs[@]} ($names)"

    # The kernel's own release string carries the localversion suffix
    # (CONFIG_LOCALVERSION="-DotKernel"), so it reads 3.18.140-DotKernel.
    # Strip it for naming: DotKernel-3.18.140-<stamp>-boot.img.
    local kernel_version="$KERNEL_RELEASE"
    if [[ "$KERNEL_RELEASE" == *"$RELEASE_SUFFIX" ]]; then
        kernel_version="${KERNEL_RELEASE%"$RELEASE_SUFFIX"}"
    fi
    [[ -n "$kernel_version" ]] || kernel_version="$KERNEL_RELEASE"

    BOOTIMG="$OUT/$KERNEL_NAME-$kernel_version-$BUILD_STAMP-boot.img"
    rm -f "$BOOTIMG"

    python3 "$MAKE_BOOTIMG" "$REFERENCE_BOOT" "$KERNEL_IMAGE" "${dtbs[@]}" "$BOOTIMG"
    [[ -s "$BOOTIMG" ]] || die "boot image was not created"

    python3 "$CHECK_BOOTIMG" "$REFERENCE_BOOT" "$BOOTIMG" "$KERNEL_IMAGE"
    ok "$(basename "$BOOTIMG")"
}

# ---------------------------------------------------------------------------
# KernelSU / BakaSU
# ---------------------------------------------------------------------------
# The kernel tree carries KernelSU (the BakaSU fork) as a git submodule.  By
# default it is updated to the tip of the upstream branch on every build, so
# a new BakaSU release is picked up without touching the kernel repository.
#
# Set UPDATE_KSU=0 to build with the exact submodule commit that is recorded
# in the kernel repository instead (fully pinned, reproducible).
#
# Whichever way it is done, the commit that ended up in the kernel is written
# to build-info.txt, so a release always states which BakaSU it contains.
KSU_DIR="$SRC/KernelSU"
KSU_BRANCH="${KSU_BRANCH:-main}"
KSU_COMMIT=""

update_ksu() {
    if [[ ! -d "$KSU_DIR" ]]; then
        die "the KernelSU submodule is missing at $KSU_DIR"
    fi

    if [[ "${UPDATE_KSU:-1}" == "0" ]]; then
        info "KernelSU: keeping the commit recorded in the kernel repository"
        git -C "$SRC" submodule update --init --recursive >/dev/null 2>&1 || true
    else
        info "KernelSU: updating to the tip of $KSU_BRANCH"
        # The submodule has to exist before it can be fetched; "submodule
        # update" checks out the recorded commit, which is then moved to the
        # upstream tip below.
        git -C "$SRC" submodule update --init --recursive >/dev/null 2>&1 \
            || die "could not initialise the KernelSU submodule"
        git -C "$KSU_DIR" fetch --depth 1 origin "$KSU_BRANCH" \
            || die "could not fetch '$KSU_BRANCH' from the KernelSU repository"
        git -C "$KSU_DIR" checkout -q --detach FETCH_HEAD \
            || die "could not check out the KernelSU tip"
    fi

    KSU_COMMIT="$(git -C "$KSU_DIR" rev-parse --short=12 HEAD 2>/dev/null || echo unknown)"
    [[ -f "$KSU_DIR/kernel/Makefile" ]] \
        || die "the KernelSU sources are incomplete at $KSU_DIR"
    ok "KernelSU: $KSU_COMMIT ($(git -C "$KSU_DIR" log -1 --format=%s 2>/dev/null || echo unknown))"
}

# ---------------------------------------------------------------------------
# Release metadata
# ---------------------------------------------------------------------------
write_metadata() {
    local kernel_version="$KERNEL_RELEASE"
    if [[ "$KERNEL_RELEASE" == *"$RELEASE_SUFFIX" ]]; then
        kernel_version="${KERNEL_RELEASE%"$RELEASE_SUFFIX"}"
    fi

    ( cd "$OUT" && sha256sum "$(basename "$BOOTIMG")" > SHA256SUMS )
    local sha256
    sha256=$(awk '{print $1}' "$OUT/SHA256SUMS")

    cp -f "$OUT/.config" "$OUT/kernel.config"

    local toolchain_version kernel_commit
    toolchain_version="$("$TC/bin/${CROSS_PREFIX}gcc" --version | head -n1)"
    kernel_commit="$(git -C "$SRC" rev-parse --short=12 HEAD 2>/dev/null || echo unknown)"
    # The KernelSU submodule is updated to the upstream tip before the build,
    # so the kernel tree is always "dirty" in that one place.  That is not a
    # modification of the kernel sources - the submodule commit is reported
    # separately as ksu_commit - so it must not mark the kernel commit as
    # dirty.
    if [[ "$kernel_commit" != unknown ]] \
        && [[ -n "$(git -C "$SRC" status --porcelain --ignore-submodules=all 2>/dev/null)" ]]; then
        kernel_commit="$kernel_commit-dirty"
    fi

    local build_date build_seconds
    build_date="$(date -u '+%Y-%m-%d %H:%M:%S')"
    build_seconds="$(( $(date +%s) - START ))"

    sed \
        -e "s|@KERNEL_RELEASE@|$kernel_version|g" \
        -e "s|@BOOTIMG_NAME@|$(basename "$BOOTIMG")|g" \
        -e "s|@SHA256@|$sha256|g" \
        -e "s|@KERNEL_COMMIT@|$kernel_commit|g" \
        -e "s|@KSU_COMMIT@|$KSU_COMMIT|g" \
        -e "s|@TOOLCHAIN_VERSION@|$toolchain_version|g" \
        -e "s|@BUILD_DATE@|$build_date|g" \
        "$RELEASE_TEMPLATE" > "$OUT/release-body.md"
    if grep -qE '@[A-Z_]+@' "$OUT/release-body.md"; then
        die "release-body.md still contains placeholders"
    fi

    {
        printf 'kernel_version=%s\n' "$kernel_version"
        printf 'kernel_release=%s\n' "$KERNEL_RELEASE"
        printf 'build_stamp=%s\n' "$BUILD_STAMP"
        printf 'boot_image=%s\n' "$(basename "$BOOTIMG")"
        printf 'sha256=%s\n' "$sha256"
        printf 'kernel_commit=%s\n' "$kernel_commit"
        printf 'ksu_commit=%s\n' "$KSU_COMMIT"
        printf 'ksu_branch=%s\n' "$KSU_BRANCH"
        printf 'toolchain=%s\n' "$toolchain_version"
        printf 'build_seconds=%s\n' "$build_seconds"
        printf 'tag=%s\n' "$KERNEL_NAME-$kernel_version-$BUILD_STAMP"
    } > "$OUT/build-info.txt"
}

# ---------------------------------------------------------------------------
# Main
# ---------------------------------------------------------------------------
info "Build configuration"
printf '  source    : %s\n' "$SRC"
printf '  output    : %s\n' "$OUT"
printf '  config    : %s\n' "$DEFCONFIG"
printf '  jobs      : %s\n' "$JOBS"
printf '  stamp     : %s\n' "$BUILD_STAMP"

[[ -f "$SRC/Makefile" ]] || die "kernel source not found at $SRC"
[[ -f "$SRC/arch/arm64/configs/$DEFCONFIG" ]] || die "missing $DEFCONFIG"
[[ -f "$MAKE_BOOTIMG" ]] || die "missing $MAKE_BOOTIMG"
[[ -f "$CHECK_BOOTIMG" ]] || die "missing $CHECK_BOOTIMG"
[[ -f "$RELEASE_TEMPLATE" ]] || die "missing $RELEASE_TEMPLATE"
for tool in make bc bison flex perl python3 cpio gzip xz awk sed grep find git; do
    command -v "$tool" >/dev/null 2>&1 || die "missing required tool: $tool"
done

{
    printf '%s build log\n' "$KERNEL_NAME"
    printf 'Started : %s\n' "$(date -u -Is)"
    printf 'Device  : Samsung Galaxy J7 Prime (SM-G610F / on7xelte)\n'
    printf 'Config  : %s\n' "$DEFCONFIG"
    printf 'Localver: %s\n' "$RELEASE_SUFFIX"
    printf 'Compiler: %s\n\n' "$("$TC/bin/${CROSS_PREFIX}gcc" --version 2>/dev/null | head -n1)"
} > "$LOG"

check_toolchain
repair_truncated_files
setup_ccache
setup_reproducible

update_ksu
configure_kernel
build_kernel
verify_artifacts
resolve_release
build_bootimg
write_metadata

printf '\n==> Done\n'
cat "$OUT/build-info.txt"
