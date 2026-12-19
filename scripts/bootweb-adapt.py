#!/usr/bin/env python3
# SPDX-License-Identifier: GPL-2.0-only
"""
Adapt the upstream ZWRT source tree to the lu-1991/BootWeb bootloader.

BootWeb (https://github.com/lu-1991/BootWeb) is a bare-metal web recovery
bootloader that replaces the vendor boot flow on ZTE ZX279131 / ZX279132 /
ZX279133 boards.  It owns one contiguous UBI region at the end of the 256 MiB
SPI-NAND (parallel Denali NAND on SG350H) and boots the FIT stored in the UBI
"kernel" volume:

    SoC / board              UBI start    UBI size     PEBs (128 KiB)
    ZX279133 (G7615AV5/...)  0x04700000   0x0b900000   568..2047 (185 MiB)
    ZX279132 (G7615/HX5)     0x03f00000   0x0c100000   504..2047 (193 MiB)
    SG350H (ZX279133 Star)   0x05800000   0x0a700000   704..2039 (167 MiB)

The upstream ZWRT DTS files describe different layouts (single UBI at
0x02700000, Syzygy dual-UBI on G7615, 211 MiB mtd-concat on SG350H, ...), so
this script rewrites the flash partition nodes of every supported profile to
the BootWeb layout, rebuilds the kernel image as a plain FIT (no 0x99999999
kernel1 wrapper) and teaches platform.sh to upgrade the UBI volumes
kernel/rootfs/rootfs_data instead of a raw kernel partition / kernel1 slot.

Usage: bootweb-adapt.py <openwrt-source-dir>

The script is idempotent: files that already carry the BootWeb layout are
left untouched.
"""

import os
import re
import sys

# ---------------------------------------------------------------------------
# BootWeb UBI geometry
# ---------------------------------------------------------------------------
UBI_133_START = "0x04700000"
UBI_133_SIZE = "0x0b900000"          # 185 MiB, 1480 PEBs
UBI_133_HALF = "0x05c80000"          # 92.5 MiB, 740 PEBs (concat half)
UBI_133_HALF2 = "0x0a380000"         # 0x04700000 + 0x05c80000

UBI_132_START = "0x03f00000"
UBI_132_SIZE = "0x0c100000"          # 193 MiB, 1544 PEBs

SG350H_START = "0x05800000"
SG350H_SIZE = "0x0a700000"           # 167 MiB, 1336 PEBs
SG350H_HALF = "0x05380000"           # 83.5 MiB, 668 PEBs
SG350H_HALF2 = "0x0ab80000"          # 0x05800000 + 0x05380000

# Profiles whose DTS uses one "ubi" partition (raw kernel + shared UBI).
NAND_UBI_PROFILES = {
    "zte_f7005mv3": "zx279133-zte-f7005mv3.dts",
    "zte_f7005tv3": "zx279133-zte-f7005tv3.dts",
    "zte_f7015tv3": "zx279133-zte-f7015tv3.dts",
    "zte_f7015uv3b": "zx279133-zte-f7015uv3b.dts",
    "zte_f7615uv3b": "zx279133-zte-f7615uv3b.dts",
    "zte_g7615av5": "zx279133-zte-g7615av5.dts",
    "zte_g7615v2": "zx279133-zte-g7615v2.dts",
    "zte_g7715v5": "zx279133-zte-g7715v5.dts",
    "skyworth_sk-d849n-cu": "zx279133-skyworth-d849n-cu.dts",
}

# Profiles whose DTS uses an mtd-concat of two partition spans.
CONCAT_PROFILES = {
    "star_sg350h": "zx279133-star-sg350h.dts",
}

# Partitions that fall inside the BootWeb UBI region and must be dropped.
DROP_PARTITIONS = {
    "zx279133-zte-f7005tv3.dts": ["bbt_reserved"],
    "zx279133-zte-f7015uv3b.dts": ["bbt_reserved"],
    "zx279133-zte-f7615uv3b.dts": ["bbt_reserved"],
    "zx279133-zte-g7615v2.dts": ["bbt_reserved"],
}

