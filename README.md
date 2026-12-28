# z486 MiSTer core

z486_MiSTer is a PC core for MiSTer built around the
[z486 CPU](https://github.com/nand2mario/z486), an 80486-class 8-stage
pipelined FPGA CPU written in SystemVerilog with integrated x87 floating-point
support.

At 90 MHz (45 MHz SoC bus) on the DE10-Nano, the `20261228` release runs the
maximum-detail DOOM timedemo at **54.5 FPS**, 3DBench at **132.8 FPS**, PC
Player Benchmark at **26.3 FPS**, Quake at **18.2 FPS**, and Norton SysInfo at
**388.6** — Pentium 90–100 class across DOS, Windows 3.11, Windows 95,
Windows NT 4.0, DOOM, Quake, and Diablo.

The core uses the DE10-Nano's on-board 64-bit HPS DDR3 memory for guest RAM
(supporting 16, 32, 64, or 128 MB configurations) — **no external SDRAM module
is required**. Video hardware provides VGA and ET4000-compatible SVGA modes.

## Trying It

z486_MiSTer runs on a stock DE10-Nano with no SDRAM add-on required. It
requires MiSTer main `MiSTer_20260823` or newer; run `Scripts` → `update`
before installing the core.

Download the latest build from the
[releases page](https://github.com/nand2mario/z486_MiSTer/releases), then place
the files as follows:

- `z486_*.rbf` in `/media/fat/_Computer`
- [boot0.rom](verilator/boot0.rom), [boot1.rom](verilator/boot1.rom), and disk
  images (`.vhd`) in `/media/fat/games/Z486`

Development and compatibility discussion is available in the
[MiSTer FPGA forum thread](https://misterfpga.org/viewtopic.php?t=10667).

## Serial port

COM3 is a 16550A at `3E8h`, IRQ 4. It connects to the MiSTer UART when the core's UART connection is set to PPP, Modem or Console. At 115200 baud or below, the guest's divisor must match the configured speed. Faster link speeds act as turbo, so a guest setting of 115200 runs at the link speed. MIDI mode keeps the UART for MPU-401 output. MT32-pi on the user port and the PS/2 mouse (IRQ 12) work in every mode.

To use the MiSTer virtual modem, set the UART connection to Modem and choose a baud rate, then configure your DOS communications program for COM3 (`3E8h`, IRQ 4) at that same rate. Modem mode uses the UART, so MidiLink MIDI output is unavailable while it is selected.

## Network (NE2000)

The core has an NE2000-compatible network card at `300h`. Turn it on in the OSD under Hardware, *NE2000 Network*, with IRQ 3 or IRQ 9. DOS programs use it through an NE2000 packet driver, e.g. Crynwr's `NE2000 0x60 3 0x300`, then mTCP (`DHCP`, `PING`, `HTGET`, `TELNET`, `FTP`). The PC appears on your network as a machine of its own with the MAC address `02:4E:45:32:4B:01` and gets its address from your router by DHCP.

The DE10-Nano's network port belongs to the MiSTer's Linux side, so frames pass through a small helper program there, [MiSTer NetBridge](https://github.com/jnngill/MiSTer_NetBridge). Install it once (with update_all/Downloader or by hand, see its README) and run `netbridge` from the Scripts menu to turn it on; it starts by itself at every boot from then on. The MiSTer must be on a cable, not Wi-Fi. A 1 MB HTTP download from another machine on the network takes about 3 seconds with mTCP's default settings.

The card is `src/soc/netbridge/netbridge_ne2000.sv`, taken from NetBridge along with the bridge and the DDR arbiter it uses.

## Shared folders, CPU speed, and debugging

* [MISTERFS](doc/misterfs.md) shares `/media/fat/games/Z486/shared` with DOS using the current ao486 driver. If using EMM386, reserve `CE00-CFFF` before loading the driver.
* The OSD offers Full, 56, 30, 15, 6, 5, 4 and 3 MHz-equivalent execution rates. Existing four-speed SYSCTL commands remain compatible; use the OSD for the four new rates. The [SYSCTL interface](doc/sysctl.md) documents core/version detection for future utility updates.
* The [hardware debugger](doc/hw_debug.md) (`tools/z486-dbg`) provides non-intrusive live status/CPI inspection, hardware breakpoints, exception/watchdog traps, cycle/instruction stepping, trace ring capture, and live `CR3` page-table walks over SSH on the DE10-Nano.
