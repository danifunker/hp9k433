# HP 9000/425t: hardware list (from the boot ROM, the EEPROM and the manuals)

Status: survey, 2026-11-28. Evidence tags: **[V]** read from the ROM code or data; **[D]** from an HP/Apollo manual; **[I]** inferred.

## Firmware we have

| File (NAS `HP9000-400/hp9000433/firmware`) | What it is |
|---|---|
| `425/1818-4990 Rev 2.0 1.95 12-8-90 (HP 425T ...).BIN` (256 KB) | **The 425t/433 boot ROM.** Stored as little-endian words. The lower 128 KB is byte-identical to the 380's 1818-5062 "NuBOOTROM Rev 2.0 29 NOV 90", which HP9K385 already runs. The upper 128 KB is the Apollo Domain monitor **"MD11 REV 1.95 1990/12/12"**, for the 68040. [V] |
| `1818-5108.bin` (256 KB) | Same lower half. Upper half is **"MD12 REV 2.1 1991/01/10"**, for the 68030 (400t/400s/400dl). It adds CD-ROM boot strings that MD11 1.95 lacks. Not for the 425. [V] |
| `425/1818-4739 UJ01 HP 425T EEPROM.BIN` (2 KB) | **The config EEPROM image** (X2816), which HP9K385 never had. It is a valid section chain, see below. [V] |
| `425/Apollo 015891 Token Ring AT (10666 Rev 09).BIN` (8 KB) | Firmware of the Apollo ISA token-ring card. The 425t has no ISA slots, so it is not needed. [D] |

The 8042 HIL controller firmware is not in the set. The 385's `1820-4784` is assumed to be the same part. [I]

## Memory map: what the 425 adds to the 385 core

| Address | Device | Evidence |
|---|---|---|
| 0x000000-0x01FFFF | HP boot ROM (as on the 385) | [V] |
| **0x020000-0x03FFFF** | **Apollo MD11 monitor.** Its own vector table is at 0x20000 (SSP 0xFFC007D0, PC 0x21030), and MD sets VBR to 0x20000. The extension-hook table pointer is at 0x3FFF0 (→ 0x38CEC: word 0x0105, then 14 entries). The lower ROM calls these hooks through `ext_hook_call(n)` (0x1E3AC) at its reset, LED, self-test and boot points. | [V] |
| 0x1FFFF | LED latch (as on the 385) | [V] |
| **0x400000-0x40003F** | **Config EEPROM controller**: ID at +1 (reads 0), control at +3 (0x53 unlocks), secondary ID at +5 (reads 8; 0xCC), +B, hidden registers at +0x11-0x3F. The ROM sets `$feda` bit 6 ("no EEPROM") unless +5 reads 8. | [V] |
| **0x408000-0x408FFF** | **EEPROM data.** EEPROM byte *k* is at bus 0x408000 + 2k + 1; multi-byte fields are read with `MOVEP`. | [V] |
| **0x41C000-0x41C0FF** | **FRODO "Utility Chip"**, byte registers on a 4-byte stride, one interrupt source at IPL 5. Layout: four 16550A-style UARTs (Domain/OS writes FCR 07 and relies on the FIFO clear; MD leaves the FIFOs off) with an 8.0064 MHz clock, at +0x00/+0x20/+0x40/+0x60; a calendar at +0x80 (425e only); an 8254-like timer at +0xA0-B8. Control registers: +0xC0 status (bit 0 = 0 means the service switch is on), +0xC4 polarity, +0xC8 edge/level, +0xE0/E4 mask, +0xE8/EC pending, +0xF8 highest pending (reading it clears it). The UARTs are interrupt lines 12-15 and the timers lines 9-11. UART0 carries the Domain keyboard; UART1 is the Domain serial console. | [V] access pattern; NetBSD `frodoreg.h` (web_survey) |
| 0x420000 / 0x428000 | 8042 HIL (as on the 385) | [V] |
| 0x478000 | HP-IB block (probed) | [V] |
| 0x500000 | 98620-style DMA (probed) | [V] |
| 0x5B0000, **0x5BFFC1** | Parity/ECC control register (NetBSD). MD writes 0 to 0x5BFFC1 on entry. | [V] access, web |
| 0x5F400E | **Model ID**: bits 15:8 of the longword at 0x5F400C. **425t = 5**, 433t = 4, 425s = 7, 433s = 6, 425e = 9. The 385 core returns 2. MD maps 4/5 to "AA", 6/7 to "BB" and 8/9 to "DD". | [V], NetBSD |
| 0x560000 | **Not present on 4xx**: there is no internal frame buffer, so the 385's internal 98550A has to move to DIO-II. | NetBSD |
| 0x5F8000 | MC6840 PTM (as on the 385) | [V] |
| 0x600000 + sc·0x10000 | DIO-I select codes. **MD finds its devices by ID**: ID & 0x1F = 7 is the SCSI card, 0x15 is the LAN card. The 385's 98265A (sc 14) and 98643A (sc 21) therefore suit MD as they are. | [V] |
| 0x1000000 + n·0x400000 | DIO-II. MD searches sc 132-135 for the **HP A1096A** "Monochrome VRX": ID 0x39 at +0, secondary ID 0x0E at +0x14, frame buffer +0x200000, registers +0x4000/+0x6000/+0x10000/+0x240000. **The A1096A is the only display MD drives itself.** | [V] |
| DIO-II sc 133 (0x1400000) | **A1416A "Kathmandu" Color VRX** (the usual 425t colour board) identifies itself as the hi-res colour Catseye (secondary ID 6). NetBSD drives it with the 98550A driver. Domain/OS supports it from SR10.2 (HSS p.30). This means the 385's `catseye.sv` re-addressed to DIO-II. | web, [D] |
| SGC 0x20000000 (4 × 64 MB) | The A1659A CRX and A1924A GRX are SGC boards with their own firmware ROMs (no public dump), supported by Domain/OS from SR10.3+PSKQ3_91. Not planned. | [D], web |
| 0xFFxxxxxx | RAM, ending at 0xFFFFFFFF. The 425t takes 8-64 MB (pairs of 4/8/16 MB boards, ECC); the 425s takes up to 128 MB. MD's globals and stack are at 0xFFC00000+. | [D], [V] |

