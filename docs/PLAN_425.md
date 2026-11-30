# Plan: HP Apollo 9000 Model 433t / 425t for MiSTer

The target is Apollo **Domain/OS SR10.4** (sau11), with HP-UX on the same machine as a second OS. The core derives from HP9K385, whose 68040 bus decoder, SCSI, LAN, HIL and Catseye models carry over. It runs the NeXT_MiSTer AP68040 tree.

The hardware facts and their evidence are in [HARDWARE_425.md](HARDWARE_425.md), and the firmware in [ROMS.md](ROMS.md). The 385's own docs are kept for reference in [hp385/](hp385/).

## Decisions

| Date | Decision |
|---|---|
| 2026-11-28 | Start from the HP9K385 tree (verified first: its Verilator boot reaches LED FF with the 380 ROM), with `sys/` from Template_MiSTer d6324f2. |
| 2026-11-28 | **CPU:** the NeXT_MiSTer AP68040 tree (cb30c12, 32-bit beat port). It sits behind `rtl/cpu/hp_ap040.v`, generated from its `ap040_tg68k_compat.v` by `tools/cpu/mk_hp_ap040.py`, which adds the HP cacheability and posting windows. The wombat CPU/bus files are gone. If needed, swap back to the 385 tree (`scratch/snap_baseline_385cpu.tar`). |
| 2026-11-28 | **Model:** 433t (model ID 4) by default at 33 MHz, the 385's clock. A 425t (ID 5) is an OSD choice. |
| 2026-11-28 | **Graphics:** the A1416A Color VRX (Catseye) at DIO-II select code 133, which Domain/OS supports from SR10.2. Its real ROM was found on bitsavers. Its bit mode is packed 1 bpp (`catseye.sv` `packed_bit`, set from the card ROM's header byte). The A1096A mono VRX comes later. |
| 2026-11-28 | **Disks:** flat 512-byte-sector images, so Main's block slots work unchanged. Domain/OS is installed fresh from the SR10.4 tapes; the DN3500 ESDI images can't be converted. |
| 2026-11-28 | **Tape:** an FPGA-side SCSI sequential device on a plain block slot, modelled on the Sun cores' MT-02. The `.ct` filemark blocks (`DE AF FA ED` × 128) are recognised in the FPGA. |
| 2026-11-28 | **Main_MiSTer:** an `HP9K425` row in `support/hp9k/hp9k.cpp`, reusing the 385's LAN mailbox magic. |

## Status (2026-11-29, Verilator)

- **HP mode:** the boot ROM's self-test passes completely with the real 1818-4990 ROM, the 1818-4739 EEPROM and the A1416A ROM. The console shows the BOOTROM 2.0 / MD11 1.95 banner, Configuration EEPROM, Utility Chip at 41, HP-HIL, HP-IB, DMA, RAM, RS-232 at 9, SCSI at 14, LAN at 21 THIN, and Bit Mapped Video at 133 (Console). The machine then enters system search (LAN packets).
- **Domain mode:** typing `DOM` + Return switches the EEPROM's boot mode and reboots, as on the real machine. Booted with that EEPROM, MD runs its memory test (LED 3B) while polling the Domain keyboard UART (APCI0).
- **Domain keyboard (2026-11-29):** `rtl/apollo_kbd.sv` on FRODO APCI0 (OSD Input > Domain keyboard, on by default), a port of MAME's `apollo_kbd.cpp`.
  - It handles loopback, modes 0/1/2, the ID string, the beeper (1 kHz, mixed with the HIL beeper) and the mouse in mode 2. The tables come from MAME's, via `tools/apollo_kbd/mk_apollo_kbd_tab.py`.
  - It sends with 5 ms between bytes. MD polls APCI0 about every 9.3 ms with the FIFO off, so back-to-back bytes (the `FF 00` answer to `00`) overwrote each other and the keyboard read ABSENT.
  - The unit bench `tb/tb_apollo_kbd.sv` passes. In Verilator, with MD's memory and storage tests patched out (`--patch 33d92=7000 --patch 33d94=4e75 --patch 35ed4=7000 --patch 35ed6=4e75`), MD prints "Keyboard Tests - PASSED".
  - `--dkey CYC:CODE` sends PS/2 events in the sim.
  - **Key routing (OSD Input > Keyboard: Auto, HP-HIL, Domain):** PS/2 keys go to one keyboard. In HP mode MD passes Domain keyboard input to the HP boot ROM, so feeding both keyboards doubled every key (`dom` typed as `DDO`). Auto follows the EEPROM's boot mode (`eeprom4xx` `hp_mode`, byte $35B bit 1). Both keyboards stay attached for the self-tests.
  - **Board (.92):** the HP self-test and the `DOM` switch work, and in Domain mode MD prints "Keyboard Tests - PASSED", with all the other MD tests passing. Return during "Seeking partner..." does not stop the network self-test load.
  - **Cost:** 528 ALMs. The key tables are registered but Quartus did not infer ROMs from the case statements; initialised arrays would move them to M10K.
- **Main_MiSTer:** branch `hp9k433-scsi_ethernet` (worktree `../Main_MiSTer_hp9k433`, from upstream/master e23f782) adds the `HP9K425` model row: CD on slot 2, write buffer on disk slots 0 and 1, network bits `[14:12]`, and the 385's `H3ETH001` LAN mailbox. It builds in WSL with `scratch/tools/build_main.sh` (arm-none-linux-gnueabihf 10.2).
  - **Installed on .92** (md5 ee000776…; the previous Main is `/media/fat/MiSTer.bak-20261129-pre-hp9k433`).
  - **LAN:** the mailbox shows `H3ETH001`, and Main drains TX and fills RX.
  - **SCSI:** `games/HP9K425/disktest.mgl` mounts `NetBSD92-test.img` (a copy of the 385's image) on ID 0. The boot ROM boots it, and **NetBSD 9.2 GENERIC comes up as an "HP 9000/433t"**.
    - It finds `dnkbd0 at frodo0: model <3-@> <2-0> <SD-03863-MS>` (the Domain keyboard model), the HIL keyboard and mouse, `com1`/`com2` on FRODO, `le0`, `spc0` with `sd0` 639 MB and `cd0`, and `topcat0` 1280x1024x8.
    - The clock is UTC from Main.
    - `le0` gets a DHCP lease (192.168.99.51) and answers ping from the LAN.
- **Quartus (17.0.2, 2026-11-29):** the full compile passes with 0 errors in 25 minutes and meets timing in every corner. Worst setup slack is +0.073 ns on the emu PLL's `general[1]` clock.
  - Usage: 37,796 / 41,910 ALMs (90 %), 446 / 553 M10K (81 %), 45 DSP, 3 PLLs.
  - The CPU takes about 22,400 ALMs, FRODO 830 and the EEPROM controller 95.
  - **Trim (same day):** the QSF turns off framework features the core does not use: `MISTER_FB` and its palette (`FB_EN` is 0, since the scanout drives the video port), ALSA, YC/composite output, and the scaler's adaptive scanline filter.
    - Result: 36,862 ALMs (88 %, 934 fewer), 447 M10K, 39 DSP.
    - Worst setup slack: +0.254 ns on pll_hdmi; the core clock went from +0.073 to +0.499 ns.
    - The board shows the same HP and Domain self-tests.
    - Most of what is left is the 68040: about 22,400 ALMs, of which the integer core is 13,100 and the FPU 4,600.
  - The critical warnings come from `sys/` (the scaler's `mode` port width) and the fitter's inapplicable I/O-rule table, as in the other cores.
- **Board (.92, 2026-11-29, stock Main_MiSTer):** `tools/mister/board.sh push`, `games` and `load` with the four ROMs in `games/HP9K425/` (`boot0.rom` = 1818-4990 as dumped).
  - **HP mode:** the self-test matches the simulation, with RAM 33554116 bytes (32 MB) and HP-HIL.Keyboard, and ends in System Search Mode within 12 s of the load.
  - **Domain switch:** typing `DOM` + Return through the KVM (PS/2 → HIL) switches to Domain mode and reboots. The change lives only in the FPGA's EEPROM copy: reloading the core reloads `boot3.rom`.
  - **Domain mode, all MD tests PASSED:**
    - memory: FF800000-FFFFC000, about a minute for the second range;
    - storage: SCSI IDs 0-2 "not ready", since no disks were mounted;
    - Utility Chip SIO internal loopback 0-3;
    - interrupt I/O, priority interrupt and timer overflow.
  - **Domain keyboard:** ABSENT, as expected.
  - MD then starts SELF_TEST FILE LOAD on the 98643 (node ID 02E57B) and keeps retrying "Seeking partner..." / "802.3: receive timeout".
- **SCSI tape, service mode, MD prompt (2026-11-30, board .92):**
  - `rtl/scsi/scsi_tape.sv` is a read-only tape at ID 3 (OSD "Tape (ID 3)", hps_io slot 3, cptape `.ct` images). MD's storage test lists it: "HP9K425 SCSI TAPE, Sequential access, Removable media".
  - **Service switch:** MD reads FRODO IISR bit 0 once, at entry (0x32546): on, it skips the self-test and autoboot. The HP ROM reads it three times in its first 100 ms (0x4A2, 0x5DC, 0x6D6) and halts at LED FD when it is on, so FRODO hides the switch from those three reads (the count clears on the system reset only, not on the ROM's RESET instruction at 0x1504).
  - **To the `>` prompt:** EEPROM in Domain mode (`DOM`), OSD Advanced > Service switch On, Apply and reset, then Return on the Domain keyboard. In service mode MD waits for a console: Return (CR/LF) on the keyboard, or any byte on a serial port (auto-baud).
  - `re` restarts MD (Return again); `di c` selects the tape; `ex calendar` prints "Found tape device: SCSI Tape ctlr 3, unit 0", then reads SYSBOOT (file 0, blocks 0-15) to its filemark.
  - **Stall:** the READ that meets the filemark ends in CHECK CONDITION; the boot ROM's driver then takes its abort path (0x135C8: Set ATN, a padded transfer until MESSAGE OUT). Two SPC bugs made that a deadlock (Set ATN never reached the bus while connected; a Transfer kept the ACK held on the last MESSAGE IN byte), fixed in 37fb4ef. Why the driver aborts on the board but not in the sim (ideal or SDRAM memory, 1 ms per HPS request) is still open.
  - **Debug readout:** the core writes tape commands, SPC SCMD writes and INTS changes (a 32-entry ring), and the tape's and SPC's live state into the LAN mailbox (DDR3 0x1FF00040...); `python tools/mister/tapedbg.py` reads and decodes them over ssh.
  - The boot tape: file 0 SYSBOOT (16 blocks), file 1 the volume labels (VOL1 SR10.4 apollo), file 2 a backup stream (104,815 blocks); the first "calendar" entry is at block 16,329.

- **Calendar program (2026-11-30, board .92 and sim):** `ex calendar` now loads the SR10.4 calendar program from the boot tape (low FFC04000, high FFC8FFFF, start FFC040FA; SYSBOOT prints that line) and its own SCSI driver runs its start-up through (IDENTIFY + SDTR, RESERVE, REQUEST SENSE, RESERVE, INQUIRY, RELEASE). Fixes on the way, each found with the board readout or the sim: Set ATN while connected, a Transfer drops a held ACK, SSTS keeps "transfer in progress" after a mismatch, a Transfer clears "service required", the 98265A's 32-bit DMA packing registers (+9, +B, +D, +F), a DMA read drains the SPC FIFO before service required, and a 98620 channel reset drops its interrupt.
  - **ISA window (fixed, add7dc6):** calendar took a bus error in its "ring0" (Apollo token ring) driver init at 0xFFC65580, `MOVE.W $20000(A3),D0` on 0x30064000, the card's ID register (it expects 0x36 or 0x37 in the high byte).
    - Calendar reads the system ID at 0x5F400E on start-up (0xFFC042C2): IDs 6, 7, 12, 13 set a flag at 0xFFC60588, IDs 8, 9 one at 0xFFC6058A. With neither set (IDs 4 and 5, the 433t and 425t), 0xFFC669DA takes the AT bus as present without probing (0xFFC66964) and sets 0xFFC6283A, so the drivers of bus type 3 run their init unguarded.
    - So on those models 0x30000000 is the ISA window of the option slot, and an empty slot does not bus-error. The core now answers 0x30000000-0x30FFFFFF with FF and takes writes. (The DN-style probe of 0x30000087 at 0xFFC66806 then reads FF and fails, as it should.)
    - **Board:** calendar runs through: no disk (`n`; the answers want lower case), time zone `est`, date and time set, "Done." and back to `>`.
  - **invol (board .92):** `ex invol` loads (tape position about 40,000, six minutes). Its SCSI disk driver (0xFFC14900-0xFFC15E40 in the calendar image, the same code) needed two things from the disk, both in `scsi_target.sv`:
    - **Mode pages (98342f2):** it reads page 4 into 20 bytes and rejects a page longer than 18 (status 80024, "Drive type -- 768 -- is unrecognized", "Unable to assign disk"), so page 4 is now the 18-byte CCS form. It also reads page 1 and wants TB, PER and DTE set (0x26) after its own MODE SELECT; page 1 now exists and reports them. The drive type is 0x700 + size / 10 MB, so 0x768 is right for the 1 GB image.
    - **Badspot list:** option 1 on a blank image stops with "Could not read badspot list to save it from corruption during format", status 210005. That is not a SCSI failure: invol (0xFFC6A6A6 in its image) looks for a badspot list already on the disk, a block starting with FFDFC625, and a blank image has none. Run option 7 (initialise the physical badspot list) first, then option 1 and answer `y` to "Use pre-recorded badspot info?". Option `1 -f` skips the save but still asks for the list.
    - READ DEFECT DATA(10) (4de0d69, an empty list) was added while chasing this; invol does not need it.
    - **Done on the board (2026-11-30):** option 7 on `w` (no badspots, "Formatting.", "Done."), option 1 (volume name `mister`, no verification, default file size, `all, mister`, pre-recorded badspot info `y`: "Initialization complete."), option 8 (logical volume 1, default 1000 kB: "Done."). The image starts with the label `APOLLO MISTER`, drive type 0x768; a copy is on the SD card as `Domain-SR104.after-invol.img.gz`.
    - invol's image: `scratch/invol_ffc04000.bin` (tape blocks 38600-40400 through `wbak_stream.py`, stream offset 0x27BCA, 0x95000 bytes); `IMG=scratch/invol_ffc04000.bin scratch/tools/caldis.sh ADDR` disassembles it.
    - With those, option 1 sees 1,017,848 kB free on the 1 GB image.
    - **Typing:** the first line a program reads after it starts is thrown away (answer twice), answers are lower case, and keys typed while a menu is still printing are lost: send one answer per prompt.
  - **Calendar with the disk, the kernel (board .92, 2026-11-30):** `ex calendar`, `w`, time zone `est`, 1995/11/30: the date is on the disk. `ex domain_os` (tape position about 36,000-37,500, five minutes) then prints **"Domain/OS kernel(11), revision 10.4, February 26, 1992"**: the SR10.4 kernel runs on the core, finds the disk (RESERVE, INQUIRY, START, TEST UNIT READY, READ CAPACITY, MODE SENSE 3F / 3 / 1, READ(10), WRITE(10)) and idles in its mapped address space (PC 0x7A448170, `STOP`).
    - It asks "BOOT VOLUME NEEDS SALVAGING. Proceed to bring up OS (and risk volume)?" after a boot that was cut off by a core reload, and "The calendar is more than a minute slow" because the core's clock restarts at 1991/03/28 on every load; both want `yes` spelled out.
    - **"bad acquire tape - trying normal shell -- 28001B":** 28001B is the tape driver's status for sense key 5 (its table at stream offset 0x71A40 of the kernel: key 2 -> 28000B, 5 -> 28001B, 6 -> 28FFFF, 7 -> 280012, 8 -> 280017). The kernel sends the tape TEST UNIT READY, INQUIRY, READ BLOCK LIMITS and then opcode 02, REQUEST BLOCK ADDRESS (3 bytes), which the tape refused. `scsi_tape.sv` now has 02 and its partner 0C, SEEK BLOCK (a445211). The driver's other opcodes (01, 05, 08, 10, 11, 12, 15, 19, 1A, 1B, 1D) were there already.
    - **Debug ring:** the disk targets now log each command too (F2 events: ID, opcode, CDB bytes 1, 2, 4, status, sense). `tools/mister/ringlog.py` runs on the MiSTer (`python3 /tmp/ringlog.py SECONDS OUT [tape]`) and writes every ring entry, `tools/mister/ringdecode.py` decodes the file; this is how the opcode 02 was found.
  - **RBAK_BS, the boot tape restored (board .92, 2026-11-30):** with opcode 02 the kernel acquires the tape (TEST UNIT READY, INQUIRY, READ BLOCK LIMITS, REQUEST BLOCK ADDRESS, REWIND, SPACE) and starts "RBAK_BS reloading system software from cartridge tape". After `y` it reads the label (Volume ID SR10.4, Owner apollo, File ID "SR10.4 Boot Volum") and restores the whole tape to the disk in about six minutes, `bscom/...` through `usr/apollo/bin`.
    - It ended with "(restore_object_data) Unexpected error from next_entry. (unrecognized error status 850C0017)" and the Phase II shell prompt `)`; `shut` answers "So long..." (the kernel then sits in `STOP`; it does not return to MD). `di w`, `ex domain_os` then says "Found disk device: SCSI Disk ctlr 0, unit 0 / No boot program on this disk": the steps after the restore, which install the boot program, had not run.
    - **Cause:** the image ends at its EOF1 / EOF2 label blocks (filemarks at 16, 22 and 104838, 104,841 blocks) with no tape mark after them, and the tape answered the next read with BLANK CHECK. The tape model now reads the end of the image as one more filemark, then blank tape (fc75fb3).
    - Disk image copies on the SD card: `Domain-SR104.after-invol.img.gz`, `Domain-SR104.after-boot-tape.img.gz` (restored, no boot program).
  - **Restore complete (board .92, 2026-11-30, build fc75fb3):** with the closing filemark RBAK_BS ends with "Restore complete." (the first run had also missed `usr/apollo/lib/stcode.db`), then the Phase II shell, `shut`, "So long...". Copy on the SD card: `Domain-SR104.after-boot-tape.img.gz`.
    - **Still "No boot program on this disk"** from `di w`, `ex domain_os`: the restore puts `sysboot.m68k` in the root as a file; installing it as the volume's boot program is `cpboot`'s job (on the tape: "Changed name from ... to sysboot", "Unable to set sysboot attribute"). Not run yet.
    - **A restore over a half-restored volume crashed** (Crash_Status 0001BAD2, PC 7A484BA6, tape position 101,911). Put `Domain-SR104.after-invol.img.gz` back first (`gunzip -c` over the image with the core unloaded).
    - **The first keyboard read (fixed, f6f33d0):** every program's first line was lost (calendar and invol asked again; the kernel printed "Please answer yes or no" twice), and on a clean volume RBAK_BS died on it ("Unable to read user response", status B0001).
      - The APCI0 trace (F3 events in the debug ring, 9299f25) shows a program's start: divisor 0x1A1 (1200 baud), LCR 1B (8E1), **FCR 07**, then FF 00 to the keyboard, and 91 ms later the same set-up again with FCR 07. The keyboard answers FF FF 00; the second FCR write clears them out of the receive FIFO on the real part. `uart8250.sv` had no FIFO, so 00 stayed in RBR with the overrun flag (LSR 63) and was read as input.
      - FRODO's UARTs are therefore 16550A-class: `uart8250.sv` has a `FIFO` parameter (16-byte receive and transmit FIFOs, FCR enable / clear / trigger level, IIR bits 7:6, the character-timeout interrupt), set for the four APCIs; the 98644 stays a 16450. `tb_uart8250` covers it.
      - **Board:** the first `yes` to "BOOT VOLUME NEEDS SALVAGING" is taken, RBAK_BS takes `n` and gives the Phase II shell, and `ld /` lists the restored root (`//node_2e57b`: bscom, com, dev, etc, install, lib, sau7-sau14, sys, sysboot; 17 entries).
    - **Open:** MD still says "No boot program on this disk" although `/sysboot` is there as a file; and the volume asks for salvaging after a Phase II `shut`.
  - **Sim shortcut limit:** started with `g` and no SYSBOOT hand-off, calendar now gets past ring0 but stops with Crash_Status 0011001F at 0xFFC74634 (a check on a caller-supplied value, 0xFFC58F08). The board, which boots it through SYSBOOT, does not.
  - **Sim shortcut:** `--load 330000000:FFC04000:../scratch/calendar_ffc04000.bin` and MD's `g 0ffc040fa` run calendar in ~20 min instead of a 35,000-block tape scan (keys: `scratch/cal_keys.txt`; the image comes from `tools/domain/wbak_stream.py`, blocks 32137:188 on).

## Next steps

1. **Install:** the disk is initialised, the boot tape restores completely and the keyboard works from the first prompt. Next: (a) why MD finds no boot program (`/sysboot` exists; `cpboot`, the label's boot pointer, or MD's own disk read); (b) why the volume needs salvaging after `shut`; (c) the four SR10.4 software tapes. The clock restarts at 1991/03/28 on every core load.
2. **Domain keyboard on Domain/OS:** check mode 1 key codes, the 7F repeat and the mouse once Domain/OS runs.
3. **EEPROM persistence** (save the array to the SD card), so Domain mode survives a core reload.
4. **HP-UX:** install HP-UX 9/10 from CD on the same core (the 385 path).
5. Hidden-register decoding (relocatable select codes), the HP parallel stub at sc 12, the FRODO timer's real rate, and the A1096A.