# Profiles kept on the stock ZWRT layout (still built, just not BootWeb-adapted):
#   * zte_zxslc-sr1010 / -max : 128 MiB SPI-NAND, smaller than BootWeb's
#     ZX279133 185 MiB UBI region (0x04700000..0x10000000).
#   * cmdc_hx5-9salite / skyworth_sk-d840n : SG350H-style zxboot layout whose
#     "others"/"parameter tags" live at 0x04200000/0x04800000, i.e. inside
#     BootWeb-133's UBI region; BootWeb has no matching layout for them yet.
STOCK_PROFILES = [
    "zte_zxslc-sr1010",
    "zte_zxslc-sr1010-max",
    "cmdc_hx5-9salite",
    "skyworth_sk-d840n",
]


# ---------------------------------------------------------------------------
# DTS helpers
# ---------------------------------------------------------------------------
PART_RE = re.compile(
    r"(?P<pre>[ \t]*(?:[A-Za-z_][\w]*:\s*)?partition@[0-9a-f]+[ \t]*\{)"
    r"(?P<body>[^{}]*?)"
    r"(?P<end>\};)",
    re.S,
)


def _sub_reg(body, new_reg):
    new_body, n = re.subn(r"reg\s*=\s*<[^>]*>;", "reg = <%s>;" % new_reg, body)
    if n != 1:
        raise RuntimeError("expected exactly one reg property, found %d" % n)
    return new_body


def _rename_node(pre, new_addr):
    return re.sub(r"partition@[0-9a-f]+", "partition@" + new_addr, pre, count=1)


def set_label_reg(text, label, new_reg, new_addr=None):
    """Rewrite reg of every partition node carrying label = "<label>"."""
    out = []
    pos = 0
    count = 0
    needle = 'label = "%s";' % label
    for m in PART_RE.finditer(text):
        if needle not in m.group("body"):
            continue
        pre = m.group("pre")
        if new_addr:
            pre = _rename_node(pre, new_addr)
        out.append(text[pos:m.start()])
        out.append(pre + _sub_reg(m.group("body"), new_reg) + m.group("end"))
        pos = m.end()
        count += 1
    out.append(text[pos:])
    return "".join(out), count


def delete_partition(text, label):
    """Remove every partition node carrying label = "<label>"."""
    needle = 'label = "%s";' % label
    removed = 0
    pieces = []
    pos = 0
    for m in PART_RE.finditer(text):
        if needle not in m.group("body"):
            continue
        start = m.start()
        # Also swallow the whole line(s) of the removed block.
        line_start = text.rfind("\n", 0, start) + 1
        end = m.end()
        if text[end:end + 1] == "\n":
            end += 1
        prev_blank = line_start > 0 and text[line_start - 1:line_start] == "\n"
        next_nl = text.find("\n", end)
        next_line = text[end:next_nl if next_nl >= 0 else len(text)].strip()
        if prev_blank and next_line.startswith("};"):
            # Removed the last partition before a closing brace: drop the
            # blank separator line that was in front of it.
            line_start -= 1
        elif prev_blank and text[end:end + 1] == "\n":
            # Two blank lines would be left behind: keep only one.
            end += 1
        pieces.append(text[pos:line_start])
        pos = end
        removed += 1
    pieces.append(text[pos:])
    return "".join(pieces), removed


def find_node_block(text, name_re):
    """Return (start, end) of a brace-delimited node block matching name_re."""
    m = re.search(name_re, text)
    if not m:
        return None
    i = text.find("{", m.end() - 1 if text[m.end() - 1:m.end()] == "{" else m.end())
    if i < 0:
        return None
    depth = 0
    for j in range(i, len(text)):
        if text[j] == "{":
            depth += 1
        elif text[j] == "}":
            depth -= 1
            if depth == 0:
                end = j + 1
                if text[end:end + 1] == ";":
                    end += 1
                return m.start(), end
    return None


