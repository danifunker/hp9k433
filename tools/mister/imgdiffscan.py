#!/usr/bin/env python3
"""Print hits of PATTERN in NEW whose 512-byte sector differs from the same
sector in OLD: the copies a boot has just written (e.g. this boot's rc.log).

    python3 imgdiffscan.py OLD NEW PATTERN [--after N]
"""
import mmap
import sys

old, new, pat = sys.argv[1], sys.argv[2], sys.argv[3].encode()
after = int(sys.argv[sys.argv.index('--after') + 1]) if '--after' in sys.argv else 1500
with open(old, 'rb') as fo, open(new, 'rb') as fn:
    mo = mmap.mmap(fo.fileno(), 0, access=mmap.ACCESS_READ)
    mn = mmap.mmap(fn.fileno(), 0, access=mmap.ACCESS_READ)
    pos = 0
    while True:
        hit = mn.find(pat, pos)
        if hit < 0:
            break
        s = hit - hit % 512
        if mn[s:s + 512] != mo[s:s + 512]:
            end = mn.find(b'\0', hit, hit + after)
            end = hit + after if end < 0 else end
            print('==== new at byte %d (sector %d)' % (hit, hit // 512))
            sys.stdout.write(mn[s:end].decode('latin-1'))
            print('\n==== end')
        pos = hit + 1
