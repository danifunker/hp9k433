#!/usr/bin/env python3
"""Manual names, comments and 4xx hardware names for the Apollo MD monitor in the upper
128 KB of the HP 9000/4xx boot ROM (0x20000-0x3FFFF).  Used by gen_rom425.py."""
import re

ENTRIES = [
    (0x21030, 'md_reset'),
]

PTR_TABLES = []

DATA = [
    (0x20000, 0x20400, 'ptr', None),          # MD exception vectors 0..255 (VBR = 0x20000)
    (0x38CEC, 0x38D2C, 'ptr', None),          # MD extension-hook table (0x0105, count, pointers)
    (0x3FFF0, 0x40000, 'ptr', None),          # hook-table pointer, pad, checksum adjust
]

NAMES = {
    0x21030: 'md_reset',
    0x38CEC: 'md_hook_table',
}

COMMENTS = {
    0x38CEC: 'MD extension-hook table: word 0x0105, word count, then count pointers',
    0x3FFF0: 'pointer to the MD extension-hook table; ext_hook_call(n) (0x1E3AC) jumps to entry n (1-based)',
}

BLOCKS = {
    0x20000: 'Apollo MD monitor (upper 128 KB).  Own exception vector table: reset SSP\n'
             '0xFFC007D0, PC 0x21030.  MD sets VBR = 0x20000 when it takes over.',
}

# 4xx-only internal I/O (names from the boot ROM strings and NetBSD/hp300 headers; refine
# as the hardware survey confirms them).
FIXED4XX = {
    0x400000: 'config EEPROM controller', 0x400001: 'EEPROM ID (reads 0)',
    0x400003: 'EEPROM control (0x53 unlock; b4 enabled)', 0x400005: 'EEPROM sec ID (reads 8; 0xCC unlock)',
    0x400007: 'EEPROM ctl +7', 0x41C000: 'FRODO utility chip', 0x41C0C0: 'FRODO IISR (b0=0: service switch)',
}


def hwname(a):
    if a is None:
        return None
    a &= 0xFFFFFFFF
    if a in FIXED4XX:
        return FIXED4XX[a]
    if 0x408000 <= a < 0x410000:
        return 'config EEPROM data byte %d' % ((a - 0x408001) // 2) if a & 1 else 'config EEPROM data (even)'
    if 0x41C000 <= a < 0x41E000:
        return 'FRODO +%x' % (a - 0x41C000)
    return None


def md_version(rom):
    m = re.search(rb'MD1[0-9] REV [0-9.]+', rom[0x20000:])
    return m.group().decode() if m else 'MD monitor'