def adapt_nand_ubi(text, fname):
    """ZX279133 single-UBI boards: move ubi to 0x04700000 / 185 MiB."""
    text, n = set_label_reg(text, "ubi", "%s %s" % (UBI_133_START, UBI_133_SIZE),
                            new_addr="4700000")
    if n != 1:
        raise RuntimeError("%s: expected 1 ubi partition, found %d" % (fname, n))
    for label in DROP_PARTITIONS.get(fname, []):
        text, n = delete_partition(text, label)
        if n == 0:
            raise RuntimeError("%s: partition %s not found" % (fname, label))
    return text


def adapt_concat(text, fname, start, size, half, half2, force_parallel=False):
    """mtd-concat boards: retarget both concat members and the concat size."""
    text, n0 = set_label_reg(text, "ubiconcat0", "%s %s" % (start, half))
    text, n1 = set_label_reg(text, "ubiconcat1", "%s %s" % (half2, half))
    if n0 < 1 or n1 < 1 or n0 != n1:
        raise RuntimeError("%s: ubiconcat0/1 occurrences mismatch (%d/%d)" % (fname, n0, n1))
    # The concat node's own "ubi" partition is sized from its members.
    text, n = set_label_reg(text, "ubi", "0x00000000 %s" % size)
    if n < 1:
        raise RuntimeError("%s: concat ubi partition not found" % fname)
    if force_parallel:
        # SG350H is a parallel-NAND (Denali) board: make the parallel concat
        # unconditional, matching BootWeb's runtime FDT patch.
        blk = find_node_block(text, r"(?m)^[ \t]*ubi-concat\s*\{")
        if not blk:
            raise RuntimeError("%s: ubi-concat node not found" % fname)
        a, b = blk
        seg = text[a:b]
        seg = re.sub(r"(zte,boot-mode-mask\s*=\s*<)[^>]*(>;)", r"\g<1>0x0\g<2>", seg)
        seg = re.sub(r"(zte,boot-mode-match\s*=\s*<)[^>]*(>;)", r"\g<1>0x0\g<2>", seg)
        text = text[:a] + seg + text[b:]
    for label in DROP_PARTITIONS.get(fname, []):
        text, n = delete_partition(text, label)
        if n == 0:
            raise RuntimeError("%s: partition %s not found" % (fname, label))
    return text


def adapt_g7615(text, fname):
    """ZX279132 G7615: replace Syzygy dual-UBI with one 193 MiB ubi node."""
    # Remove the two Syzygy UBI partitions and the trailing BBT reserve.
    for label in ("rootfs", "rootfs_data", "bbt_reserved"):
        text, n = delete_partition(text, label)
        if n != 1:
            raise RuntimeError("%s: expected 1 %s partition, found %d" % (fname, label, n))

    # Insert the new ubi partition right after the "bootmeta" partition.
    m = None
    for cand in PART_RE.finditer(text):
        if 'label = "bootmeta";' in cand.group("body"):
            m = cand
            break
    if not m:
        raise RuntimeError("%s: bootmeta partition not found" % fname)

    # Indentation of the existing partition nodes (tabs).
    indent = re.match(r"[ \t]*", m.group("pre")).group(0)
    node = (
        indent + "partition@3f00000 {\n"
        + indent + "\tcompatible = \"linux,ubi\";\n"
        + indent + "\tlabel = \"ubi\";\n"
        + indent + "\treg = <%s %s>;\n" % (UBI_132_START, UBI_132_SIZE)
        + indent + "};"
    )
    after = text[m.end():].lstrip("\n")
    return text[:m.end()] + "\n\n" + node + "\n" + after


# ---------------------------------------------------------------------------
# pon-onus.mk / platform.sh helpers
# ---------------------------------------------------------------------------
OLD_ZXBOOT_KERNEL = (
    "  KERNEL = kernel-bin | gzip | fit gzip $$(KDIR)/image-$$(firstword $$(DEVICE_DTS)).dtb "
    "| zte-onu-kernel-slot 0x2000000"
)
NEW_ZXBOOT_KERNEL = (
    "  KERNEL = kernel-bin | gzip | fit gzip $$(KDIR)/image-$$(firstword $$(DEVICE_DTS)).dtb"
)

