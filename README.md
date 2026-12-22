# z486 MiSTer core

z486_MiSTer is a PC core for MiSTer built around the
[z486 CPU](https://github.com/nand2mario/z486), an 80486-class pipelined FPGA
CPU written in SystemVerilog with integrated x87 floating-point support.

At 90 MHz (45 MHz SoC bus) on the DE10-Nano, the `20261222` release runs the
maximum-detail DOOM timedemo at **48.6 FPS**, 3DBench at **106.2 FPS**, PC
Player Benchmark at **23.5 FPS**, Quake at **16.8 FPS**, and Norton SysInfo at
**325.6** — early Pentium-75/90 class across DOS, Windows 3.11, Windows 95,
and Windows NT 4.0.

The core uses MiSTer SDRAM for system memory and supports 16, 32, 64, or 128 MB
configurations. Video hardware provides VGA and ET4000-compatible SVGA modes.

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
