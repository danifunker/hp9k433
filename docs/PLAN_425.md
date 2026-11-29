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

1. **Domain keyboard:** an Apollo keyboard model on APCI0 (1200 baud 8E1; MAME `apollo_kbd.cpp`), fed from PS/2, with the mouse through the keyboard. Domain/OS and MD need it.
2. **MD console:** find where MD prints in Domain mode with an A1416A (the screen, or APCI1), and reach the `>` prompt.
3. **SCSI tape:** add the sequential device, then MD `boot` from `019593-001` (SYSBOOT), `ex calendar`, `ex invol` onto a blank disk image, and `ex domain_os`.
4. **Board:** a first fit, Main's `HP9K425` row, `games/HP9K425/boot0-3.rom`, a test on .92, and EEPROM persistence (save the array to the SD card).
5. **HP-UX:** install HP-UX 9/10 from CD on the same core (the 385 path).
6. Hidden-register decoding (relocatable select codes), the HP parallel stub at sc 12, the FRODO timer's real rate, and the A1096A.