G7615_DEVICE_NEW = """define Device/zte_g7615
  $(Device/zte-xgpon-onu-nand-ubi)
  DEVICE_VENDOR := ZTE
  DEVICE_MODEL := ZXHN G7615
  DEVICE_DTS := zx279132-zte-g7615
  DEVICE_DTS_CONFIG := conf@132SG
  KERNEL_SIZE := 16384k
  KERNEL_INITRAMFS = kernel-bin | gzip | fit-64bit gzip $$(KDIR)/image-$$(firstword $$(DEVICE_DTS)).dtb with-initrd
  KERNEL = kernel-bin | gzip | fit-64bit gzip $$(KDIR)/image-$$(firstword $$(DEVICE_DTS)).dtb
  DEVICE_PACKAGES += \\
\tkmod-mt7915e \\
\tkmod-mt7916-firmware \\
\twpad-openssl \\
\tzte-wlan-caldata \\
\tzte-meshd \\
\tluci-app-zte-mesh
  # BootWeb: single 193 MiB UBI @ 0x03f00000 replaces the Syzygy dual-UBI
  # layout (rootfs UBI + dedicated rootfs_data UBI).  Keep zte,g7615-cmcc and
  # zte,hx5-fm1pro OUT of SUPPORTED_DEVICES: stock-partition builds use those
  # board_names and must not accept this BootWeb-only layout.
  SUPPORTED_DEVICES += zte,g7615 zte,g7615-cu zte,g7615-ct
endef"""

PLATFORM_HELPERS = r'''
# ---------------------------------------------------------------------------
# BootWeb bootloader (lu-1991/BootWeb)
#
# BootWeb loads the FIT from the UBI "kernel" volume and owns one contiguous
# UBI region at the end of the flash, so sysupgrade must rewrite the UBI
# volumes (kernel / rootfs / rootfs_data) instead of a raw kernel MTD
# partition or the zxboot kernel1 slot.  The BootWeb layout is recognised by
# a "kernel" UBI volume on the "ubi" MTD partition.
# ---------------------------------------------------------------------------
zte_bootweb_ubi_has_kernel() {
	local mtd mtdnum ubidevdir voldir

	mtd="$(find_mtd_index ubi)" || return 1
	[ -n "$mtd" ] || return 1
	for ubidevdir in /sys/class/ubi/ubi*; do
		[ -d "$ubidevdir" ] || continue
		mtdnum="$(cat "$ubidevdir/mtd_num" 2>/dev/null)"
		[ "$mtdnum" = "$mtd" ] || continue
		for voldir in "$ubidevdir"_*; do
			[ -d "$voldir" ] || continue
			[ "$(cat "$voldir/name" 2>/dev/null)" = "kernel" ] && return 0
		done
	done
	return 1
}

zte_bootweb_check_kernel() {
	local kfile="$1" magic fit_magic

	magic="$(dd if="$kfile" bs=16 count=1 2>/dev/null | hexdump -v -n 16 -e '1/1 "%02x"')"
	if [ "$magic" = "999999994444444455555555aaaaaaaa" ]; then
		fit_magic="$(dd if="$kfile" bs=16 skip=30 count=1 2>/dev/null | hexdump -v -n 4 -e '1/1 "%02x"')"
		[ "$fit_magic" = "d00dfeed" ]
		return $?
	fi
	[ "${magic#d00dfeed}" != "$magic" ]
}

zte_bootweb_check_image() {
	local img="$1" board cmd board_dir ktmp="/tmp/bootweb-kcheck.$$"
	local rootfs_sz rootfs_type

	[ -n "$(find_mtd_index ubi)" ] || {
		v "BootWeb: ubi MTD partition not found"
		return 1
	}

	board="$(zte_board_name)"
	nand_do_platform_check "$board" "$img" || return 1

	cmd="$(identify_if_gzip "$img")cat"
	board_dir="$($cmd < "$img" | tar tf - 2>/dev/null | grep -m 1 '^sysupgrade-.*/$')"
	board_dir="${board_dir%/}"
	if [ -z "$board_dir" ]; then
		v "sysupgrade tar is missing sysupgrade-<board>/ directory"
		return 1
	fi

	rootfs_sz="$( ($cmd < "$img" | tar xOf - "$board_dir/root" | wc -c) 2>/dev/null )"
	rootfs_type="$(identify_tar "$img" "$cmd" "$board_dir/root")"
	if [ -z "$rootfs_sz" ] || [ "$((rootfs_sz))" -le 0 ] || [ "$rootfs_type" != "squashfs" ]; then
		v "BootWeb requires a SquashFS rootfs in $board_dir/root (type=${rootfs_type:-none})"
		return 1
	fi

	if ! $cmd < "$img" | tar xOf - "$board_dir/kernel" > "$ktmp" 2>/dev/null || [ ! -s "$ktmp" ]; then
		rm -f "$ktmp"
		v "sysupgrade tar is missing $board_dir/kernel"
		return 1
	fi
	zte_bootweb_check_kernel "$ktmp" || {
		rm -f "$ktmp"
		v "sysupgrade tar kernel is not a valid FIT image"
		return 1
	}
	rm -f "$ktmp"
	return 0
}

zte_bootweb_do_upgrade() {
	local img="$1"

	# CI_SKIP_KERNEL_MTD: never touch a raw "kernel" MTD partition, write the
	# FIT into the UBI "kernel" volume BootWeb boots from.
	CI_KERNPART="kernel"
	CI_SKIP_KERNEL_MTD=1
	CI_UBIPART="ubi"
	nand_do_upgrade "$img"
}

'''

