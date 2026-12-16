# reference/boot.img

Stock Samsung Galaxy J7 Prime (on7xelte) boot image used only as a layout
template by `scripts/make_bootimg.py`:

- header fields (page size, addresses, tags, os_version),
- kernel cmdline and extra cmdline,
- ramdisk bytes, kept verbatim,
- the `SEANDROIDENFORCE` footer and the AOSP boot id scheme.

The kernel (`Image`) and the DTB slots are replaced on every build.  The
file is never flashed as-is.

Layout of the generated image:

```
0x0000  header (1632 bytes, padded to page_size)
page   kernel section   -> raw ARM64 Image
align  ramdisk section  -> stock ramdisk, byte for byte
align  dt section       -> "DTBH" header (2048 bytes) + one slot per board revision
end    "SEANDROIDENFORCE"
```

SHA-256: `9150e6578fceb6975fb9e1bfb59a1c300ad9dc44b048e2c03d7e3d0c6bc868c3`
