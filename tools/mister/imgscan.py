#!/usr/bin/env python3
"""Find text in a raw disk image and print the surrounding block(s).

    python3 imgscan.py IMAGE PATTERN [PATTERN ...] [--before N] [--after N] [--max M]

Small files in FFS sit in one fragment, so a script or config file can be read
straight out of an unmounted (or even mounted, read-only) image.  For each hit
the text from the start of its 512-byte sector (or N bytes before) up to the
first NUL after it (at most --after bytes) is printed.
"""
import mmap
import sys


def main():
    args = sys.argv[1:]
    before, after, maxhits = 0, 4096, 3
    pats = []
    i = 0
    while i < len(args):
        a = args[i]
        if a == '--before': before = int(args[i + 1]); i += 2; continue
        if a == '--after': after = int(args[i + 1]); i += 2; continue
        if a == '--max': maxhits = int(args[i + 1]); i += 2; continue
        pats.append(a); i += 1
    img, pats = pats[0], [p.encode() for p in pats[1:]]
    with open(img, 'rb') as f:
        m = mmap.mmap(f.fileno(), 0, access=mmap.ACCESS_READ)
        for p in pats:
            pos, n = 0, 0
            while n < maxhits:
                hit = m.find(p, pos)
                if hit < 0: break
                start = hit - before if before else hit - (hit % 512)
                end = m.find(b'\0', hit, hit + after)
                end = hit + after if end < 0 else end
                print('==== %r at byte %d (sector %d)' % (p.decode(), hit, hit // 512))
                sys.stdout.write(m[start:end].decode('latin-1'))
                print('\n==== end')
                pos, n = hit + 1, n + 1


main()
