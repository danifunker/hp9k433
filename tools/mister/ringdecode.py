#!/usr/bin/env python3
"""Decode a ringlog.py capture (see tapedbg.py for the entry layout).

    python tools/mister/ringdecode.py LOG.txt [--skip-reads]
"""
import sys

OPS = {0x00: 'TUR', 0x01: 'REWIND', 0x03: 'REQ SENSE', 0x05: 'RD BLK LIM', 0x08: 'READ', 0x0A: 'WRITE',
       0x10: 'WRITE FM', 0x11: 'SPACE', 0x12: 'INQUIRY', 0x15: 'MODE SEL', 0x16: 'RESERVE', 0x17: 'RELEASE',
       0x19: 'ERASE', 0x1A: 'MODE SENSE', 0x1B: 'LOAD', 0x1E: 'PREVENT'}
skip = '--skip-reads' in sys.argv
run = 0
for line in open(sys.argv[1]):
    if line.startswith('#'):
        print(line.rstrip()); continue
    i, h = line.split(); e = int(h, 16)
    if e >> 57 == 0x78:
        continue
    if e >> 56 == 0xF3:
        # APCI0: {F3, kind, register, value, 0, time / 256 clocks}
        kind, rs, val = (e >> 52) & 0xF, (e >> 48) & 7, (e >> 40) & 0xFF
        name = ['RBR/THR', 'IER', 'IIR/FCR', 'LCR', 'MCR', 'LSR', 'MSR', 'SCR'][rs]
        what = {1: f'write {name} <- {val:02X}', 2: f'read  RBR -> {val:02X}', 3: f'read  LSR -> {val:02X}'}.get(kind, '?')
        print(f'#{i}  APCI0 {what:26s} t {(e & 0xFFFFFFFF) * 256 / 33e6 * 1e3:12.3f} ms')
        continue
    if e >> 56 == 0xF2:
        # disk-side target (IDs 0-2): {F2, unit, key, op, cdb1, cdb2, cdb4, status, asc}
        if run:
            print(f'   ... {run} good READs'); run = 0
        print(f'#{i}  ID {(e >> 52) & 0xF} op {(e >> 40) & 0xFF:02X}  cdb1 {(e >> 32) & 0xFF:02X} cdb2 {(e >> 24) & 0xFF:02X}'
              f' cdb4 {(e >> 16) & 0xFF:02X}  status {(e >> 8) & 0xFF:02X}  key {(e >> 48) & 0xF:X} asc {e & 0xFF:02X}')
        continue
    op, ln, stt = e >> 56, (e >> 48) & 0xFF, (e >> 40) & 0xFF
    key, asc = (e >> 36) & 0xF, (e >> 28) & 0xFF
    fl = ' '.join(f for f, b in (('FM', (e >> 27) & 1), ('EOM', (e >> 26) & 1), ('ILI', (e >> 25) & 1)) if b)
    if skip and op == 0x08 and stt == 0:
        run += 1; continue
    if run:
        print(f'   ... {run} good READs'); run = 0
    print(f'#{i}  {OPS.get(op, f"op {op:02X}"):10s} len {ln:3d}  status {stt:02X}  key {key:X} asc {asc:02X} {fl:9s} pos {e & 0xFFFFFF}')
if run:
    print(f'   ... {run} good READs')
