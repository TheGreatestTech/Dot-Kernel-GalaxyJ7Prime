#!/usr/bin/env python3
"""Build a Samsung Exynos (on7xelte) boot.img from a stock reference image.

Usage:
    make_bootimg.py <reference-boot.img> <raw-Image> <dtb-rev00> <dtb-rev01> \
                    <dtb-rev02> <output.img>

Why not magiskboot / AnyKernel3?
    The bootloader of this device does not accept a compressed or
    DTB-appended kernel.  The stock boot.img carries a *raw* ARM64 Image in
    the kernel section and a separate "dt" section that holds a DTBH table
    plus one page-aligned slot per board revision.  Repacking the image with
    magiskboot drops or rewrites that dt section and the header id, which
    the bootloader validates.  This script therefore rebuilds the image by
    hand and keeps every single stock field untouched.

Stock layout (verified against lineage-19.1-on7xelte):

    0x0000  header (1632 bytes, padded to page_size)
    page   kernel section   -> raw ARM64 Image
    align  ramdisk section  -> stock ramdisk, byte for byte
    align  dt section       -> "DTBH" header (2048 bytes) + N DTB slots
    end    "SEANDROIDENFORCE"

    header fields:
        0x08 kernel_size     0x24 page_size      0x38 cmdline (512)
        0x0c kernel_addr     0x28 dt_size        0x160 id (32 byte sha1)
        0x10 ramdisk_size    0x2c os_version     0x260 extra_cmdline (1024)
        0x14 ramdisk_addr    0x18 second_size
        0x1c second_addr     0x20 tags_addr
"""

import hashlib
import struct
import sys

FDT_MAGIC = 0xD00DFEED
FDT_BEGIN_NODE = 0x1
FDT_END_NODE = 0x2
FDT_PROP = 0x3
FDT_NOP = 0x4
FDT_END = 0x9

DTBH_MAGIC = b"DTBH"
ENTRY_SIZE = 32          # bytes per DTBH entry
HEADER_AREA = 2048       # bytes reserved for the DTBH header


# ---------------------------------------------------------------------------
# Minimal flattened device tree reader
# ---------------------------------------------------------------------------
def fdt_prop_u32(blob, wanted):
    """Return the value of a u32 property from the root node, or None."""
    if len(blob) < 40 or struct.unpack_from(">I", blob, 0)[0] != FDT_MAGIC:
        return None

    total, off_struct, off_strings = struct.unpack_from(">III", blob, 4)
    end = min(total, len(blob))
    pos = off_struct

    def str_at(off):
        stop = blob.find(b"\0", off_strings + off)
        return blob[off_strings + off:stop].decode("ascii", "replace")

    depth = 0
    while pos < end:
        (token,) = struct.unpack_from(">I", blob, pos)
        pos += 4

        if token == FDT_BEGIN_NODE:
            stop = blob.find(b"\0", pos)
            pos = (stop + 4) & ~3
            depth += 1
        elif token == FDT_END_NODE:
            depth -= 1
            if depth < 0:
                return None
        elif token == FDT_PROP:
            length, nameoff = struct.unpack_from(">II", blob, pos)
            pos += 8
            value = blob[pos:pos + length]
            pos = (pos + length + 3) & ~3
            if depth == 1 and length == 4 and str_at(nameoff) == wanted:
                return struct.unpack(">I", value)[0]
        elif token == FDT_NOP:
            continue
        elif token == FDT_END:
            return None
        else:
            return None
    return None


def fdt_model(blob):
    """Return the "model" property string of the root node, or None."""
    if len(blob) < 40 or struct.unpack_from(">I", blob, 0)[0] != FDT_MAGIC:
        return None

    total, off_struct, off_strings = struct.unpack_from(">III", blob, 4)
    end = min(total, len(blob))
    pos = off_struct

    def str_at(off):
        stop = blob.find(b"\0", off_strings + off)
        return blob[off_strings + off:stop].decode("ascii", "replace")

    depth = 0
    while pos < end:
        (token,) = struct.unpack_from(">I", blob, pos)
        pos += 4

        if token == FDT_BEGIN_NODE:
            stop = blob.find(b"\0", pos)
            pos = (stop + 4) & ~3
            depth += 1
        elif token == FDT_END_NODE:
            depth -= 1
            if depth < 0:
                return None
        elif token == FDT_PROP:
            length, nameoff = struct.unpack_from(">II", blob, pos)
            pos += 8
            value = blob[pos:pos + length]
            pos = (pos + length + 3) & ~3
            if depth == 1 and str_at(nameoff) == "model":
                return value.rstrip(b"\0").decode("ascii", "replace")
        elif token == FDT_NOP:
            continue
        elif token == FDT_END:
            return None
        else:
            return None
    return None


# ---------------------------------------------------------------------------
# boot.img helpers
# ---------------------------------------------------------------------------
def align(value, page):
    return (value + page - 1) // page * page


def parse_header(img):
    if img[:8] != b"ANDROID!":
        raise SystemExit("reference is not an ANDROID! boot image")
    page = struct.unpack_from("<I", img, 36)[0]
    kernel_size, kernel_addr, ramdisk_size, ramdisk_addr, second_size, \
        second_addr, tags_addr = struct.unpack_from("<7I", img, 8)
    dt_size, os_version = struct.unpack_from("<2I", img, 40)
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
    }


