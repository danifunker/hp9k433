#!/usr/bin/env python3
"""List every hardware (non-ROM, non-RAM-global) absolute address a generated listing touches.

    python3 -I -B docs/disasm/tools/hwrefs.py LISTING.asm [lo hi] > out.txt

Counts direct `$xxxxxx.l` operands and the inferred `~addr` register-base comments, per address,
with the referencing code addresses (first few) and the access width.
"""
import re
import sys
from collections import defaultdict

LINE = re.compile(r'^([0-9a-f]{8})  [0-9a-f]+\s+(\S+)\s*(.*)$')
ABS = re.compile(r'\$([0-9a-f]{3,8})\.l')
TIL = re.compile(r'~([0-9a-f]{3,8})')


def region(a):
    for lo, hi, nm in [
        (0x200000, 0x400000, 'graphics frame buffer (DIO internal)'),
        (0x400000, 0x410000, 'config EEPROM'), (0x410000, 0x420000, '4xx utility (FRODO etc.)'),
        (0x420000, 0x430000, 'HIL 8042'), (0x430000, 0x470000, 'intio 43-46'),
        (0x470000, 0x480000, 'HP-IB'), (0x480000, 0x500000, 'intio 48-4F'),
        (0x500000, 0x510000, 'DMA'), (0x510000, 0x560000, 'intio 51-55 (video)'),
        (0x560000, 0x570000, 'internal graphics regs'), (0x570000, 0x5F0000, 'intio 57-5E'),
        (0x5F0000, 0x600000, 'sysregs / PTM'), (0x600000, 0x800000, 'DIO-I select codes'),
        (0x800000, 0x1000000, 'intio high'), (0x1000000, 0x20000000, 'DIO-II'),
            (0x20000000, 0xFF000000, 'high space')]:
        if lo <= a < hi:
            return nm
    return None


def main():
    path = sys.argv[1]
    lo = int(sys.argv[2], 0) if len(sys.argv) > 2 else 0
    hi = int(sys.argv[3], 0) if len(sys.argv) > 3 else 0x40000
    refs = defaultdict(list)
    for ln in open(path):
        m = LINE.match(ln)
        if not m:
            continue
        pc = int(m.group(1), 16)
        if not lo <= pc < hi:
            continue
        mn, rest = m.group(2), m.group(3)
        ops = rest.split(';')[0]
        cmt = rest.split(';', 1)[1] if ';' in rest else ''
        width = mn.split('.')[-1] if '.' in mn else '?'
        for x in ABS.findall(ops):
            a = int(x, 16)
            if region(a):
                refs[a].append((pc, mn, 'd'))
        for x in TIL.findall(cmt):
            a = int(x, 16)
            if region(a):
                refs[a].append((pc, mn, 'i'))
    by = defaultdict(list)
    for a in sorted(refs):
        by[region(a)].append(a)
    for rg in by:
        print('## %s' % rg)
        for a in by[rg]:
            r = refs[a]
            mns = sorted(set(x[1] for x in r))
            pcs = ' '.join('%05x%s' % (p, '' if k == 'd' else '?') for p, _, k in r[:8])
            print('  %08x  n=%-3d %-28s %s%s' % (a, len(r), ','.join(mns)[:28], pcs, ' ...' if len(r) > 8 else ''))
        print()


if __name__ == '__main__':
    main()
