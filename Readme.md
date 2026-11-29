# HP Apollo 9000 Model 433t / 425t core for MiSTer

Work in progress. The target is Apollo **Domain/OS SR10.4**, plus HP-UX, on an HP 9000 Series 400 workstation.

- **CPU:** 33 MHz MC68040 with MMU, FPU and caches. It is the AP68040 by Adam Polkosnik, in the tree from NeXT_MiSTer, behind `rtl/cpu/hp_ap040.v`.
- **Firmware:** the 425t/433t boot ROM 1818-4990, which is the HP NuBOOTROM Rev 2.0 plus the Apollo MD11 Domain monitor, and the config EEPROM.
- **Built-in I/O:**
  - FRODO utility chip: four UARTs (the Domain keyboard and console), timers and the interrupt controller.
  - Config EEPROM, with the built-in interfaces' select-code registers.
  - HP-HIL, HP-IB, 98620 DMA, 16550 RS-232 at select code 9.
  - SCSI (98265A) at select code 14 and LAN (98643) at select code 21.
- **Graphics:** the A1416A Color VRX (Catseye) at DIO-II select code 133, 1280×1024×8.

The machine model is derived from [HP9K385](../HP9K385) (HP 9000/385).

## ROM files

Put these in `games/HP9K425/`. They are loaded at start-up. Checksums and sources are in [docs/ROMS.md](docs/ROMS.md).

| File | Contents |
|---|---|
| `boot0.rom` | boot ROM 1818-4990 (256 KB, as dumped) |
| `boot1.rom` | A1416A card ROM A1416-80004 (the 98550A ROM also works) |
| `boot2.rom` | 8042 HIL firmware 1820-4784 |
| `boot3.rom` | config EEPROM image 1818-4739 (2 KB) |

## Documentation

- [docs/PLAN_425.md](docs/PLAN_425.md): decisions, status and next steps.
- [docs/HARDWARE_425.md](docs/HARDWARE_425.md): the hardware list, memory map and register behaviour, with evidence.
- [docs/ROMS.md](docs/ROMS.md): the firmware.
- [docs/disasm/](docs/disasm/): the disassembly tools. Regenerate the listings with `scratch/tools/gen_all.sh`; they stay local, since they are derived from copyrighted firmware.
- [docs/hp385/](docs/hp385/): the HP9K385 documents this core inherits.

## Simulation

```
make -C verilator run-fast CYCLES=90000000 RUNARGS="--loop-window 0"
```

The run takes the ROMs from `scratch/roms/` (see `verilator/Makefile`).

- `EEPROM=../scratch/roms/hp425/eeprom_domain.bin` boots in Domain mode.
- `MODEL=5` makes the machine a 425t.

## Credits

- The AP68040 CPU is by Adam Polkosnik, with performance work by Alan Steremberg and the NeXT_MiSTer / MacQuadra800_MiSTer integration work.
- The HP 9000/385 core is the base: its devices and bus decoder.
- MAME's HP 9000/300 and Apollo drivers were the register reference, and NetBSD/hp300 (frodo, dnkbd, topcat) for the 4xx parts.
- bitsavers, archive.org and Jim Rees' Apollo archive provided the firmware and the documentation.

## License

GPL-2.0 (see `LICENSE`). The vendored components keep their own license headers.
