# z486 MiSTer core

z486_MiSTer is a PC core for MiSTer built around the
[z486 CPU](https://github.com/nand2mario/z486), an 80486-class pipelined FPGA
CPU written in SystemVerilog with integrated x87 floating-point support.

At 85 MHz on the DE10-Nano, the `20261207` release runs the maximum-detail
DOOM timedemo at **38.5 FPS**, 3DBench at **73.7 FPS**, PC Player Benchmark at
**18.7 FPS**, Quake at **9.5 FPS**, and Norton SysInfo at **252** — roughly
486DX2-66 to DX4-100 class across DOS, Windows 3.11, and Windows 95.

The core uses MiSTer SDRAM for system memory and supports 16, 32, 64, or 128 MB
configurations. Video hardware provides VGA and ET4000-compatible SVGA modes.

## Branches

* **`main` (unified micro-op core, current):** Uses the `main` branch of
  [z486](https://github.com/nand2mario/z486), where all instructions execute
  through a unified 80-bit clean-room micro-op pipeline with a 512-entry BTB,
  4-entry RSB, 2-line loop cache, single-cycle 32-bit shifts/rotates, fused
  memory/RMW/stack ops, and direct x87 dispatch. Also includes the always-on
  clock-gated hardware debugger (`z486-dbg`).
* **`1.x` (legacy 386-ROM core, frozen):** Preserves the earlier `20261025`
  MiSTer release built around the original Intel 80386 microcode ROM paired
  with hardwired common-instruction fast paths.

## Trying It

z486_MiSTer requires an SDRAM module. The SDRAM XS-D v2.5 module has been
verified to work. It also requires MiSTer main `MiSTer_20260823` or newer;
run `Scripts` → `update` before installing the core.

Download the latest build from the
[releases page](https://github.com/nand2mario/z486_MiSTer/releases), then place
the files as follows:

- `z486_*.rbf` in `/media/fat/_Computer`
- [boot0.rom](verilator/boot0.rom), [boot1.rom](verilator/boot1.rom), and disk
  images (`.vhd`) in `/media/fat/games/Z486`

Development and compatibility discussion is available in the
[MiSTer FPGA forum thread](https://misterfpga.org/viewtopic.php?t=10667).

## Shared folders, CPU speed, and debugging

* [MISTERFS](doc/misterfs.md) shares `/media/fat/games/Z486/shared` with DOS using the current ao486 driver. If using EMM386, reserve `CE00-CFFF` before loading the driver.
* The OSD offers Full, 56, 30, 15, 6, 5, 4 and 3 MHz-equivalent execution rates. Existing four-speed SYSCTL commands remain compatible; use the OSD for the four new rates. The [SYSCTL interface](doc/sysctl.md) documents core/version detection for future utility updates.
* The [hardware debugger](doc/hw_debug.md) (`tools/z486-dbg`) provides non-intrusive live status/CPI inspection, hardware breakpoints, exception/watchdog traps, cycle/instruction stepping, trace ring capture, and live `CR3` page-table walks over SSH on the DE10-Nano.