CHECK_HOOK = r'''			rdata="$(find_mtd_index rootfs_data)"
			if [ -n "$ubi" ] && zte_bootweb_ubi_has_kernel; then
				if ! zte_mtd_is_writeable "$ubi"; then
					v "flash upgrade disabled: ubi (mtd${ubi}) is read-only"
					return 1
				fi
				zte_bootweb_check_image "$1"
				return $?
			fi
'''

UPGRADE_HOOK = r'''			rdata="$(find_mtd_index rootfs_data)"
			if [ -n "$ubi" ] && zte_bootweb_ubi_has_kernel; then
				if ! zte_mtd_is_writeable "$ubi"; then
					v "flash upgrade disabled: ubi (mtd${ubi}) is read-only"
					return 1
				fi
				zte_bootweb_do_upgrade "$1" || {
					v "BootWeb UBI firmware flash failed"
					return 1
				}
				return 0
			fi
'''


def patch_pon_onus(path):
    src = open(path, encoding="utf-8").read()
    if "BootWeb: single 193 MiB UBI" in src and OLD_ZXBOOT_KERNEL not in src:
        return "already adapted"
    if src.count(OLD_ZXBOOT_KERNEL) != 1:
        raise RuntimeError("pon-onus.mk: zxboot-ubi KERNEL line not found")
    src = src.replace(OLD_ZXBOOT_KERNEL, NEW_ZXBOOT_KERNEL)

    m = re.search(r"define Device/zte_g7615\n.*?\nendef", src, re.S)
    if not m:
        raise RuntimeError("pon-onus.mk: Device/zte_g7615 block not found")
    src = src[:m.start()] + G7615_DEVICE_NEW + src[m.end():]
    open(path, "w", encoding="utf-8", newline="\n").write(src)
    return "patched"


def patch_platform_sh(path):
    src = open(path, encoding="utf-8").read()
    if "zte_bootweb_do_upgrade" in src:
        return "already adapted"
    anchor = "platform_check_image() {\n"
    if src.count(anchor) != 1:
        raise RuntimeError("platform.sh: platform_check_image anchor not found")
    src = src.replace(anchor, PLATFORM_HELPERS + anchor, 1)

    # Two hooks: one in platform_check_image, one in platform_do_upgrade.
    marker = '\t\t\trdata="$(find_mtd_index rootfs_data)"\n'
    first = src.find(marker)
    if first < 0:
        raise RuntimeError("platform.sh: rdata anchor not found")
    second = src.find(marker, first + 1)
    if second < 0:
        raise RuntimeError("platform.sh: second rdata anchor not found")
    # Insert the later (platform_do_upgrade) hook first to keep offsets valid.
    src = src[:second] + UPGRADE_HOOK + src[second + len(marker):]
    src = src[:first] + CHECK_HOOK + src[first + len(marker):]
    open(path, "w", encoding="utf-8", newline="\n").write(src)
    return "patched"


