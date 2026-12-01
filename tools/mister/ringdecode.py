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
    if e >> 56 == 0xF1:
        # kernel watch (hp425_top DEBUG_KWATCH): {F1, index, 0, SR, time / 256 clocks}
        kw = ['KBD mouse packet', 'DXM add: on the list', 'DXM add: duplicate', 'PREEMPT', 'DISPATCH',
              'DXM helper woke', 'DXM helper calls a callback', 'TERM_$ENQUEUE_TPAD', 'TPAD_$DATA', 'EC_$WAITN sleeps']
        k = (e >> 52) & 0xF
        print(f'#{i}  KW {kw[k] if k < len(kw) else k:28s} sr {(e >> 32) & 0xFFFF:04X}  t {(e & 0xFFFFFFFF) * 256 / 33e6 * 1e3:12.3f} ms')
        continue
    if e >> 57 == 0x78:
        continue
    if e >> 56 == 0xF3:
        # APCI0: {F3, kind, register, value, 0, time / 256 clocks}
        kind, rs, val = (e >> 52) & 0xF, (e >> 48) & 7, (e >> 40) & 0xFF
        name = ['RBR/THR', 'IER', 'IIR/FCR', 'LCR', 'MCR', 'LSR', 'MSR', 'SCR'][rs]
        what = {1: f'write {name} <- {val:02X}', 2: f'read  RBR -> {val:02X}', 3: f'read  LSR -> {val:02X}'}.get(kind, '?')
        print(f'#{i}  APCI0 {what:26s} t {(e & 0xFFFFFFFF) * 256 / 33e6 * 1e3:12.3f} ms')
        continue
    if e >> 56 == 0xF4:
        # Catseye mover start (each distinct kind once, see catseye.sv)
        print(f'#{i}  CATS move  rugsc {(e >> 48) & 0xFF:02X} trr {(e >> 40) & 0xFF:02X} trrctl {(e >> 32) & 0xFF:02X}'
              f' vb {(e >> 24) & 0xFF:02X} fben {(e >> 16) & 0xFF:02X} wrr0 {(e >> 12) & 0xF:X} wrr7 {(e >> 8) & 0xF:X}'
              f' pm[15:12] {(e >> 4) & 0xF:X} topcat {(e >> 3) & 1} bank {(e >> 2) & 1} clip {(e >> 1) & 1} bitmode {e & 1}')
        continue
    if e >> 56 == 0xF5:
        print(f'#{i}       ...   color {(e >> 48) & 0xFF:02X} pm[11:8] {(e >> 44) & 0xF:X} w {(e >> 32) & 0xFFF} h {(e >> 20) & 0xFFF}'
              f' dx {(e >> 8) & 0xFFF} dy ~{(e & 0xFF) << 4}')
        continue
    if e >> 56 == 0xF8:
        sg = lambda v: v - 8192 if v & 4096 else v
        print(f'#{i}       ...   W {sg((e >> 39) & 0x1FFF)} H {sg((e >> 26) & 0x1FFF)} SX {sg((e >> 13) & 0x1FFF)} SY {sg(e & 0x1FFF)}')
        continue
    if e >> 56 == 0xF9:
        sg = lambda v: v - 8192 if v & 4096 else v
        print(f'#{i}       ...   colour {(e >> 48) & 0xFF:02X} X {sg((e >> 35) & 0x1FFF)} DX {sg((e >> 22) & 0x1FFF)} DY {sg((e >> 9) & 0x1FFF)} linetype {e & 0x1FF:03X}')
        continue
    if e >> 56 == 0xFA:
        print(f'#{i}       ...   data {(e >> 24) & 0xFFFFFFFF:08X} prr bank0 planes 0-3 {(e >> 8) & 0xFFFF:04X} bank1 planes 0-1 {e & 0xFF:02X}')
        continue
    if e >> 56 == 0xF6:
        print(f'#{i}  CATS host write  acntl {(e >> 48) & 0xFF:02X} fben0 {(e >> 40) & 0xFF:02X} fben1 {(e >> 32) & 0xFF:02X}'
              f' prr0 {(e >> 28) & 0xF:X} prr7 {(e >> 24) & 0xF:X} be {(e >> 20) & 0xF:X} addr {((e >> 1) & 0x7FFFF) << 2:06X}')
        continue
    if e >> 56 == 0xF7:
        print(f'#{i}  CATS unknown reg +{0x4000 + (((e >> 18) & 0x7FF) << 1):04X} be {(e >> 16) & 3} <- {e & 0xFFFF:04X}')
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
