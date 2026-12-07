// SPDX-License-Identifier: MIT
/* Shared z486_hw_debug MMIO register map (Cyclone V lightweight bridge 0xFF200000). */
#ifndef Z486_REGS_H
#define Z486_REGS_H

#include <stdint.h>

#define Z486_MAGIC                UINT32_C(0x5a343836) /* "Z486" */
#define ABI_VERSION_DBG           UINT32_C(0x0001000b) /* v1.11 */

/* Cyclone V HPS physical addresses on DE10-Nano (MiSTer) */
#define Z486_LW_REGS_PHYS         UINT64_C(0xff200000)
#define Z486_FPGAMGR_REGS_PHYS    UINT64_C(0xff706000)
#define Z486_FPGAMGR_STAT_OFF     0x00U /* [2:0] == 0x4 in User Mode */
#define Z486_FPGAMGR_GPI_OFF      0x14U /* fpgamgrregs.gpi: gp_in[31] == 0 when ready */
#define Z486_L3REGS_PHYS          UINT64_C(0xff800000)
#define Z486_L3REGS_REMAP_OFF     0x00U /* WO: bit0=mpuzero, bit3=h2f, bit4=lwh2f */
#define Z486_RSTMGR_PHYS          UINT64_C(0xffd05000)
#define Z486_RSTMGR_BRGMODRST_OFF 0x1cU /* RW: bit1=lwhps2fpga (0=enabled) */
#define Z486_SVGA_LFB_GUEST_BASE  UINT32_C(0x0f800000)
#define Z486_SVGA_LFB_GUEST_SIZE  UINT32_C(0x00400000)
#define Z486_SVGA_LFB_HPS_PHYS    UINT64_C(0x3f800000)

/* 256-byte MMIO window at 0xFF200000 */
#define REG_MAGIC                 0x00U
#define REG_ABI                   0x04U
#define REG_CONTROL               0x08U
#define REG_SIZE                  0x24U
#define REG_BOOT_STATUS           0x28U
#define REG_CPU_CS                0x2cU
#define REG_CPU_EIP               0x30U
#define REG_GUEST_RAM             0x7cU

/* 512 x 72-bit M10K trace ring window */
#define REG_DBG_TRACE_IDX         0xa0U
#define REG_DBG_TRACE_LO          0xa4U
#define REG_DBG_TRACE_HI          0xa8U
#define REG_DBG_TRACE_EXTRA       0xacU

/* Bus status, SDRAM Port 2 inspector, and core clock */
#define REG_BUS_STATUS            0xb0U
#define REG_DBG_MEM_ADDR          0xb4U
#define REG_DBG_MEM_DATA          0xb8U
#define REG_CLOCK_HZ              0xc8U

/* Hardware debugger control, breakpoints, exception trap, and watchdog */
#define REG_DBG_CTRL              0xd0U
#define REG_DBG_STATUS            0xd4U
#define REG_DBG_SEL               0xd8U
#define REG_DBG_DATA              0xdcU
#define REG_DBG_STEP_CNT          0xe0U
#define REG_DBG_WATCHDOG          0xe4U
#define REG_DBG_BP0_EIP           0xe8U
#define REG_DBG_BP0_CTRL          0xecU
#define REG_DBG_BP1_EIP           0xf0U
#define REG_DBG_BP1_CTRL          0xf4U
#define REG_DBG_EXC_MASK          0xf8U
#define REG_DBG_WD_COUNT          0xfcU

/* REG_DBG_CTRL command pulses and config bits */
#define DBG_CMD_HALT              (1U << 0)
#define DBG_CMD_RESUME            (1U << 1)
#define DBG_CMD_STEP_CYCLES       (1U << 2)
#define DBG_CMD_STEP_INST         (1U << 3)
#define DBG_CMD_TRACE_CLEAR       (1U << 4)
#define DBG_CMD_CLR_REASON        (1U << 5)
#define DBG_CFG_TRACE_EN          (1U << 8)
#define DBG_CFG_TRACE_CYCLE       (1U << 9)
#define DBG_CFG_HALT_TRIPLE       (1U << 10)
#define DBG_CFG_HALT_FAULT        (1U << 11)
#define DBG_CFG_WD_IGN_HLT        (1U << 12)
#define DBG_CFG_WRITE             (1U << 31)

/* REG_DBG_STATUS bits */
#define DBG_ST_HALTED             (1U << 0)
#define DBG_ST_DRAINING           (1U << 1)
#define DBG_ST_STEPPING           (1U << 2)
#define DBG_ST_MEM_IDLE           (1U << 3)
#define DBG_ST_PRESENT            (1U << 24)

/* REG_DBG_MEM_ADDR status bits */
#define DBG_MEM_DONE              (1U << 30)
#define DBG_MEM_BUSY              (1U << 31)

/* 32-entry indirect DBG_SEL mux (z486.sv + system.sv) */
enum z486_dbg_sel_id {
	SEL_EAX         = 0x00,
	SEL_ECX         = 0x01,
	SEL_EDX         = 0x02,
	SEL_EBX         = 0x03,
	SEL_ESP         = 0x04,
	SEL_EBP         = 0x05,
	SEL_ESI         = 0x06,
	SEL_EDI         = 0x07,
	SEL_EIP         = 0x08,
	SEL_EFLAGS      = 0x09,
	SEL_CS_ES       = 0x0a,
	SEL_DS_SS       = 0x0b,
	SEL_GS_FS       = 0x0c,
	SEL_CS_BASE     = 0x0d,
	SEL_CR0         = 0x0e,
	SEL_CR2         = 0x0f,
	SEL_CR3         = 0x10,
	SEL_DR6         = 0x11,
	SEL_DR7         = 0x12,
	SEL_MODE_EVENT  = 0x13,
	SEL_SEQ_FRONT   = 0x14,
	SEL_PIPE_STALLS = 0x15,
	SEL_DATA_ACCESS = 0x16,
	SEL_CACHE_PG    = 0x17,
	SEL_X87_STATE   = 0x18,
	SEL_BUS_PHYS    = 0x19,
	SEL_SOC_PERIPH  = 0x1a,
	SEL_DEMAND_LIN  = 0x1b,
	SEL_CYCLES      = 0x1c,
	SEL_ISSUED      = 0x1d,
	SEL_UOPS        = 0x1e,
	SEL_FLUSHES     = 0x1f,
};

static inline uint32_t reg_read(volatile uint32_t *regs, unsigned offset)
{
	uint32_t value = regs[offset / 4U];
	__sync_synchronize();
	return value;
}

static inline void reg_write(volatile uint32_t *regs, unsigned offset,
			     uint32_t value)
{
	__sync_synchronize();
	regs[offset / 4U] = value;
	__sync_synchronize();
}

#endif /* Z486_REGS_H */