# ---------------------------------------------------------------------------
# Verification
# ---------------------------------------------------------------------------
def _parse_parts(path):
    text = open(path, encoding="utf-8").read()
    parts = []
    for m in PART_RE.finditer(text):
        body = m.group("body")
        if "reg =" not in body:
            continue
        reg = re.search(r"reg\s*=\s*<([^>]*)>", body)
        vals = reg.group(1).split()
        if len(vals) != 2:
            continue
        addr, size = int(vals[0], 16), int(vals[1], 16)
        label = re.search(r'label\s*=\s*"([^"]*)"', body)
        parts.append((addr, size, label.group(1) if label else "?"))
    return parts


def verify_dts(path, expect_ubi_start, expect_ubi_size, concat=False, concat_half=None):
    """Parse partition nodes and check geometry / overlaps."""
    parts = _parse_parts(path)
    if not parts:
        raise RuntimeError("%s: no partitions parsed" % path)

    # The concat node's own "ubi" partition lives at offset 0 (relative to the
    # concatenated MTD), so keep it out of the flash-overlap accounting.
    virtual_ubi = sorted(set(p for p in parts if p[2] == "ubi" and p[0] == 0))
    # Dedupe: concat boards describe the same flash map on &nand and &spifc.
    real = sorted(set(p for p in parts if not (p[2] == "ubi" and p[0] == 0)))

    parts_sorted = sorted(real)
    prev_end = 0
    for addr, size, label in parts_sorted:
        if addr < prev_end:
            raise RuntimeError("%s: partition %s overlaps previous (0x%x < 0x%x)"
                               % (path, label, addr, prev_end))
        prev_end = addr + size
    if prev_end > 0x10000000:
        raise RuntimeError("%s: partitions exceed 256 MiB (0x%x)" % (path, prev_end))

    if concat:
        if len(virtual_ubi) != 1:
            raise RuntimeError("%s: expected 1 concat ubi partition, got %d"
                               % (path, len(virtual_ubi)))
        if virtual_ubi[0][1] != expect_ubi_size:
            raise RuntimeError("%s: concat ubi size 0x%x != 0x%x"
                               % (path, virtual_ubi[0][1], expect_ubi_size))
        members = {p[2]: p for p in real if p[2] in ("ubiconcat0", "ubiconcat1")}
        if len(members) != 2:
            raise RuntimeError("%s: expected ubiconcat0/1 members, got %s"
                               % (path, list(members)))
        m0, m1 = members["ubiconcat0"], members["ubiconcat1"]
        if m0[0] != expect_ubi_start or m0[1] != concat_half:
            raise RuntimeError("%s: ubiconcat0 0x%x+0x%x mismatch" % (path, m0[0], m0[1]))
        if m1[0] != expect_ubi_start + concat_half or m1[1] != concat_half:
            raise RuntimeError("%s: ubiconcat1 0x%x+0x%x mismatch" % (path, m1[0], m1[1]))
    else:
        ubi = [p for p in real if p[2] == "ubi"]
        if len(ubi) != 1:
            raise RuntimeError("%s: expected exactly one ubi partition, got %d"
                               % (path, len(ubi)))
        if ubi[0][0] != expect_ubi_start or ubi[0][1] != expect_ubi_size:
            raise RuntimeError("%s: ubi reg 0x%x+0x%x != expected 0x%x+0x%x"
                               % (path, ubi[0][0], ubi[0][1], expect_ubi_start, expect_ubi_size))
        if ubi[0][0] + ubi[0][1] > 0x10000000:
            raise RuntimeError("%s: ubi partition exceeds 256 MiB" % path)


