#!/usr/bin/env python3
"""Runs ON the MiSTer: follow the HP9K425 debug ring in the LAN mailbox
(DDR3 0x1FF00000, see tapedbg.py) through /dev/mem and write every entry as
"index hex64" lines, so nothing is lost between ssh polls.

    python3 ringlog.py SECONDS OUT.txt [tape]     # "tape": skip the SPC events
"""
import mmap, os, struct, sys, time

secs, out = float(sys.argv[1]), sys.argv[2]
tape_only = len(sys.argv) > 3
fd = os.open('/dev/mem', os.O_RDONLY | os.O_SYNC)
m = mmap.mmap(fd, 0x1000, mmap.MAP_SHARED, mmap.PROT_READ, offset=0x1FF00000)
rd = lambda o: struct.unpack_from('<Q', m, o)[0]
last = rd(0x40) & 0xFFFFFFFF
lost = 0
end = time.time() + secs
with open(out, 'w') as f:
    while time.time() < end:
        n = rd(0x40) & 0xFFFFFFFF
        if n != last:
            if n - last > 256:
                lost += n - last - 256
                f.write('# lost %d\n' % (n - last - 256))
                last = n - 256
            for i in range(last, n):
                e = rd(0x100 + 8 * (i % 256))
                if tape_only and e >> 57 == 0x78:
                    continue
                if sys.argv[3:4] == ['apci'] and e >> 56 != 0xF3:
                    continue
                f.write('%d %016x\n' % (i, e))
            last = n
    f.write('# end, lost %d\n' % lost)
