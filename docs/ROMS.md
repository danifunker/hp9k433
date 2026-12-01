# ROM images

All of these are copyrighted HP firmware. The four files the core loads are in [`release/`](../release/) next to the release build (the owner's decision, 2026-12-01); nothing else is committed: `.gitignore` excludes `scratch/`, `/roms/` and every other `*.rom`.

- **Dev machine:** keep them in `scratch/roms/` (the paths below), which the Verilator makefile reads.
- **MiSTer:** copy `release/boot0.rom`-`boot3.rom` to `games/HP9K425/` and the `.rbf` to `_Unstable/` (or `_Computer/`). Main_MiSTer loads `boot0.rom`-`boot3.rom` at core start (ioctl index n << 6).

| MiSTer file | Role | Source | Size | SHA1 |
|---|---|---|---|---|
| `boot0.rom` | Boot ROM **1818-4990**: HP NuBOOTROM Rev 2.0 (lower 128 KB) + Apollo **MD11 Rev 1.95** (upper 128 KB). As dumped, little-endian words. | NAS `firmware/425/`; identical to bitsavers `pdf/hp/9000_400/bootrom/HP_A1630_S400.bin` | 256 KB | 5cc408cbba95113358ad2750d226c0d5dc351e17 |
| `boot1.rom` | **A1416A** "Kathmandu" Color VRX card ROM `A1416-80004_U97` | bitsavers `pdf/hp/9000_dio/firmware/` | 32 KB | d601deaefaba422a7e309ba08b2e3f882c79db12 |
| `boot2.rom` | 8042 HIL controller firmware `1820-4784` | MAME `human_interface` (= bitsavers 9000_300 HIM) | 2 KB | 90849a10bdb8c6e38e73ce027c9c0ad8b3956b1b |
| `boot3.rom` | Config EEPROM image **1818-4739** (X2816), from a 425t | NAS `firmware/425/`; also archive.org `hp425TROMs` | 2 KB | 30cc4cd014488b0e9942e6ac77eb3e9a892cf1d9 |

## Other images

| Image | What it is | SHA1 |
|---|---|---|
| `1818-5315` (bitsavers `1818-5315_HP_9000-425t_3.11_final.zip`) | Later 425t boot ROM: NuBOOTROM **Rev 3.11** (19 NOV 91) + MD11 **Rev 3.21** (1992-02-20), which adds CD-ROM boot. Its lower half is *not* the 380 ROM, so the Rev 2.0 notes and the fast-boot patches do not apply to it. | file in zip; BE view `scratch/roms/hp425/bootrom_5315_be.bin` 9e2d7e3e... |
| `1818-5108` (NAS, archive.org) | 400t/400s/400dl boot ROM: the same HP Rev 2.0 half + MD12 Rev 2.1 (68030). Not for the 425/433. | 0650f76ef62395e3420d7bcf49af1dd4e634476c |
| `98550a.bin` (MAME `dio98550`, = bitsavers `98550A_1818-4094-X_Rev4.bin`) | The 98550A ROM. It works in the A1416A's place too, since both report as the hi-res Catseye. | d6b23a34850f24525ca5fb36de3deb91196d2dc5 |
| `A1630_A1630-80040.BIN` (bitsavers `DIO_DIO2_Video.zip`) | A1096A "Hyperion" mono VRX ROM (16-bit, bytes duplicated). Kept for a later A1096A model. | c2485c84b1115a62ff9f3c905ada0e505019e61f |
| `Apollo 015891 Token Ring AT` | Apollo ISA token-ring card firmware. The 425t has no ISA slots, so it is not needed. | 87e5ecf259e7b70e77bce8edb3aedee50f6373b7 |

## Byte order

- **Boot ROM.** The dump is little-endian words. Swap every byte pair to get the CPU view.
  - `scratch/roms/hp425/bootrom_4990_be.bin` is that view: SSP 0x100, PC 0x418.
  - The upper half has its own vector table at 0x20000 (SSP 0xFFC007D0, PC 0x21030).
  - The lower half's SHA1 in this view is 6c57648432fc9cbd39021a707f469c7538b7d8b0, the HP9K385's `bootrom_be.bin`.
  - In MAME order the lower half is `1818-5062_98754_9000-380_27c210.bin` (4c0a3929...).
- **Card ROMs** are byte streams. File byte *n* is at card base + 2n + 1.
- **EEPROM.** File byte *k* is EEPROM byte *k*, at bus 0x408001 + 2k.

## Derived images (sim and testing only)

| File | How it is made |
|---|---|
| `scratch/roms/hp425/eeprom_domain.bin` | `1818-4739` with the boot mode switched to Domain. These are the writes the ROM makes after `DOM` + Return: misc-constants byte 0x35B 0x22 → 0x20, write counter 0x34F → 0x0C, section checksum 0x34A/B → B0 7A. |
| `verilator/out/bootrom_fast.bin` | `docs/disasm/tools/bootrom_simpatch.py` on the 256 KB ROM. It patches and re-checksums only the HP half. |