def main():
    if len(sys.argv) != 2:
        print("Usage: bootweb-adapt.py <openwrt-source-dir>", file=sys.stderr)
        return 2
    src = os.path.abspath(sys.argv[1])
    dts_dir = os.path.join(src, "target/linux/zte/files/arch/arm64/boot/dts/zte")
    if not os.path.isdir(dts_dir):
        print("DTS directory not found: %s" % dts_dir, file=sys.stderr)
        return 1

    changed = []
    for prof, fname in NAND_UBI_PROFILES.items():
        path = os.path.join(dts_dir, fname)
        text = open(path, encoding="utf-8").read()
        if "/* [BootWeb]" in text:
            print("  = %s already adapted" % fname)
        else:
            new = adapt_nand_ubi(text, fname)
            new = "/* [BootWeb] flash layout adapted by lu-1991/ZWRT-BootWeb-CI */\n" + new
            open(path, "w", encoding="utf-8", newline="\n").write(new)
            changed.append(fname)
            print("  + %s -> ubi %s + %s" % (fname, UBI_133_START, UBI_133_SIZE))
        verify_dts(path, int(UBI_133_START, 16), int(UBI_133_SIZE, 16))

    for prof, fname in CONCAT_PROFILES.items():
        path = os.path.join(dts_dir, fname)
        text = open(path, encoding="utf-8").read()
        if "/* [BootWeb]" in text:
            print("  = %s already adapted" % fname)
        else:
            if prof == "star_sg350h":
                new = adapt_concat(text, fname, SG350H_START, SG350H_SIZE,
                                   SG350H_HALF, SG350H_HALF2, force_parallel=True)
                exp_start, exp_size = int(SG350H_START, 16), int(SG350H_SIZE, 16)
            else:
                new = adapt_concat(text, fname, UBI_133_START, UBI_133_SIZE,
                                   UBI_133_HALF, UBI_133_HALF2)
                exp_start, exp_size = int(UBI_133_START, 16), int(UBI_133_SIZE, 16)
            new = "/* [BootWeb] flash layout adapted by lu-1991/ZWRT-BootWeb-CI */\n" + new
            open(path, "w", encoding="utf-8", newline="\n").write(new)
            changed.append(fname)
            print("  + %s -> mtd-concat ubi %s + %s" % (fname, hex(exp_start), hex(exp_size)))
        if prof == "star_sg350h":
            verify_dts(path, int(SG350H_START, 16), int(SG350H_SIZE, 16),
                       concat=True, concat_half=int(SG350H_HALF, 16))
        else:
            verify_dts(path, int(UBI_133_START, 16), int(UBI_133_SIZE, 16),
                       concat=True, concat_half=int(UBI_133_HALF, 16))

    # G7615 (ZX279132 Syzygy dual-UBI -> single UBI)
    fname = "zx279132-zte-g7615.dts"
    path = os.path.join(dts_dir, fname)
    text = open(path, encoding="utf-8").read()
    if "/* [BootWeb]" in text:
        print("  = %s already adapted" % fname)
    else:
        new = adapt_g7615(text, fname)
        new = "/* [BootWeb] flash layout adapted by lu-1991/ZWRT-BootWeb-CI */\n" + new
        open(path, "w", encoding="utf-8", newline="\n").write(new)
        changed.append(fname)
        print("  + %s -> ubi %s + %s" % (fname, UBI_132_START, UBI_132_SIZE))
    verify_dts(path, int(UBI_132_START, 16), int(UBI_132_SIZE, 16))

    pon = os.path.join(src, "target/linux/zte/image/pon-onus.mk")
    print("  pon-onus.mk: %s" % patch_pon_onus(pon))
    plat = os.path.join(src, "target/linux/zte/base-files/lib/upgrade/platform.sh")
    print("  platform.sh: %s" % patch_platform_sh(plat))

    print("BootWeb adaptation complete: %d DTS file(s) updated, stock layout kept for: %s"
          % (len(changed), ", ".join(STOCK_PROFILES)))
    return 0


if __name__ == "__main__":
    sys.exit(main())