## Built-in interfaces (425t)

| Interface | Implementation in the core | Source in the 385 core |
|---|---|---|
| 68040, 25 MHz | AP68040 (choice of tree: see the questions) | `rtl/ap68040`, `rtl/wombat` |
| SCSI, internal and external | 98265A / MB87030 at sc 14 (MD: "INTERNAL SCSI BUS") | `rtl/hp98265a.sv`, `rtl/scsi/*` |
| Ethernet (AUI/thin) | LANCE, 98643-compatible at sc 21 (ID 0x15) | `rtl/hp98643.sv`, `lance.sv`, `lan_wire.sv` |
| HP-HIL | 8042 at 0x420000 | `rtl/hil_card.sv`, `upi41.sv` |
| RS-232 | HP-UX: a 16550 at sc 9 (the 385's 98644). Domain: three FRODO UARTs on one DB25, up to 19.2k. | `rtl/hp98644.sv` + new `frodo.sv` |
| Domain keyboard (7-pin DIN) | FRODO UART0 at 1200 baud 8E1, protocol as in MAME `apollo_kbd.cpp`; the mouse plugs into the keyboard. **Domain/OS will not take HIL keyboards**, and a HIL mouse report leaves it in an interrupt it cannot clear, so the core feeds the keys and the mouse to one side only. | new: PS/2 → Apollo keyboard and mouse |
| HP parallel | sc 12, DIO ID 0x06; registers undocumented, so a stub | new (stub) |
| Config EEPROM | 2 KB X2816 behind the controller at 0x400000, loaded from and saved to the SD card | new: `eeprom4xx.sv` |
| Graphics | **A1416A Color VRX** (Catseye at DIO-II sc 133) first; later the **A1096A** mono (1 bpp, display enable at +0x4000), the only display MD's own self-test drives | `catseye.sv` reused; new `hyperion.sv` |

## Config EEPROM contents (`1818-4739`) [V]

Section chain format, from `eeprom_find_section` (0x1AC40): an id byte, a sub byte, a big-endian length word including the header, then a checksum word.

| Offset | Id | Length | Contents |
|---|---|---|---|
| 0x000 | 0x00 | 0x008 | Header: device size 0x0800, checksum |
| 0x008 | 0x01 | 0x0E8 | Load section: the current interface configuration |
| 0x0F0 | 0x03 | 0x0A2 | Defaults section |
| 0x192 | 0x02 | 0x1B4 | Configuration-mode menu text ("HP-IB", "RS-232", "SCSI", "LAN", "HP PARALLEL", "Select Code", "Interrupt Level", ...) |
| 0x346 | 0x05 | 0x070 | Misc. constants |
| 0x3B6 | 0x14 | 0x32A | Apollo token area (MD's `HP_$EEPROM_GET/SET_TOKEN`, e.g. the primary network). **Empty in this dump.** |
| 0x6E0 | 0x0A | 0x020 | Test patterns |
| 0x700- | | | 0xFF |

## The Domain monitor (MD11) in brief [V]

- Commands include `DO NORMAL BOOT`, `EXECUTE` (the familiar `EX DOMAIN_OS`), `LIST DEVICES`, `DEFINE DISK`, `PRIMARY NETWORK`, `SEL KEYBD`, `LIST SAU`, `SHOW NODE ID`, `CONFIG`, `SELF TEST`, memory, register and breakpoint commands, `DOWN LOAD` and `DUMP SYSTEM`.
- Boot sources are **Disk, Tape, Net, Display, Sio**. A SCSI tape boot reads a block with `SYSBOOT ` at +0x10 and `M68K` at +0x21 ("Wrong boot program on this tape" otherwise).
- Diagnostics menu: Apollo TE/ET/CT, Display, Networks, Util Chip, Storage, plus HP CT, RAM test, Debug/Cache/**Mode Toggle** (switch between HP and Apollo personalities).
- Networks: 802.3 (the LAN card) and 802.5 (token ring) as the "primary network".

## Listings

Generated locally into `docs/disasm/` (git-ignored; derived from copyrighted firmware) by `scratch/tools/gen_all.sh`. The tools are in `docs/disasm/tools/`: `gen_rom425.py`, `md_notes.py`, `annotate_a5.py`, `hwrefs.py`, plus the 385 generators.

| Listing | Code coverage |
|---|---|
| `bootrom_425_md11.asm` | lower half 109,454 code bytes; MD11 86,672 bytes (25,608 instructions); 765 A5-relative string references resolved |
| `bootrom_400_md12.asm` | the 68030 MD12, for comparison |

## Domain/OS media and disks (scratch/analysis/media_survey.md)

- **Tapes (`.ct`)**: raw 512-byte blocks. A filemark is a block filled with `DE AF FA ED`; the end of the file is the end of the tape. The boot tape `019593-001` holds an 8 KB `SYSBOOT M68K` program and then a wbak archive (bscom, com, lib, sau7/8/9/11/12/14, sys). SFW_1-4 hold the install sub-components. `scratch/tools/media/ctlist.py` lists and extracts them.
- **The 425t is SAU11.** The sau11 kernel loads at 0xFFC04000 and ships with a symbol map, `domain_os.map`. The SR10.4.1 update kernels were found in apollo-ar.tar.
- **400-series SCSI disks** are flat images of 512-byte sectors with no per-block headers. The file system uses 4 KB blocks; the driver forces 512-byte sectors with MODE SELECT and uses READ/WRITE(10). Keep images under about 1 GB for SR10.4 invol. **Main's 512-byte block slots work unchanged.**
- The MAME DN3500 image (1056-byte sectors with headers, 1 KB file-system blocks) **cannot be converted** in practice. The path is a fresh install from tape onto a blank image; data can move across with wbak/rbak.
- Install path: MD `boot` from SCSI cartridge tape, then `ex calendar`, `ex invol`, `ex domain_os`. There is no shipped Domain/OS CD. Network install from a partner node is documented.

## Main_MiSTer (scratch/analysis/main_mister_survey.md)

- Every SCSI command runs in the FPGA. `support/hp9k` matches cores by exact name (`hp9k.cpp:23-27`), so HP9K425 needs one new table row and reuses the 385's DDR3 Ethernet mailbox (magic "H3ETH001") as is.
- No SCSI tape exists in Main. The Sun-2/3 cores' FPGA-side MT-02 (`sun3_mt02.sv`: fixed 512-byte blocks, REWIND, SPACE, READ BLOCK LIMITS, MODE SENSE) on a plain block slot is the model to follow. Main needs no change; the `.ct` filemark blocks can be detected in the FPGA, or indexed by a small converter.

## Confirmed in simulation (2026-11-29)

The boot ROM's own self-tests define these behaviours. With them the full 4xx self-test passes. [V]

- **EEPROM controller.**
  - Control register +3: bit 4 = writes enabled; bit 3 = the hidden registers exist. The interface step at 0x19A5E prints "Configuration EEPROM Failed" without bit 3.
  - Unlock is 0x53 to +3, then 0xCC to +5. Any write to +1 locks it again.
  - The **24 hidden registers** at 0x400011-0x40003F (odd) each hold a built-in interface's address high byte (0x75 = LAN at select code 21, 0x6E = SCSI at 14, 0x6C = parallel at 12, 0x69 = RS-232 at 9, 0x47 = HP-IB). The ROM writes them from Load-section records: type 1, byte +0x12 = register index, byte +0x8 = value. The core stores them; the decode still uses the defaults.
  - The ROM writes the LAN card's NOVRAM defaults (0x19854) into each LAN card it finds through them.
- **FRODO** (MD11 utility-chip test, 0x315DC-0x31EF0):
  - **PIO lines 0-7.** `s = polarity ? in : ~in`. Level mode: pending follows `s`. Edge mode: pending latches when `s` falls.
  - In diagnostic mode (+CC bit 7) the inputs are the +D0 byte.
  - PU/PL read back pending AND mask; a write clears the latched bits written as 1.
  - +F8 (IVR) is read/write in its high nibble, with the low nibble the top line. Reading it arms an acknowledge; writing it disarms.
  - +FC (ACK) returns the top line and clears its latched pending. After an IVR read it also clears that line's mask bit.
  - The APCI lines (12-15) follow the UART INTR level. The timer lines (9-11) latch.
  - The timers are 8254-like (control word at +AC with read-back, counters at +A0/A4/A8), with prescaler +B0 and overflow counter +B8 (counts timer 0 expiries). Rates, from the Domain/OS kernel [I]: the base is 4 MHz divided by (prescaler + 1); with the prescaler at 0x0F (`TIMER_$INIT`) counters 0 and 1 count 4 us units (counter 0 = 0x1047 is the 60 Hz tick), and counter 2, the kernel's event timer, is loaded with the delay shifted right by 5, so it counts every 32nd unit (128 us).
  - Counters 1 and 2 run in mode 0 (one interrupt at terminal count; a new count re-arms). The line latches on the rising edge of the counter's OUT, so a control word for another mode interrupts at once: for an event that is already due Domain/OS writes mode 0, mode 1, mode 0 (`TIME_$WRT_TIMER` with a count of 0). Without that edge the event timer stops and every later timed wait hangs, the one at the start of `OS_$SHUTDOWN` included.
- **Model ID.** At 0x5F400E the ROM accepts 4 (433t) and 5 (425t).
- **A1416A.** Its ROM header byte at bus 0x1D is 1, and its alternative init table (INITTBL_ALT1 = 0x0503) programs the Nereid timing and leaves ACNTL 0x0100 (bit mode).
  - The console then draws with rows 0x100 bytes apart: **bit mode is packed 1 bpp**, byte offset A = 8 pixels at x = 8·(A & 0xFF), y = A >> 8.
  - **Drawing engine (RUG_SC, +0x4206) [I, from Domain/OS's `/sys/mgrs/dtm_kat`]:** 0x90 block move; 0x10 line; 0x50 line with LINEPATH / LINETYPE; 0xD0 filled triangle with corners (W, H), (SX, SY), (DX, DY) and the colour in COLOR; 0x30, 0x70, 0xF0 circle, dashed circle, filled circle (centre x at +0x4300, y in SY, radius in H). A write to DY at +0x4316 (or +0x4300 for circles) starts the operation. The fill draws a pixel on a right or bottom edge and not one on a left or top edge (the driver's rectangles are two triangles with corners one pixel up and left). Line type: LINEPATH (+0x420C) is the pattern, bit 15 first; LINETYPE (+0x420E) is {repeat reload, repeat count, pattern bit}, the count running up to 15. All seven commands are modelled; the dashed circle's pattern order and the filled circle's exact edge are guesses.
  - **Bit mode has two layouts, chosen by STATUS (+0x4800) bit 9 [I, Domain/OS driver and a board trace]:** set, the packed one (a byte is 8 pixels, 256 bytes a row); clear, the 98550A's (a word is the 16 pixels at its address, 2048 bytes a row). The boot ROM's console uses the packed one without setting the bit (the card ROM's header byte says so), so the core takes the ROM's flag until software first sets the bit.
  - The 98550A ROM never enters bit mode during boot. The core keeps MAME's unpacked bit mode for it.
- **Boot mode.** Typing `DOM` + Return at the HP boot ROM rewrites EEPROM section 5 (misc constants: mode byte 0x22 → 0x20, write counter, checksum) and reboots.
  - In Domain mode the HP half runs its tests and hands over to MD. MD then runs its own memory test (LED 3B) and polls the Domain keyboard UART (APCI0 LSR at 0x41C014).
- **Rear-panel RS-232.** It is shared: RxD goes to both the 98644 (select code 9) and APCI1, and TxD is wired together.
