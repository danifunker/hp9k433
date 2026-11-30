#!/usr/bin/env python3
"""Read the HP9K425 core's debug words from the LAN mailbox in DDR3
(ARM physical 0x1FF00000, rtl/lan_wire.sv) over ssh with devmem, and decode.

    python tools/mister/tapedbg.py [--host root@192.168.99.92] [--key ~/.ssh/mister_only] [-n 32]

  +$0040  count of tape commands finished
  +$0048  live tape word (every 10 ms): state, SCSI bus lines, HPS request, position
  +$0050  live machine word: the MD LED code, the last device access
  +$0058  the SPC's state;  +$0060  the CPU: {IR, SR, PC}
  +$0100  ring of the last 32 tape commands (slot = count mod 32)
"""
import argparse
import os
import subprocess

BASE = 0x1FF00000

OPS = {0x00: 'TUR', 0x01: 'REWIND', 0x03: 'REQ SENSE', 0x05: 'RD BLK LIM', 0x08: 'READ', 0x0A: 'WRITE',
       0x10: 'WRITE FM', 0x11: 'SPACE', 0x12: 'INQUIRY', 0x15: 'MODE SEL', 0x19: 'ERASE', 0x1A: 'MODE SENSE',
       0x1B: 'LOAD'}
KINDS = ['BERR', 'STUB', 'SYS', 'LED', 'ROMW', 'IO8', 'IO16', '?']


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument('--host', default='root@192.168.99.92')
    ap.add_argument('--key', default=os.path.expanduser('~/.ssh/mister_only'))
    ap.add_argument('-n', type=int, default=32, help='ring entries to show (newest last)')
    a = ap.parse_args()

    # every 32-bit half we need, in one ssh call
    offs = [0x40, 0x44, 0x48, 0x4C, 0x50, 0x54, 0x58, 0x5C, 0x60, 0x64] + [0x100 + 4 * i for i in range(64)]
    cmd = ' '.join(f'devmem {BASE + o:#x} 32;' for o in offs)
    out = subprocess.run(['ssh', '-i', a.key, '-o', 'BatchMode=yes', a.host, cmd],
                         capture_output=True, text=True, check=True).stdout.split()
    v = {o: int(x, 16) for o, x in zip(offs, out)}
    w64 = lambda o: v[o] | (v[o + 4] << 32)

    n = w64(0x40) & 0xFFFFFFFF
    live, live2 = w64(0x48), w64(0x50)
    print(f'commands finished: {n}')
    lines = 'rst atn sel bsy ack req msg cd io'.split()
    bus = (live >> 50) & 0x1FF
    on = [lines[i] for i in range(9) if bus & (1 << (8 - i))]
    print(f'tape now: state {live >> 59:2d}  bus [{" ".join(on) or "free"}]  sd_rd {(live >> 49) & 1}'
          f'  sd_ack {(live >> 48) & 1}  mounted {(live >> 47) & 1}  pos {live & 0xFFFFFFFF}')
    ack = (live2 >> 51) & 7
    who = [n for b, n in ((4, 'tape'), (2, 'targets'), (1, 'SPC')) if ack & b]
    print(f'machine:  LED {live2 >> 56:02X}  last {KINDS[(live2 >> 48) & 7]} access {live2 & 0xFFFFFFFF:08X}'
          f'  ACK driven by [{" ".join(who) or "nobody"}]')
    cpu = w64(0x60)
    print(f'CPU:      PC {cpu & 0xFFFFFFFF:08X}  SR {(cpu >> 32) & 0xFFFF:04X}  IR {cpu >> 48:04X}')
    spc = w64(0x58)
    spc_lines = 'rst atn ack req sel bsy msg cd io'.split()
    own = [spc_lines[i] for i in range(9) if (spc >> 18) & (1 << (8 - i))]
    seen = [spc_lines[i] for i in range(9) if (spc >> 9) & (1 << (8 - i))]
    flags = [n for b, n in ((34, 'conn'), (33, 'busy'), (32, 'xfer'), (31, 'dma'), (30, 'dreq'), (29, 'atn'))
             if (spc >> b) & 1]
    print(f'SPC:      state {spc >> 59:2d}  INTS {(spc >> 51) & 0xFF:02X}  SCMD {(spc >> 43) & 0xFF:02X}'
          f'  PCTL {(spc >> 35) & 0xFF:02X}  [{" ".join(flags)}]  drives [{" ".join(own)}]  sees [{" ".join(seen)}]')
    first = max(0, n - min(a.n, 32))
    for i in range(first, n):
        e = w64(0x100 + 8 * (i % 32))
        if e >> 57 == 0x78:
            # SPC event: {F0 SCMD write | F1 INTS change, value, PCTL, bus lines, state, time / 256 clocks}
            tag, val, pc = e >> 56, (e >> 48) & 0xFF, (e >> 40) & 0xFF
            bl = (e >> 31) & 0x1FF
            seen = [spc_lines[j] for j in range(9) if bl & (1 << (8 - j))]
            what = f'SCMD <- {val:02X} (cmd {val >> 5})' if tag == 0xF0 else f'INTS -> {val:02X}'
            print(f'  #{i:5d}  SPC {what:22s} PCTL {pc:02X}  state {(e >> 26) & 0x1F:2d}'
                  f'  bus [{" ".join(seen)}]  t {(e & 0x3FFFFFF) * 256 / 33e6 * 1e3:10.3f} ms')
            continue
        if e >> 56 == 0xF3:
            # APCI0: {F3, kind, register, value, 0, time / 256 clocks}
            kind, rs, val = (e >> 52) & 0xF, (e >> 48) & 7, (e >> 40) & 0xFF
            name = ['RBR/THR', 'IER', 'IIR/FCR', 'LCR', 'MCR', 'LSR', 'MSR', 'SCR'][rs]
            what = {1: f'write {name} <- {val:02X}', 2: f'read  RBR -> {val:02X}', 3: f'read  LSR -> {val:02X}'}.get(kind, '?')
            print(f'  #{i:5d}  APCI0 {what:26s} t {(e & 0xFFFFFFFF) * 256 / 33e6 * 1e3:12.3f} ms')
            continue
        if e >> 56 == 0xF2:
            # disk-side target (IDs 0-2): {F2, unit, key, op, cdb1, cdb2, cdb4, status, asc}
            print(f'  #{i:5d}  ID {(e >> 52) & 0xF} op {(e >> 40) & 0xFF:02X}  cdb1 {(e >> 32) & 0xFF:02X} cdb2 {(e >> 24) & 0xFF:02X}'
                  f' cdb4 {(e >> 16) & 0xFF:02X}  status {(e >> 8) & 0xFF:02X}  key {(e >> 48) & 0xF:X} asc {e & 0xFF:02X}')
            continue
        op, ln, stt = e >> 56, (e >> 48) & 0xFF, (e >> 40) & 0xFF
        key, asc = (e >> 36) & 0xF, (e >> 28) & 0xFF
        fm, eom, ili = (e >> 27) & 1, (e >> 26) & 1, (e >> 25) & 1
        flags = ' '.join(f for f, b in (('FM', fm), ('EOM', eom), ('ILI', ili)) if b)
        print(f'  #{i:5d}  {OPS.get(op, f"op {op:02X}"):10s} len {ln:3d}  status {stt:02X}'
              f'  key {key:X} asc {asc:02X} {flags:9s} pos {e & 0xFFFFFF}')


if __name__ == '__main__':
    main()
