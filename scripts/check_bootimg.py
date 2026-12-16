#!/usr/bin/env python3
"""Validate a generated Exynos boot.img against the stock reference image.

Usage: check_bootimg.py <reference-boot.img> <generated-boot.img> <raw-Image>

Checks that the generated image
  * keeps every stock header field except kernel_size and the image id,
  * carries the raw (uncompressed, dtb-less) ARM64 Image in the kernel slot,
  * keeps the stock ramdisk byte for byte,
  * keeps the stock DTBH table and only swaps the DTB payloads,
  * carries a correct sha1 image id,
  * ends with SEANDROIDENFORCE.
"""

import hashlib
import struct
import sys


def align(value, page):
    return (value + page - 1) // page * page


def parse(img):
    page = struct.unpack_from("<I", img, 36)[0]
    kernel_size, kernel_addr, ramdisk_size, ramdisk_addr, second_size, \
        second_addr, tags_addr = struct.unpack_from("<7I", img, 8)
    dt_size, os_version = struct.unpack_from("<2I", img, 40)
    ramdisk_off = page + align(kernel_size, page) + align(second_size, page)
    dt_off = page + align(kernel_size, page) + align(ramdisk_size, page) + \
        align(second_size, page)
    return {
        "page": page,
        "kernel_size": kernel_size,
        "kernel_addr": kernel_addr,
        "ramdisk_size": ramdisk_size,
        "ramdisk_addr": ramdisk_addr,
        "second_size": second_size,
        "second_addr": second_addr,
        "tags_addr": tags_addr,
        "dt_size": dt_size,
        "os_version": os_version,
        "ramdisk_off": ramdisk_off,
        "dt_off": dt_off,
    }


def main():
    if len(sys.argv) != 4:
        print(__doc__.strip(), file=sys.stderr)
        return 2

    ref = open(sys.argv[1], "rb").read()
    got = open(sys.argv[2], "rb").read()
    image = open(sys.argv[3], "rb").read()

    errors = []
    rh = parse(ref)
    gh = parse(got)

    # --- header fields ---------------------------------------------------
    if ref[:8] != b"ANDROID!" or got[:8] != b"ANDROID!":
        errors.append("missing ANDROID! magic")
    for field in ("page", "kernel_addr", "ramdisk_size", "ramdisk_addr",
                  "second_size", "second_addr", "tags_addr", "dt_size",
                  "os_version"):
        if rh[field] != gh[field]:
            errors.append("header field %s changed: %s -> %s"
                          % (field, rh[field], gh[field]))
    if got[48:64] != ref[48:64]:
        errors.append("header name changed")
    if got[64:576] != ref[64:576]:
        errors.append("header cmdline changed")
    if got[608:1632] != ref[608:1632]:
        errors.append("header extra_cmdline changed")
    if gh["kernel_size"] != len(image):
        errors.append("kernel_size %d != raw Image size %d"
                      % (gh["kernel_size"], len(image)))

    # --- kernel section --------------------------------------------------
    page = gh["page"]
    kernel = got[page:page + gh["kernel_size"]]
    if kernel != image:
        errors.append("kernel section is not the raw Image")
    if kernel[:2] != b"\x10\x00":
        errors.append("kernel does not start with the ARM64 Image header")
    if kernel[56:60] != b"ARMd":
        errors.append("kernel is missing the ARM\\x64 magic")
    if b"\x1f\x8b" == kernel[:2]:
        errors.append("kernel is gzip compressed")
    if b"\xd0\x0d\xfe\xed" in kernel:
        errors.append("kernel has an appended DTB (must stay dtb-less)")

    # --- ramdisk ---------------------------------------------------------
    ref_ramdisk = ref[rh["ramdisk_off"]:rh["ramdisk_off"] + rh["ramdisk_size"]]
    got_ramdisk = got[gh["ramdisk_off"]:gh["ramdisk_off"] + gh["ramdisk_size"]]
    if ref_ramdisk != got_ramdisk:
        errors.append("ramdisk is not byte identical to the stock ramdisk")

    # --- dt section ------------------------------------------------------
    ref_dt = ref[rh["dt_off"]:rh["dt_off"] + rh["dt_size"]]
    got_dt = got[gh["dt_off"]:gh["dt_off"] + gh["dt_size"]]
    if ref_dt[:2048] != got_dt[:2048]:
        errors.append("the DTBH table changed")
    count = struct.unpack_from("<I", got_dt, 8)[0]
    for i in range(count):
        entry = struct.unpack_from("<8I", got_dt, 12 + i * 32)
        slot_off, slot_size = entry[5], entry[6]
        slot = got_dt[slot_off:slot_off + slot_size]
        total = struct.unpack_from(">I", slot, 4)[0]
        if slot[:4] != b"\xd0\x0d\xfe\xed":
            errors.append("board rev %d slot has no FDT magic" % entry[3])
        if total > slot_size:
            errors.append("board rev %d DTB does not fit its slot" % entry[3])

    # --- image id --------------------------------------------------------
    sha = hashlib.sha1()
    for section in (kernel, got_ramdisk, b"", got_dt):
        sha.update(section)
        sha.update(struct.pack("<I", len(section)))
    if got[576:608] != sha.digest().ljust(32, b"\0"):
        errors.append("image id is wrong")

    # --- footer ----------------------------------------------------------
    if ref.endswith(b"SEANDROIDENFORCE"):
        if not got.endswith(b"SEANDROIDENFORCE"):
            errors.append("missing SEANDROIDENFORCE footer")
    elif got.endswith(b"SEANDROIDENFORCE"):
        errors.append("unexpected SEANDROIDENFORCE footer")

    if errors:
        for message in errors:
            print("ERROR: %s" % message, file=sys.stderr)
        return 1

    print("boot.img validated")
    print("  size        %d bytes" % len(got))
    print("  kernel      %d bytes (raw ARM64 Image)" % gh["kernel_size"])
    print("  ramdisk     %d bytes (stock, untouched)" % gh["ramdisk_size"])
    print("  dt section  %d bytes (%d board revisions)"
          % (gh["dt_size"], count))
    print("  id          %s" % sha.digest().hex())
    return 0


if __name__ == "__main__":
    sys.exit(main())
