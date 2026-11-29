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
  - MD then starts SELF_TEST FILE LOAD on the 98643 (node ID 02E57B) and keeps retrying "Seeking partner..." / "802.3: receive timeout". Reaching the `>` prompt needs the Domain keyboard (next step 1).

## Next steps

1. **MD console:** reach MD's `>` prompt on the board (service switch, or a key during the self-test file load), then try MD commands from the Domain keyboard.
2. **Domain keyboard on Domain/OS:** check mode 1 key codes, the 7F repeat and the mouse once Domain/OS runs.
3. **SCSI tape:** add the sequential device, then MD `boot` from `019593-001` (SYSBOOT), `ex calendar`, `ex invol` onto a blank disk image, and `ex domain_os`.
4. **Board:** a first fit, Main's `HP9K425` row, `games/HP9K425/boot0-3.rom`, a test on .92, and EEPROM persistence (save the array to the SD card).
5. **HP-UX:** install HP-UX 9/10 from CD on the same core (the 385 path).
6. Hidden-register decoding (relocatable select codes), the HP parallel stub at sc 12, the FRODO timer's real rate, and the A1096A.
