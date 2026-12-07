# MiSTer Hardware Debugger (`z486_hw_debug` + `z486-dbg`)

`z486_MiSTer` includes an always-on, zero-overhead clock-gated hardware debugger (`ABI 1.11`, magic `"Z486"`). It allows
non-intrusive live inspection, hardware breakpoints, cycle/instruction
single-stepping, trace ring readout, and IA-32 page-table walks over SSH on the
DE10-Nano without modifying `Main_MiSTer` or spinning SignalTap builds.

## Architecture

* **Global Clock Gate (`src/common/z486_cpu_clock_gate.v`):** Uses Cyclone V's
  dedicated `cyclonev_clkena` (`clock_type = "Global Clock"`,
  `ena_register_mode = "falling edge"`, `disable_mode = "low"`). `system`
  (`z486` + synchronous PC peripherals) runs on gated `clk_cpu` with zero fabric
  clock-enable fanout, while `sys_top`, `de10_guest_memory` (`sdram.v`
  auto-refresh), `hps_io`/`hps_ext`, video scanout, and `z486_hw_debug` stay on
  ungated `clk_sys`.
* **Quiesce-Then-Gate (`src/z486_hw_debug.sv`):** On manual `halt`, breakpoint
  match, exception trap, step completion, or stall watchdog trip, the FSM enters
  `ST_DRAIN`: new SDRAM (`mem0` CPU, `mem1` DMA) and DDRAM (`rd`/`we`) requests
  are held back, peripheral `hps_ext` requests (`fdd`/`ide0`/`ide1`) are masked,
  and all in-flight SDRAM/DDRAM bursts plus any active `mgmt_rd`/`mgmt_wr`
  cooldown finish cleanly before `clk_cpu_ce` drops to `0`. Cold reset, OSD
  reset, `ioctl` download, and BIOS copy (`!run`) force `clk_cpu_ce = 1`
  unconditionally.
* **Lightweight HPS MMIO Bridge (`sys/sysmem.sv`):** Exposes a `256 B` control
  window at physical address `0xFF200000` through
  `cyclonev_hps_interface_hps2fpga_light_weight` (`z486_axi3_lw_bridge`).
  `z486-dbg` verifies FPGA user mode (`fpgamgrregs.stat == 0x4` and
  `gp_in[31] == 0`) and automatically releases `rstmgr.brgmodrst.lwhps2fpga` +
  `l3regs.remap` if `Main_MiSTer` left the lightweight bridge in reset.
* **Guest SDRAM Port 2 Inspector:** Connects `sdram.v`'s auxiliary Port 2 to
  `REG_DBG_MEM_ADDR` / `REG_DBG_MEM_DATA` on ungated `clk_sys`, allowing
  `z486-dbg mem` and `z486-dbg vmem` to read physical SDRAM and walk live `CR3`
  page tables even while `clk_cpu` is frozen.
* **Compile-Time Guard:** Define `Z486_DISABLE_HW_DEBUG` to tie off the bridge,
  clock gate, `2` M10Ks, and CPU debug tap to zero logic.

## Building & Deploying `z486-dbg`

Cross-compile a static ARMv7 binary for MiSTer Linux (or build natively on the
DE10-Nano):

```bash
make -C tools/z486-dbg arm
scp tools/z486-dbg/z486-dbg-arm root@<mister-ip>:/media/fat/z486-dbg
```

Run host parser/PTW and RTL simulation tests locally:

```bash
make -C tests test-hw-debug
```

## Triage Recipes on DE10-Nano

```bash
# Non-intrusive live status & CPI check (does not halt CPU)
/media/fat/z486-dbg status

# Arm a 10M-cycle (~118 ms @ 85 MHz) stall watchdog ignoring HLT, plus #PF/#GP/triple-fault traps
/media/fat/z486-dbg watchdog 10m ign_hlt
/media/fat/z486-dbg exc pf,gp,df,triple

# Inspect a live hang or freeze manually
/media/fat/z486-dbg halt
/media/fat/z486-dbg regs
/media/fat/z486-dbg pipe
/media/fat/z486-dbg trace 64

# Walk guest page tables and dump stack or faulting code
/media/fat/z486-dbg vmem auto 0x80123400 128

# Step 1 cycle, step 1 macro-instruction, or set a CS:EIP / fetch breakpoint
/media/fat/z486-dbg step 1
/media/fat/z486-dbg stepi
/media/fat/z486-dbg bp 0 0008:00104520
/media/fat/z486-dbg resume
```

## `DBG_SEL` Indirect Tap Summary (`0x00..0x1F`)

| `DBG_SEL` | Content |
|-----------|---------|
| `0x00..0x07` | `EAX, ECX, EDX, EBX, ESP, EBP, ESI, EDI` |
| `0x08..0x09` | `EIP`, `EFLAGS` |
| `0x0A..0x0D` | `{CS, ES}`, `{DS, SS}`, `{GS, FS}`, `CS.base` |
| `0x0E..0x12` | `CR0`, `CR2`, `CR3`, `DR6`, `DR7` |
| `0x13` | `MODE_EVENT`: `CPL`, `PE/PG/S32/D/VM`, `halted`, `fault`, `uc_active`, `x87`, last exc/ev vectors |
| `0x14` | `SEQ_FRONT`: `{EX_opcode[7:0], D2_opcode[7:0], 4'd0, uc_addr[11:0]}` |
| `0x15` | `PIPE_STALLS`: `k1q_avail`, `k2q_avail`, D2/VIPT hazard, lifecycle (`i_issue..i_rni_delay`), all `stall_*` bits |
| `0x16` | `DATA_ACCESS`: bus strobes, paging submit/service/wait, VIPT `ex`/`replay`/`wb`/`rmw`/`slow`, `ucrd_slow`, `fast_store` |
| `0x17` | `CACHE_PG`: `dcache` & `icache` request/accept/complete, `page_fault` flags & error code, `pf_req/ack_toggle` |
| `0x18..0x1B` | `dbg_x87_state`, physical bus address `{addr, 2'b00}`, `SOC_PERIPH` (`boot/post/fdc/ide/dma/mm/ddram/sdram`), `paging_linear_addr` |
| `0x1C..0x1F` | 32-bit counters: `cycles`, `issued`, `uops`, `flushes` |
