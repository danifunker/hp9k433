#!/usr/bin/env python3
"""Pull the data stream out of an Apollo SR10.4 cartridge tape file (cptape
.ct image, 512-byte blocks): each block is a 32-byte header (block number
first), then sub-records {u16 tag, u16 length, u16 x, length bytes} packed to
the end of the block: tag 1 is data, tag 0 a file header (skipped).  The stream
is the concatenated data payloads.

    python -I tools/domain/wbak_stream.py TAPE.ct FIRST_BLOCK LAST_BLOCK OUT.bin [--map MAP.txt]

MAP.txt gets "stream_offset block block_offset" for each sub-record.
"""
import struct
import sys


def stream(tape, first, last):
    out = bytearray()
    spans = []
    for b in range(first, last + 1):
        blk = tape[b * 512:(b + 1) * 512]
        pos = 32
        while pos + 6 <= 512:
            tag, n, x = struct.unpack('>HHH', blk[pos:pos + 6])
            if n == 0 or pos + 6 + n > 512:
                break
            if tag == 1:                        # data; other tags (0: a file header) are skipped
                spans.append((len(out), b, pos + 6))
                out += blk[pos + 6:pos + 6 + n]
            pos += 6 + n
    return bytes(out), spans


if __name__ == '__main__':
    a = sys.argv[1:]
    tape = open(a[0], 'rb').read()
    data, spans = stream(tape, int(a[1]), int(a[2]))
    open(a[3], 'wb').write(data)
    if '--map' in a:
        with open(a[a.index('--map') + 1], 'w') as m:
            for s in spans:
                m.write('%d %d %d\n' % s)
    print(f'{len(data)} bytes from {len(spans)} sub-records')