def section_offsets(hdr):
    page = hdr["page"]
    ramdisk_off = page + align(hdr["kernel_size"], page) + \
        align(hdr["second_size"], page)
    dt_off = page + align(hdr["kernel_size"], page) + \
        align(hdr["ramdisk_size"], page) + align(hdr["second_size"], page)
    return ramdisk_off, dt_off


def parse_dtbh(section):
    """Decode the Samsung DTBH table.

    Returns (entries, slot_size) where each entry is a dict with the board
    revision and the offset of its DTB inside the dt section.
    """
    if section[:4] != DTBH_MAGIC:
        raise SystemExit("dt section does not start with DTBH")
    version, count = struct.unpack_from("<II", section, 4)
    entries = []
    for i in range(count):
        off = 12 + i * ENTRY_SIZE
        size, off2, ident, rev, custom, dt_offset, slot, last = \
            struct.unpack_from("<8I", section, off)
        entries.append({
            "size": size,
            "off2": off2,
            "id": ident,
            "rev": rev,
            "custom": custom,
            "dt_offset": dt_offset,
            "slot": slot,
            "last": last,
        })
    slot_size = entries[0]["slot"] if entries else 0
    return version, entries, slot_size


def main():
    if len(sys.argv) != 7:
        print(__doc__.strip(), file=sys.stderr)
        return 2

    ref_path, image_path, dtb0_path, dtb1_path, dtb2_path, out_path = sys.argv[1:7]

    ref = open(ref_path, "rb").read()
    hdr = parse_header(ref)
    page = hdr["page"]
    ramdisk_off, dt_off = section_offsets(hdr)

    ramdisk = ref[ramdisk_off:ramdisk_off + hdr["ramdisk_size"]]
    second = ref[ramdisk_off + align(hdr["ramdisk_size"], page):
                 ramdisk_off + align(hdr["ramdisk_size"], page) + hdr["second_size"]]
    ref_dt = ref[dt_off:dt_off + hdr["dt_size"]]

    version, entries, slot_size = parse_dtbh(ref_dt)
    if version != 2:
        raise SystemExit("unexpected DTBH version %d" % version)

    # The DTBH header (magic, version, count and the rev -> slot table) is
    # taken verbatim from the stock image.  Only the DTB payloads are swapped.
    dt_header = bytearray(ref_dt[:HEADER_AREA])

    # Work out which stock slot belongs to which board revision, then put our
    # own DTB with the matching model_info-hw_rev into that slot.
    our_dtbs = {}
    for path in (dtb0_path, dtb1_path, dtb2_path):
        blob = open(path, "rb").read()
        rev = fdt_prop_u32(blob, "model_info-hw_rev")
        if rev is None:
            raise SystemExit("%s has no model_info-hw_rev property" % path)
        model = fdt_model(blob)
        print("  dtb %-34s rev=%d  %s" % (path.split("/")[-1], rev, model))
        if rev in our_dtbs:
            raise SystemExit("duplicate board revision %d" % rev)
        our_dtbs[rev] = blob

    dt_section = bytearray(dt_header)
    for entry in entries:
        rev = entry["rev"]
        if rev not in our_dtbs:
            raise SystemExit("no DTB supplied for board revision %d" % rev)
        blob = our_dtbs[rev]
        if len(blob) > entry["slot"]:
            raise SystemExit("DTB for rev %d does not fit into its slot" % rev)
        slot_off = entry["dt_offset"]
        if slot_off + entry["slot"] > len(dt_section):
            dt_section.extend(b"\0" * (slot_off + entry["slot"] - len(dt_section)))
        dt_section[slot_off:slot_off + len(blob)] = blob

    dt = bytes(dt_section)
    if len(dt) != hdr["dt_size"]:
        raise SystemExit("dt section size changed (%d != %d)" % (len(dt), hdr["dt_size"]))

    kernel = open(image_path, "rb").read()

    # Image id: sha1 over every section followed by its little endian size.
    sha = hashlib.sha1()
    for section in (kernel, ramdisk, second, dt):
        sha.update(section)
        sha.update(struct.pack("<I", len(section)))
    img_id = sha.digest()

    # Start from the stock header so that every single field the bootloader
    # looks at (addresses, page size, dt size, os version, cmdline, extra
    # cmdline, name) stays exactly as the stock image.
    header = bytearray(ref[:align(1632, page)])
    struct.pack_into("<I", header, 8, len(kernel))
    header[576:608] = img_id.ljust(32, b"\0")

    out = bytearray()
    out += header
    out += kernel + b"\0" * (align(len(kernel), page) - len(kernel))
    out += ramdisk + b"\0" * (align(len(ramdisk), page) - len(ramdisk))
    if second:
        out += second + b"\0" * (align(len(second), page) - len(second))
    out += dt + b"\0" * (align(len(dt), page) - len(dt))
    # Some stock images end with the "SEANDROIDENFORCE" marker, some do not.
    # Keep whatever the reference uses so the result is byte identical in
    # layout.
    if ref.endswith(b"SEANDROIDENFORCE"):
        out += b"SEANDROIDENFORCE"

    open(out_path, "wb").write(out)

    print("wrote %s: %d bytes" % (out_path, len(out)))
    print("  kernel %d bytes (raw ARM64 Image, no gzip, no appended dtb)"
          % len(kernel))
    print("  ramdisk %d bytes (stock, untouched)" % len(ramdisk))
    print("  dt section %d bytes (DTBH v%d, %d boards, slot %d)"
          % (len(dt), version, len(entries), slot_size))
    print("  id %s" % img_id.hex())
    return 0


if __name__ == "__main__":
    sys.exit(main())
