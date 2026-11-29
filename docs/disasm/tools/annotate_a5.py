#!/usr/bin/env python3
"""Post-pass for the MD listing: resolve Apollo C's A5-relative string/data pool references.

    python3 -I -B docs/disasm/tools/annotate_a5.py ROM_BE.bin LISTING.asm OUT.asm

MD routines load a pool base with `lea dat_XXXXX, A5` (or `lea $XXXXX.l, A5`) near their
prologue and then address strings as `($d,A5)`.  This pass tracks the last A5 base per routine
(reset at every `link`/label that starts a sub_) and appends `; A5+d = 0xADDR "text"` to the
instruction.  Only addresses inside the ROM are resolved; strings are shown when printable.
"""
import re
import sys

LINE = re.compile(r'^([0-9a-f]{8})  ([0-9a-f]+)\s+(\S+)\s*(.*)$')
LEA5 = re.compile(r'^(?:dat_|loc_|sub_|h_)?\$?([0-9a-f]+)(?:\.l)?, A5$')
REF5 = re.compile(r'\((-?)\$([0-9a-f]+),A5\)')


def cstr(rom, a, n=60):
    b = rom[a:a + n]
    z = b.find(b'\0')
    if z >= 0:
        b = b[:z]
    if len(b) >= 2 and all(32 <= c < 127 or c in (9, 10, 13) for c in b):
        s = b.decode().replace('\n', '\\n').replace('\r', '\\r').replace('\t', '\\t')
        return '"%s"' % s
    return None


def main():
    rom = open(sys.argv[1], 'rb').read()
    out = []
    base = None
    hits = 0
    for ln in open(sys.argv[2]):
        ln = ln.rstrip('\n')
        if ln.startswith('sub_') or ln.startswith('md_') or ln.startswith('h_'):
            base = None
        m = LINE.match(ln)
        if m:
            mn, rest = m.group(3), m.group(4)
            ops = rest.split(';')[0].strip()
            if mn == 'link':
                base = None
            lm = LEA5.match(ops)
            if mn == 'lea' and lm:
                base = int(lm.group(1), 16)
            elif base is not None:
                for sg, d in REF5.findall(ops):
                    off = -int(d, 16) if sg else int(d, 16)
                    a = base + off
                    if 0 <= a < len(rom):
                        s = cstr(rom, a)
                        note = 'A5%+d = 0x%05x' % (off, a) + (' ' + s if s else '')
                        ln = ln + ('  ; ' if ';' not in rest else '  ') + note
                        hits += 1
                if re.search(r',\s*A5$', ops) and mn not in ('lea', 'pea', 'cmpa.l', 'cmp.l', 'tst.l'):
                    base = None
        out.append(ln)
    open(sys.argv[3], 'w').write('\n'.join(out) + '\n')
    print('A5 references resolved:', hits)


if __name__ == '__main__':
    main()
