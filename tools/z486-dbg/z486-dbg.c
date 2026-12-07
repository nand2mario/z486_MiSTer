// SPDX-License-Identifier: MIT
/* Non-intrusive hardware debugger CLI for z486_MiSTer (DE10-Nano).
 * Maps the 256-byte control window on Cyclone V's lightweight HPS-to-FPGA
 * bridge (0xFF200000) via /dev/mem alongside an unmodified Main_MiSTer.
 */
#define _GNU_SOURCE
#include "z486_regs.h"

#include <ctype.h>
#include <errno.h>
#include <fcntl.h>
#include <inttypes.h>
#include <stdbool.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <strings.h>
#include <sys/mman.h>
#include <time.h>
#include <unistd.h>

struct z486_ptw_result {
	bool     present;
	bool     large_4m;
	uint32_t pde_phys;
	uint32_t pde;
	uint32_t pte_phys;
	uint32_t pte;
	uint32_t paddr;
	uint32_t page_rem;
};

struct z486_bp_spec {
	bool     enable;
	bool     cs_wild;
	bool     on_fetch;
	uint16_t cs;
	uint32_t eip;
};

typedef int (*z486_phys_read_u32_fn)(void *opaque, uint32_t paddr, uint32_t *out);

/* Pure parser & PTW helpers (unit-tested in test_z486_dbg.c) */

int z486_dbg_parse_u32(const char *s, uint32_t *out)
{
	char *end = NULL;
	unsigned long long v;

	if (!s || !*s || !out)
		return -1;
	errno = 0;
	v = strtoull(s, &end, 0);
	if (errno || end == s || *end != '\0' || v > UINT32_MAX)
		return -1;
	*out = (uint32_t)v;
	return 0;
}

int z486_dbg_parse_count(const char *s, uint32_t *out)
{
	char *end = NULL;
	unsigned long long v;
	unsigned long long mult = 1ULL;

	if (!s || !*s || !out)
		return -1;
	if (!strcasecmp(s, "off") || !strcasecmp(s, "none")) {
		*out = 0;
		return 0;
	}
	errno = 0;
	v = strtoull(s, &end, 0);
	if (errno || end == s)
		return -1;
	if (*end != '\0') {
		if (!strcasecmp(end, "k"))
			mult = 1000ULL;
		else if (!strcasecmp(end, "m"))
			mult = 1000000ULL;
		else if (!strcasecmp(end, "ki"))
			mult = 1024ULL;
		else if (!strcasecmp(end, "mi"))
			mult = 1048576ULL;
		else
			return -1;
	}
	if (v > UINT32_MAX / mult)
		return -1;
	*out = (uint32_t)(v * mult);
	return 0;
}

int z486_dbg_parse_bp(const char *spec, bool on_fetch, struct z486_bp_spec *out)
{
	const char *colon;
	char *end = NULL;
	unsigned long long cs_val = 0, eip_val = 0;

	if (!spec || !*spec || !out)
		return -1;
	memset(out, 0, sizeof(*out));
	if (!strcasecmp(spec, "off") || !strcasecmp(spec, "none") ||
	    !strcasecmp(spec, "clear")) {
		out->enable = false;
		return 0;
	}
	out->enable = true;
	out->on_fetch = on_fetch;
	colon = strchr(spec, ':');
	if (!colon) {
		out->cs_wild = true;
		errno = 0;
		eip_val = strtoull(spec, &end, 16);
		if (errno || end == spec || *end != '\0' || eip_val > UINT32_MAX)
			return -1;
		out->eip = (uint32_t)eip_val;
		return 0;
	}
	if (colon == spec)
		return -1;
	if (colon - spec == 1 && spec[0] == '*') {
		out->cs_wild = true;
	} else {
		char cs_buf[32];
		size_t n = (size_t)(colon - spec);
		if (n >= sizeof(cs_buf))
			return -1;
		memcpy(cs_buf, spec, n);
		cs_buf[n] = '\0';
		errno = 0;
		cs_val = strtoull(cs_buf, &end, 16);
		if (errno || end == cs_buf || *end != '\0' || cs_val > 0xffffULL)
			return -1;
		out->cs = (uint16_t)cs_val;
		out->cs_wild = false;
	}
	errno = 0;
	eip_val = strtoull(colon + 1, &end, 16);
	if (errno || end == colon + 1 || *end != '\0' || eip_val > UINT32_MAX)
		return -1;
	out->eip = (uint32_t)eip_val;
	return 0;
}

int z486_dbg_parse_exc_spec(const char *spec, uint32_t *mask_out,
			    bool *triple_out)
{
	char buf[256];
	char *tok, *save = NULL;
	uint32_t mask = 0;
	bool triple = false;

	if (!spec || !*spec || !mask_out || !triple_out)
		return -1;
	if (!strcasecmp(spec, "off") || !strcasecmp(spec, "none")) {
		*mask_out = 0;
		*triple_out = false;
		return 0;
	}
	if (isdigit((unsigned char)spec[0]) && !strchr(spec, ',')) {
		uint32_t v = 0;
		if (z486_dbg_parse_u32(spec, &v) != 0)
			return -1;
		*mask_out = v;
		*triple_out = false;
		return 0;
	}
	if (strlen(spec) >= sizeof(buf))
		return -1;
	strcpy(buf, spec);
	for (tok = strtok_r(buf, ",", &save); tok; tok = strtok_r(NULL, ",", &save)) {
		if (tok[0] == '#')
			tok++;
		if (!strcasecmp(tok, "de")) mask |= (1U << 0);
		else if (!strcasecmp(tok, "db")) mask |= (1U << 1);
		else if (!strcasecmp(tok, "nmi")) mask |= (1U << 2);
		else if (!strcasecmp(tok, "bp")) mask |= (1U << 3);
		else if (!strcasecmp(tok, "of")) mask |= (1U << 4);
		else if (!strcasecmp(tok, "br")) mask |= (1U << 5);
		else if (!strcasecmp(tok, "ud")) mask |= (1U << 6);
		else if (!strcasecmp(tok, "nm")) mask |= (1U << 7);
		else if (!strcasecmp(tok, "df")) mask |= (1U << 8);
		else if (!strcasecmp(tok, "ts")) mask |= (1U << 10);
		else if (!strcasecmp(tok, "np")) mask |= (1U << 11);
		else if (!strcasecmp(tok, "ss")) mask |= (1U << 12);
		else if (!strcasecmp(tok, "gp")) mask |= (1U << 13);
		else if (!strcasecmp(tok, "pf")) mask |= (1U << 14);
		else if (!strcasecmp(tok, "mf")) mask |= (1U << 16);
		else if (!strcasecmp(tok, "ac")) mask |= (1U << 17);
		else if (!strcasecmp(tok, "triple") || !strcasecmp(tok, "tf"))
			triple = true;
		else {
			uint32_t vec = 0;
			if (z486_dbg_parse_u32(tok, &vec) != 0 || vec >= 32U)
				return -1;
			mask |= (1U << vec);
		}
	}
	*mask_out = mask;
	*triple_out = triple;
	return 0;
}

int z486_dbg_walk_pt32_cb(z486_phys_read_u32_fn rd_fn, void *opaque,
			  uint32_t cr3, bool pse, uint32_t vaddr,
			  struct z486_ptw_result *res)
{
	uint32_t pdi = (vaddr >> 22) & 0x3ffU;
	uint32_t pti = (vaddr >> 12) & 0x3ffU;
	uint32_t pde_phys = (cr3 & 0xfffff000U) + (pdi * 4U);
	uint32_t pde = 0, pte_phys = 0, pte = 0;

	if (!rd_fn || !res)
		return -1;
	memset(res, 0, sizeof(*res));
	res->pde_phys = pde_phys;
	if (rd_fn(opaque, pde_phys, &pde) != 0)
		return -1;
	res->pde = pde;
	if (!(pde & 1U)) {
		res->present = false;
		return 0;
	}
	if (pse && (pde & 0x80U)) {
		uint32_t off = vaddr & 0x003fffffU;
		res->present = true;
		res->large_4m = true;
		res->paddr = (pde & 0xffc00000U) | off;
		res->page_rem = 0x00400000U - off;
		return 0;
	}
	pte_phys = (pde & 0xfffff000U) + (pti * 4U);
	res->pte_phys = pte_phys;
	if (rd_fn(opaque, pte_phys, &pte) != 0)
		return -1;
	res->pte = pte;
	if (!(pte & 1U)) {
		res->present = false;
		return 0;
	}
	res->present = true;
	res->large_4m = false;
	res->paddr = (pte & 0xfffff000U) | (vaddr & 0x00000fffU);
	res->page_rem = 0x00001000U - (vaddr & 0x00000fffU);
	return 0;
}

static inline uint32_t read_le32_buf(const uint8_t *p)
{
	return (uint32_t)p[0] |
	       ((uint32_t)p[1] << 8) |
	       ((uint32_t)p[2] << 16) |
	       ((uint32_t)p[3] << 24);
}

struct z486_buf_reader {
	const uint8_t *ram;
	size_t         ram_size;
};

static int buf_read_u32(void *opaque, uint32_t paddr, uint32_t *out)
{
	const struct z486_buf_reader *b = (const struct z486_buf_reader *)opaque;
	if (!b || !b->ram || (size_t)paddr + 4U > b->ram_size)
		return -1;
	*out = read_le32_buf(b->ram + paddr);
	return 0;
}

int z486_dbg_walk_pt32(const uint8_t *ram, size_t ram_size,
		       uint32_t cr3, bool pse, uint32_t vaddr,
		       struct z486_ptw_result *res)
{
	struct z486_buf_reader b = { .ram = ram, .ram_size = ram_size };
	return z486_dbg_walk_pt32_cb(buf_read_u32, &b, cr3, pse, vaddr, res);
}

static int read_sysfs_line(const char *path, char *buf, size_t len)
{
	FILE *f;
	size_t n;

	if (!path || !buf || len == 0)
		return -1;
	f = fopen(path, "r");
	if (!f)
		return -1;
	if (!fgets(buf, (int)len, f)) {
		fclose(f);
		return -1;
	}
	fclose(f);
	n = strlen(buf);
	while (n > 0 && (buf[n - 1] == '\n' || buf[n - 1] == '\r' ||
			 buf[n - 1] == ' ' || buf[n - 1] == '\t'))
		buf[--n] = '\0';
	return 0;
}

bool z486_dbg_fpga_operating(const char *state_path)
{
	char state[64];

	if (read_sysfs_line(state_path, state, sizeof(state)) != 0)
		return false;
	return (strcmp(state, "operating") == 0) ||
	       (strcmp(state, "user mode") == 0);
}

bool z486_dbg_fpgamgr_ready(uint32_t stat_reg, uint32_t gpi_reg)
{
	return ((stat_reg & 0x7U) == 0x4U) && ((gpi_reg & (1U << 31)) == 0U);
}

#ifndef Z486_DBG_NO_MAIN

static const char *halt_reason_name(unsigned reason)
{
	static const char *const names[] = {
		"none",
		"manual_halt",
		"step_cycles",
		"step_inst",
		"step_inst_timeout",
		"bp0",
		"bp1",
		"watchdog",
		"exception",
		"triple_fault",
	};
	if (reason < sizeof(names) / sizeof(names[0]))
		return names[reason];
	return "unknown";
}

static const char *exc_vec_name(unsigned vec)
{
	static const char *const names[32] = {
		"#DE", "#DB", "NMI", "#BP", "#OF", "#BR", "#UD", "#NM",
		"#DF", "CSO", "#TS", "#NP", "#SS", "#GP", "#PF", "res15",
		"#MF", "#AC", "#MC", "#XM", "#VE", "#CP", "r22", "r23",
		"r24", "r25", "r26", "r27", "r28", "r29", "r30", "r31",
	};
	if (vec < 32U)
		return names[vec];
	return "IRQ/SW";
}

struct dbg_ctx {
	int                fd;
	volatile uint32_t *regs;
	size_t             regs_map_size;
	uint32_t           ram_size;
};

static uint32_t dbg_read_sel(volatile uint32_t *regs, unsigned sel)
{
	reg_write(regs, REG_DBG_SEL, sel & 0x1fU);
	/* Dummy readback guarantees the 2-cycle multicycle capture settled. */
	(void)reg_read(regs, REG_DBG_SEL);
	return reg_read(regs, REG_DBG_DATA);
}

static void sleep_us(unsigned us)
{
	struct timespec ts;
	ts.tv_sec = (time_t)(us / 1000000U);
	ts.tv_nsec = (long)(us % 1000000U) * 1000L;
	nanosleep(&ts, NULL);
}

static int wait_for_halt(volatile uint32_t *regs, unsigned timeout_ms,
			 uint32_t *status_out)
{
	unsigned waited_us = 0;

	while (waited_us <= timeout_ms * 1000U) {
		uint32_t st = reg_read(regs, REG_DBG_STATUS);
		if (status_out)
			*status_out = st;
		if (st & DBG_ST_HALTED)
			return 0;
		sleep_us(200);
		waited_us += 200U;
	}
	return -1;
}

static int ensure_cyclonev_lw_bridge(int mem_fd, long page_size, bool allow_init)
{
	volatile uint32_t *fpgamgr;
	uint32_t stat, gpi;

	fpgamgr = mmap(NULL, (size_t)page_size, PROT_READ, MAP_SHARED,
		       mem_fd, (off_t)Z486_FPGAMGR_REGS_PHYS);
	if (fpgamgr == MAP_FAILED) {
		perror("mmap fpgamgrregs (0xFF706000)");
		return -1;
	}
	stat = reg_read(fpgamgr, Z486_FPGAMGR_STAT_OFF);
	gpi = reg_read(fpgamgr, Z486_FPGAMGR_GPI_OFF);
	munmap((void *)fpgamgr, (size_t)page_size);

	if (!z486_dbg_fpgamgr_ready(stat, gpi)) {
		fprintf(stderr,
			"FPGA is not in user mode (fpgamgr.stat=0x%08x, gpi=0x%08x); load the z486 core in MiSTer before running z486-dbg\n",
			stat, gpi);
		return -1;
	}

	volatile uint32_t *rstmgr = mmap(NULL, (size_t)page_size,
					 PROT_READ | PROT_WRITE, MAP_SHARED,
					 mem_fd, (off_t)Z486_RSTMGR_PHYS);
	if (rstmgr == MAP_FAILED) {
		perror("mmap rstmgr (0xFFD05000)");
		return -1;
	}
	uint32_t brg = reg_read(rstmgr, Z486_RSTMGR_BRGMODRST_OFF);
	if (brg & (1U << 1)) {
		if (!allow_init) {
			munmap((void *)rstmgr, (size_t)page_size);
			fprintf(stderr,
				"Cyclone V lwhps2fpga bridge is held in reset (brgmodrst=0x%08x) and --no-bridge-init was set\n",
				brg);
			return -1;
		}
		reg_write(rstmgr, Z486_RSTMGR_BRGMODRST_OFF, brg & ~(1U << 1));
		volatile uint32_t *l3regs = mmap(NULL, (size_t)page_size,
						 PROT_READ | PROT_WRITE, MAP_SHARED,
						 mem_fd, (off_t)Z486_L3REGS_PHYS);
		if (l3regs != MAP_FAILED) {
			/* Keep mpuzero (0x01) + hps2fpga (0x08) + lwhps2fpga (0x10) visible. */
			reg_write(l3regs, Z486_L3REGS_REMAP_OFF, 0x19U);
			munmap((void *)l3regs, (size_t)page_size);
		}
	}
	munmap((void *)rstmgr, (size_t)page_size);
	return 0;
}

static int dbg_open(struct dbg_ctx *ctx, uint64_t phys_override, bool allow_bridge_init)
{
	static const char *const fpga_paths[] = {
		"/sys/class/fpga_manager/fpga0/state",
		"/sys/class/fpga/fpga0/status",
	};
	long page_size = sysconf(_SC_PAGESIZE);
	uint64_t base = phys_override ? phys_override : Z486_LW_REGS_PHYS;
	char state[64];

	memset(ctx, 0, sizeof(*ctx));
	ctx->fd = -1;
	ctx->regs = MAP_FAILED;

	for (size_t i = 0; i < sizeof(fpga_paths) / sizeof(fpga_paths[0]); i++) {
		if (read_sysfs_line(fpga_paths[i], state, sizeof(state)) == 0 &&
		    !z486_dbg_fpga_operating(fpga_paths[i])) {
			fprintf(stderr,
				"FPGA bitstream not active (%s = '%s'); refusing /dev/mem access\n",
				fpga_paths[i], state);
			return -1;
		}
	}

	ctx->fd = open("/dev/mem", O_RDWR | O_SYNC);
	if (ctx->fd < 0) {
		perror("open /dev/mem");
		return -1;
	}

	if (base == Z486_LW_REGS_PHYS) {
		if (ensure_cyclonev_lw_bridge(ctx->fd, page_size, allow_bridge_init) != 0) {
			close(ctx->fd);
			ctx->fd = -1;
			return -1;
		}
	}

	uint64_t page_base = base & ~((uint64_t)page_size - 1ULL);
	uint64_t page_off = base - page_base;
	ctx->regs_map_size = (size_t)page_size;
	uint8_t *map = mmap(NULL, ctx->regs_map_size, PROT_READ | PROT_WRITE,
			    MAP_SHARED, ctx->fd, (off_t)page_base);
	if (map == MAP_FAILED) {
		perror("mmap /dev/mem regs");
		close(ctx->fd);
		ctx->fd = -1;
		return -1;
	}
	ctx->regs = (volatile uint32_t *)(map + page_off);

	uint32_t magic = reg_read(ctx->regs, REG_MAGIC);
	uint32_t abi = reg_read(ctx->regs, REG_ABI);
	if (magic != Z486_MAGIC) {
		fprintf(stderr,
			"z486 magic mismatch at 0x%" PRIx64 " (got 0x%08x, expected 0x%08x)\n",
			base, magic, Z486_MAGIC);
		munmap(map, ctx->regs_map_size);
		close(ctx->fd);
		ctx->fd = -1;
		ctx->regs = MAP_FAILED;
		return -1;
	}
	if (abi < ABI_VERSION_DBG) {
		fprintf(stderr,
			"bitstream ABI 0x%08x lacks hardware debugger (need >= 0x%08x)\n",
			abi, ABI_VERSION_DBG);
		munmap(map, ctx->regs_map_size);
		close(ctx->fd);
		ctx->fd = -1;
		ctx->regs = MAP_FAILED;
		return -1;
	}
	uint32_t status = reg_read(ctx->regs, REG_DBG_STATUS);
	if (!(status & DBG_ST_PRESENT)) {
		fprintf(stderr, "bitstream was built with Z486_DISABLE_HW_DEBUG\n");
		munmap(map, ctx->regs_map_size);
		close(ctx->fd);
		ctx->fd = -1;
		ctx->regs = MAP_FAILED;
		return -1;
	}
	ctx->ram_size = reg_read(ctx->regs, REG_SIZE);
	return 0;
}

static void dbg_close(struct dbg_ctx *ctx)
{
	if (ctx->regs != MAP_FAILED && ctx->regs != NULL) {
		long page_size = sysconf(_SC_PAGESIZE);
		uintptr_t p = (uintptr_t)ctx->regs & ~((uintptr_t)page_size - 1U);
		munmap((void *)p, ctx->regs_map_size);
		ctx->regs = MAP_FAILED;
	}
	if (ctx->fd >= 0) {
		close(ctx->fd);
		ctx->fd = -1;
	}
}

/* Read 1 aligned 32-bit dword from guest SDRAM Port 2 (or SVGA LFB in DDR3). */
static int hw_read_phys_u32(void *opaque, uint32_t paddr, uint32_t *out)
{
	struct dbg_ctx *ctx = (struct dbg_ctx *)opaque;
	uint32_t aligned = paddr & ~3U;

	if (aligned >= Z486_SVGA_LFB_GUEST_BASE &&
	    aligned < Z486_SVGA_LFB_GUEST_BASE + Z486_SVGA_LFB_GUEST_SIZE) {
		long page_size = sysconf(_SC_PAGESIZE);
		uint64_t hps_phys = Z486_SVGA_LFB_HPS_PHYS +
				    (aligned - Z486_SVGA_LFB_GUEST_BASE);
		uint64_t pg = hps_phys & ~((uint64_t)page_size - 1ULL);
		uint8_t *m = mmap(NULL, (size_t)page_size, PROT_READ,
				  MAP_SHARED, ctx->fd, (off_t)pg);
		if (m == MAP_FAILED)
			return -1;
		*out = read_le32_buf(m + (hps_phys - pg));
		munmap(m, (size_t)page_size);
		return 0;
	}

	if (aligned + 4U > ctx->ram_size)
		return -1;

	for (unsigned wait = 0; wait < 10000U; wait++) {
		if (!(reg_read(ctx->regs, REG_DBG_MEM_ADDR) & DBG_MEM_BUSY))
			break;
	}
	reg_write(ctx->regs, REG_DBG_MEM_ADDR, aligned);
	for (unsigned wait = 0; wait < 10000U; wait++) {
		uint32_t st = reg_read(ctx->regs, REG_DBG_MEM_ADDR);
		if ((st & DBG_MEM_DONE) && !(st & DBG_MEM_BUSY)) {
			*out = reg_read(ctx->regs, REG_DBG_MEM_DATA);
			return 0;
		}
	}
	return -1;
}

static int hw_read_phys_bytes(struct dbg_ctx *ctx, uint32_t paddr,
			      uint8_t *dst, uint32_t len)
{
	uint32_t pos = 0;
	while (pos < len) {
		uint32_t cur = paddr + pos;
		uint32_t word = 0;
		if (hw_read_phys_u32(ctx, cur & ~3U, &word) != 0)
			return -1;
		unsigned lane = cur & 3U;
		while (lane < 4U && pos < len) {
			dst[pos++] = (uint8_t)((word >> (lane * 8U)) & 0xffU);
			lane++;
		}
	}
	return 0;
}

static void hexdump(uint32_t base_addr, const uint8_t *buf, uint32_t len)
{
	for (uint32_t off = 0; off < len; off += 16U) {
		uint32_t line = (len - off < 16U) ? (len - off) : 16U;
		printf("  %08x: ", base_addr + off);
		for (uint32_t i = 0; i < 16U; i++) {
			if (i < line)
				printf("%02x ", buf[off + i]);
			else
				printf("   ");
			if (i == 7U)
				putchar(' ');
		}
		printf(" |");
		for (uint32_t i = 0; i < line; i++) {
			unsigned char c = buf[off + i];
			putchar((c >= 0x20U && c < 0x7fU) ? (int)c : '.');
		}
		printf("|\n");
	}
}

static void print_bp_line(int idx, uint32_t eip, uint32_t ctrl)
{
	bool en = (ctrl & (1U << 16)) != 0;
	bool wild = (ctrl & (1U << 17)) != 0;
	bool fetch = (ctrl & (1U << 18)) != 0;
	uint16_t cs = (uint16_t)(ctrl & 0xffffU);

	if (!en) {
		printf("  BP%d: disabled\n", idx);
	} else if (wild) {
		printf("  BP%d: *:%08x (%s)\n", idx, eip, fetch ? "fetch" : "issue");
	} else {
		printf("  BP%d: %04x:%08x (%s)\n", idx, cs, eip, fetch ? "fetch" : "issue");
	}
}

static void cmd_status(struct dbg_ctx *ctx)
{
	uint32_t ctrl_run = reg_read(ctx->regs, REG_CONTROL);
	uint32_t st = reg_read(ctx->regs, REG_DBG_STATUS);
	uint32_t cfg = reg_read(ctx->regs, REG_DBG_CTRL);
	uint32_t bus = reg_read(ctx->regs, REG_BUS_STATUS);
	uint32_t boot = reg_read(ctx->regs, REG_BOOT_STATUS);
	uint32_t clk_hz = reg_read(ctx->regs, REG_CLOCK_HZ);
	uint32_t cs = reg_read(ctx->regs, REG_CPU_CS) & 0xffffU;
	uint32_t eip = reg_read(ctx->regs, REG_CPU_EIP);
	uint32_t seq = dbg_read_sel(ctx->regs, SEL_SEQ_FRONT);
	uint32_t cyc = dbg_read_sel(ctx->regs, SEL_CYCLES);
	uint32_t iss = dbg_read_sel(ctx->regs, SEL_ISSUED);
	uint32_t uops = dbg_read_sel(ctx->regs, SEL_UOPS);
	uint32_t flushes = dbg_read_sel(ctx->regs, SEL_FLUSHES);
	uint32_t tr_idx = reg_read(ctx->regs, REG_DBG_TRACE_IDX);

	const char *state_str = (st & DBG_ST_HALTED)   ? "HALTED" :
				(st & DBG_ST_DRAINING) ? "DRAINING" :
				(st & DBG_ST_STEPPING) ? "STEPPING" : "RUNNING";
	unsigned reason = (st >> 4) & 0xfU;
	unsigned last_vec = (st >> 8) & 0xffU;
	unsigned tr_depth = 1U << ((st >> 25) & 0x7fU);
	unsigned tr_wr = (tr_idx >> 16) & 0x3ffU;
	bool tr_wrap = (tr_idx >> 31) != 0;

	printf("z486 Hardware Debugger (clock=%.2f MHz, guest_ram=%u MiB, run=%u)\n",
	       (double)clk_hz / 1e6, ctx->ram_size >> 20, ctrl_run & 1U);
	printf("  State:      %s (reason=%s, last_exc=0x%02x %s)\n",
	       state_str, halt_reason_name(reason), last_vec, exc_vec_name(last_vec));
	printf("  PC / Seq:   %04x:%08x  uc_addr=0x%03x  D2_op=0x%02x  EX_op=0x%02x\n",
	       cs, eip, seq & 0xfffU, (seq >> 16) & 0xffU, (seq >> 24) & 0xffU);
	printf("  Boot/POST:  stage=%u bios=%u first_inst=%u post=0x%02x\n",
	       boot & 0x7U, (boot >> 3) & 1U, (boot >> 4) & 1U, (boot >> 8) & 0xffU);
	printf("  Buses:      mem_idle=%u sdram_busy=%u ddram_busy=%u mgmt_busy=%u (mem0_rd=%u mem1_rd=%u ddram_rd=%u)\n",
	       bus & 1U, (bus >> 1) & 1U, (bus >> 2) & 1U, (bus >> 3) & 1U,
	       (bus >> 4) & 0xfU, (bus >> 8) & 0xfU, (bus >> 12) & 0xfU);
	printf("  Counters:   cycles=%" PRIu32 "  issued=%" PRIu32 "  uops=%" PRIu32 "  flushes=%" PRIu32,
	       cyc, iss, uops, flushes);
	if (iss > 0)
		printf("  (CPI=%.3f)", (double)cyc / (double)iss);
	printf("\n");
	printf("  Trace:      %s, mode=%s, entries=%u/%u%s\n",
	       (cfg & DBG_CFG_TRACE_EN) ? "enabled" : "disabled",
	       (cfg & DBG_CFG_TRACE_CYCLE) ? "cycle" : "issue",
	       tr_wrap ? tr_depth : tr_wr, tr_depth, tr_wrap ? " (wrapped)" : "");
	printf("  Watchdog:   limit=%" PRIu32 " rem=%" PRIu32 "%s\n",
	       reg_read(ctx->regs, REG_DBG_WATCHDOG),
	       reg_read(ctx->regs, REG_DBG_WD_COUNT),
	       (cfg & DBG_CFG_WD_IGN_HLT) ? " (ign_hlt)" : "");
	printf("  Exc trap:   mask=0x%08x (%s), triple_fault=%s\n",
	       reg_read(ctx->regs, REG_DBG_EXC_MASK),
	       (cfg & DBG_CFG_HALT_FAULT) ? "armed" : "off",
	       (cfg & DBG_CFG_HALT_TRIPLE) ? "armed" : "off");
	print_bp_line(0, reg_read(ctx->regs, REG_DBG_BP0_EIP),
		      reg_read(ctx->regs, REG_DBG_BP0_CTRL));
	print_bp_line(1, reg_read(ctx->regs, REG_DBG_BP1_EIP),
		      reg_read(ctx->regs, REG_DBG_BP1_CTRL));
}

static void cmd_regs(struct dbg_ctx *ctx)
{
	uint32_t eax = dbg_read_sel(ctx->regs, SEL_EAX);
	uint32_t ecx = dbg_read_sel(ctx->regs, SEL_ECX);
	uint32_t edx = dbg_read_sel(ctx->regs, SEL_EDX);
	uint32_t ebx = dbg_read_sel(ctx->regs, SEL_EBX);
	uint32_t esp = dbg_read_sel(ctx->regs, SEL_ESP);
	uint32_t ebp = dbg_read_sel(ctx->regs, SEL_EBP);
	uint32_t esi = dbg_read_sel(ctx->regs, SEL_ESI);
	uint32_t edi = dbg_read_sel(ctx->regs, SEL_EDI);
	uint32_t eip = dbg_read_sel(ctx->regs, SEL_EIP);
	uint32_t efl = dbg_read_sel(ctx->regs, SEL_EFLAGS);
	uint32_t cs_es = dbg_read_sel(ctx->regs, SEL_CS_ES);
	uint32_t ds_ss = dbg_read_sel(ctx->regs, SEL_DS_SS);
	uint32_t gs_fs = dbg_read_sel(ctx->regs, SEL_GS_FS);
	uint32_t cs_base = dbg_read_sel(ctx->regs, SEL_CS_BASE);
	uint32_t cr0 = dbg_read_sel(ctx->regs, SEL_CR0);
	uint32_t cr2 = dbg_read_sel(ctx->regs, SEL_CR2);
	uint32_t cr3 = dbg_read_sel(ctx->regs, SEL_CR3);
	uint32_t dr6 = dbg_read_sel(ctx->regs, SEL_DR6);
	uint32_t dr7 = dbg_read_sel(ctx->regs, SEL_DR7);
	uint32_t mode = dbg_read_sel(ctx->regs, SEL_MODE_EVENT);

	printf("EAX=%08x EBX=%08x ECX=%08x EDX=%08x\n", eax, ebx, ecx, edx);
	printf("ESI=%08x EDI=%08x EBP=%08x ESP=%08x\n", esi, edi, ebp, esp);
	printf("EIP=%08x EFLAGS=%08x [IOPL=%u %s%s%s%s%s%s%s%s%s%s%s%s]\n",
	       eip, efl, (efl >> 12) & 3U,
	       (efl & (1U << 18)) ? "AC " : "",
	       (efl & (1U << 17)) ? "VM " : "",
	       (efl & (1U << 16)) ? "RF " : "",
	       (efl & (1U << 14)) ? "NT " : "",
	       (efl & (1U << 11)) ? "OF " : "",
	       (efl & (1U << 10)) ? "DF " : "",
	       (efl & (1U << 9))  ? "IF " : "",
	       (efl & (1U << 8))  ? "TF " : "",
	       (efl & (1U << 7))  ? "SF " : "",
	       (efl & (1U << 6))  ? "ZF " : "",
	       (efl & (1U << 4))  ? "AF " : "",
	       (efl & (1U << 0))  ? "CF"  : "");
	printf("CS=%04x (base=%08x) DS=%04x ES=%04x SS=%04x FS=%04x GS=%04x\n",
	       (cs_es >> 16) & 0xffffU, cs_base,
	       (ds_ss >> 16) & 0xffffU, cs_es & 0xffffU, ds_ss & 0xffffU,
	       gs_fs & 0xffffU, (gs_fs >> 16) & 0xffffU);
	printf("CR0=%08x CR2=%08x CR3=%08x DR6=%08x DR7=%08x\n",
	       cr0, cr2, cr3, dr6, dr7);
	printf("MODE: CPL=%u PE=%u PG=%u S32=%u D=%u V86=%u HLT=%u FLT=%u UC_ACT=%u\n",
	       mode & 3U, (mode >> 2) & 1U, (mode >> 3) & 1U, (mode >> 4) & 1U,
	       (mode >> 5) & 1U, (mode >> 6) & 1U, (mode >> 7) & 1U,
	       (mode >> 8) & 1U, (mode >> 9) & 1U);
}

static void cmd_pipe(struct dbg_ctx *ctx)
{
	uint32_t mode = dbg_read_sel(ctx->regs, SEL_MODE_EVENT);
	uint32_t seq  = dbg_read_sel(ctx->regs, SEL_SEQ_FRONT);
	uint32_t ps   = dbg_read_sel(ctx->regs, SEL_PIPE_STALLS);
	uint32_t da   = dbg_read_sel(ctx->regs, SEL_DATA_ACCESS);
	uint32_t cp   = dbg_read_sel(ctx->regs, SEL_CACHE_PG);
	uint32_t x87  = dbg_read_sel(ctx->regs, SEL_X87_STATE);
	uint32_t bphy = dbg_read_sel(ctx->regs, SEL_BUS_PHYS);
	uint32_t soc  = dbg_read_sel(ctx->regs, SEL_SOC_PERIPH);
	uint32_t dlin = dbg_read_sel(ctx->regs, SEL_DEMAND_LIN);

	printf("Frontend & Sequencer:\n");
	printf("  uc_addr=0x%03x  D2_opcode=0x%02x  EX_opcode=0x%02x  k1q_avail=%u  k2q_avail=%u  pf_full=%u\n",
	       seq & 0xfffU, (seq >> 16) & 0xffU, (seq >> 24) & 0xffU,
	       (ps >> 26) & 0x3fU, (ps >> 20) & 0x3fU, (ps >> 19) & 1U);
	printf("  d2_push=%u d2_res=%u d2_rdy=%u vipt_ea_haz=%u throttle=%u rpt=%u uc_exec=%u\n",
	       (ps >> 18) & 1U, (ps >> 17) & 1U, (ps >> 16) & 1U,
	       (ps >> 15) & 1U, (ps >> 14) & 1U, (ps >> 13) & 1U, (ps >> 12) & 1U);
	printf("  lifecycle: i_issue=%u i_first=%u i_rni=%u i_rni_dly=%u\n",
	       (ps >> 11) & 1U, (ps >> 10) & 1U, (ps >> 9) & 1U, (ps >> 8) & 1U);
	printf("  stalls (stall=%u): mem=%u ucrd=%u wio=%u x87_dir=%u invlpg=%u fast_st=%u rmw_prb=%u\n",
	       ps & 1U, (ps >> 1) & 1U, (ps >> 2) & 1U, (ps >> 3) & 1U,
	       (ps >> 4) & 1U, (ps >> 5) & 1U, (ps >> 6) & 1U, (ps >> 7) & 1U);

	printf("Data Access & External Bus:\n");
	printf("  bus_phys=0x%08x  demand_lin=0x%08x  valid=%u ready=%u wr=%u io=%u inta=%u\n",
	       bphy, dlin, (da >> 1) & 1U, (da >> 2) & 1U, (da >> 3) & 1U,
	       (da >> 4) & 1U, da & 1U);
	printf("  paging_req=%u servicing=%u accepted=%u opt_wait=%u wr_wait=%u\n",
	       (da >> 5) & 1U, (da >> 6) & 1U, (da >> 7) & 1U,
	       (da >> 8) & 1U, (da >> 9) & 1U);
	printf("  vipt: ex=%u(probed=%u) replay=%u wb=%u rmw_fast=%u slow_busy=%u(wait=%u sub=%u)\n",
	       (da >> 10) & 1U, (da >> 11) & 1U, (da >> 12) & 1U, (da >> 13) & 1U,
	       (da >> 14) & 1U, (da >> 15) & 1U, (da >> 16) & 1U, (da >> 17) & 1U);
	printf("  ucrd_slow: wait=%u req=%u  fast_store: take=%u valid=%u  dcache_rdy: prb=%u wr=%u\n",
	       (da >> 18) & 1U, (da >> 19) & 1U, (da >> 20) & 1U, (da >> 21) & 1U,
	       (da >> 22) & 1U, (da >> 23) & 1U);

	printf("L1 Caches, Paging & x87:\n");
	printf("  dcache: req=%u wr=%u acc=%u done=%u rd_done=%u  icache: req=%u acc=%u done=%u\n",
	       (cp >> 16) & 1U, (cp >> 17) & 1U, (cp >> 18) & 1U,
	       (cp >> 19) & 1U, (cp >> 20) & 1U, (cp >> 21) & 1U,
	       (cp >> 22) & 1U, (cp >> 23) & 1U);
	printf("  paging: idle=%u pf=%u(data=%u ifetch=%u code=0x%x) pf_tog=%u/%u cache_off=%u fast_off=%u\n",
	       (cp >> 3) & 1U, (cp >> 11) & 1U, (cp >> 12) & 1U, (cp >> 13) & 1U,
	       (cp >> 8) & 0x7U, (cp >> 14) & 1U, (cp >> 15) & 1U,
	       (cp >> 1) & 1U, cp & 1U);
	printf("  x87: state=0x%08x (busy=%u ferr=%u)  irq: intr=%u nmi=%u last_exc=0x%02x(%s) last_ev=0x%02x\n",
	       x87, (mode >> 14) & 1U, (mode >> 15) & 1U,
	       (mode >> 12) & 1U, (mode >> 13) & 1U,
	       (mode >> 16) & 0xffU, exc_vec_name((mode >> 16) & 0xffU),
	       (mode >> 24) & 0xffU);

	printf("SoC Peripherals:\n");
	printf("  boot_state=%u boot_done=%u cpu_rst_n=%u bios=%u first=%u post=0x%02x\n",
	       (soc >> 20) & 0xfU, (soc >> 19) & 1U, (soc >> 18) & 1U,
	       (soc >> 17) & 1U, (soc >> 16) & 1U, (soc >> 24) & 0xffU);
	printf("  fdd_req=0x%x ide0_req=0x%x(wait=%u) ide1_req=0x%x(wait=%u) dma_valid=%u(wr=%u)\n",
	       (soc >> 14) & 0x3U, (soc >> 11) & 0x7U, (soc >> 7) & 1U,
	       (soc >> 8) & 0x7U, (soc >> 6) & 1U, (soc >> 5) & 1U, (soc >> 4) & 1U);
	printf("  mm_valid=%u mm_ready=%u ddram_busy=%u sdram_busy=%u\n",
	       (soc >> 3) & 1U, (soc >> 2) & 1U, (soc >> 1) & 1U, soc & 1U);
}

static void cmd_trace(struct dbg_ctx *ctx, int argc, char **argv)
{
	if (argc > 0) {
		if (!strcasecmp(argv[0], "clear")) {
			reg_write(ctx->regs, REG_DBG_CTRL, DBG_CMD_TRACE_CLEAR);
			printf("trace cleared\n");
			return;
		} else if (!strcasecmp(argv[0], "on")) {
			uint32_t cfg = reg_read(ctx->regs, REG_DBG_CTRL);
			reg_write(ctx->regs, REG_DBG_CTRL,
				  (cfg | DBG_CFG_TRACE_EN) | DBG_CFG_WRITE);
			printf("trace enabled\n");
			return;
		} else if (!strcasecmp(argv[0], "off")) {
			uint32_t cfg = reg_read(ctx->regs, REG_DBG_CTRL);
			reg_write(ctx->regs, REG_DBG_CTRL,
				  (cfg & ~DBG_CFG_TRACE_EN) | DBG_CFG_WRITE);
			printf("trace disabled\n");
			return;
		} else if (!strcasecmp(argv[0], "mode") && argc >= 2) {
			uint32_t cfg = reg_read(ctx->regs, REG_DBG_CTRL) | DBG_CFG_TRACE_EN;
			if (!strcasecmp(argv[1], "cyc") || !strcasecmp(argv[1], "cycle"))
				cfg |= DBG_CFG_TRACE_CYCLE;
			else if (!strcasecmp(argv[1], "iss") || !strcasecmp(argv[1], "issue") ||
				 !strcasecmp(argv[1], "ret"))
				cfg &= ~DBG_CFG_TRACE_CYCLE;
			else {
				fprintf(stderr, "unknown trace mode '%s' (expected iss or cyc)\n",
					argv[1]);
				return;
			}
			reg_write(ctx->regs, REG_DBG_CTRL, cfg | DBG_CFG_WRITE);
			printf("trace mode set to %s\n",
			       (cfg & DBG_CFG_TRACE_CYCLE) ? "cycle" : "issue");
			return;
		}
	}

	uint32_t want = 32U;
	if (argc > 0 && z486_dbg_parse_u32(argv[0], &want) != 0) {
		fprintf(stderr, "invalid trace count '%s'\n", argv[0]);
		return;
	}

	uint32_t st = reg_read(ctx->regs, REG_DBG_STATUS);
	unsigned depth = 1U << ((st >> 25) & 0x7fU);
	uint32_t idx_reg = reg_read(ctx->regs, REG_DBG_TRACE_IDX);
	unsigned wr_ptr = (idx_reg >> 16) & (depth - 1U);
	bool wrapped = (idx_reg >> 31) != 0;
	unsigned avail = wrapped ? depth : wr_ptr;

	if (want == 0 || want > avail)
		want = avail;
	printf("Trace buffer: %u/%u entries%s (showing last %u, oldest -> newest):\n",
	       avail, depth, wrapped ? " [wrapped]" : "", want);
	if (want == 0)
		return;

	unsigned start = (wr_ptr + depth - want) & (depth - 1U);
	for (unsigned i = 0; i < want; i++) {
		unsigned slot = (start + i) & (depth - 1U);
		reg_write(ctx->regs, REG_DBG_TRACE_IDX, slot);
		(void)reg_read(ctx->regs, REG_DBG_TRACE_IDX);
		uint32_t lo = reg_read(ctx->regs, REG_DBG_TRACE_LO);
		uint32_t hi = reg_read(ctx->regs, REG_DBG_TRACE_HI);
		uint32_t ex = reg_read(ctx->regs, REG_DBG_TRACE_EXTRA) & 0xffU;

		uint16_t cs = (uint16_t)(hi & 0xffffU);
		uint16_t uip_or_vec = (uint16_t)((hi >> 16) & 0x3fffU);
		bool ev = (hi & (1U << 30)) != 0;
		bool cyc = (hi & (1U << 31)) != 0;

		if (ev) {
			unsigned vec = uip_or_vec & 0xffU;
			bool is_exc = (uip_or_vec & (1U << 8)) != 0;
			if (is_exc)
				printf("  [%3u] +%3u  %04x:%08x  FAULT vec=0x%02x (%s)\n",
				       slot, ex, cs, lo, vec, exc_vec_name(vec));
			else
				printf("  [%3u] +%3u  %04x:%08x  INT/IRQ vec=0x%02x\n",
				       slot, ex, cs, lo, vec);
		} else {
			printf("  [%3u] +%3u  %04x:%08x  uIP=0x%03x%s\n",
			       slot, ex, cs, lo, uip_or_vec & 0xfffU,
			       cyc ? " [cyc]" : "");
		}
	}
}

static void cmd_mem(struct dbg_ctx *ctx, uint32_t phys, uint32_t len)
{
	if (len == 0)
		len = 64U;
	if (len > 65536U)
		len = 65536U;
	uint8_t *buf = malloc(len);
	if (!buf) {
		perror("malloc");
		return;
	}
	if (hw_read_phys_bytes(ctx, phys, buf, len) != 0) {
		fprintf(stderr, "phys 0x%08x..0x%08x out of SDRAM/LFB range (ram_size=0x%08x)\n",
			phys, phys + len - 1U, ctx->ram_size);
		free(buf);
		return;
	}
	hexdump(phys, buf, len);
	free(buf);
}

static void cmd_vmem(struct dbg_ctx *ctx, const char *cr3_spec,
		     uint32_t vaddr, uint32_t len)
{
	uint32_t cr3 = 0;
	uint32_t cr0 = dbg_read_sel(ctx->regs, SEL_CR0);
	bool pg = (cr0 & (1U << 31)) != 0;

	if (!strcasecmp(cr3_spec, "auto")) {
		if (!pg) {
			printf("CR0.PG=0 (paging disabled): linear 0x%08x == phys 0x%08x\n",
			       vaddr, vaddr);
			cmd_mem(ctx, vaddr, len);
			return;
		}
		cr3 = dbg_read_sel(ctx->regs, SEL_CR3);
	} else if (z486_dbg_parse_u32(cr3_spec, &cr3) != 0) {
		fprintf(stderr, "invalid CR3 '%s' (use hex address or 'auto')\n",
			cr3_spec);
		return;
	}

	if (len == 0)
		len = 64U;
	uint32_t cur_v = vaddr;
	uint32_t rem = len;
	while (rem > 0) {
		struct z486_ptw_result r;
		if (z486_dbg_walk_pt32_cb(hw_read_phys_u32, ctx, cr3, false,
					  cur_v, &r) != 0) {
			fprintf(stderr,
				"vaddr 0x%08x: page-table physical address out of SDRAM range (cr3=0x%08x)\n",
				cur_v, cr3);
			return;
		}
		if (!r.present) {
			if (!(r.pde & 1U))
				printf("vaddr 0x%08x: NOT PRESENT at PDE[0x%08x]=0x%08x\n",
				       cur_v, r.pde_phys, r.pde);
			else
				printf("vaddr 0x%08x: NOT PRESENT at PTE[0x%08x]=0x%08x (PDE=0x%08x)\n",
				       cur_v, r.pte_phys, r.pte, r.pde);
			return;
		}
		uint32_t chunk = (rem < r.page_rem) ? rem : r.page_rem;
		printf("vaddr 0x%08x -> phys 0x%08x [4K PDE@%08x=%08x PTE@%08x=%08x %c%c%c%c]\n",
		       cur_v, r.paddr, r.pde_phys, r.pde, r.pte_phys, r.pte,
		       (r.pte & 2U) ? 'W' : 'R',
		       (r.pte & 4U) ? 'U' : 'S',
		       (r.pte & 0x20U) ? 'A' : '-',
		       (r.pte & 0x40U) ? 'D' : '-');
		uint8_t *buf = malloc(chunk);
		if (!buf) {
			perror("malloc");
			return;
		}
		if (hw_read_phys_bytes(ctx, r.paddr, buf, chunk) != 0) {
			fprintf(stderr,
				"  translated phys 0x%08x outside SDRAM/LFB (ram_size=0x%08x)\n",
				r.paddr, ctx->ram_size);
			free(buf);
			return;
		}
		hexdump(cur_v, buf, chunk);
		free(buf);
		cur_v += chunk;
		rem -= chunk;
	}
}

static void usage(const char *prog)
{
	fprintf(stderr,
		"Usage: %s [--regs 0xFF200000] [--no-bridge-init] <command> [args...]\n"
		"\n"
		"Commands:\n"
		"  status                          Show halt/bus/PC/trigger/trace summary\n"
		"  halt                            Quiesce SDRAM/DDRAM and freeze clk_cpu\n"
		"  resume                          Resume clk_cpu\n"
		"  step [N]                        Step N clk_cpu cycles (default 1)\n"
		"  stepi [max_cycles]              Step 1 issued instruction (default limit 65536)\n"
		"  regs                            Dump GPRs, EIP, EFLAGS, segments, CR0..CR3, DR6..DR7\n"
		"  pipe                            Dump D1/D2, ucode, stalls, VIPT, L1/TLB, x87, SoC\n"
		"  trace [N | clear | on | off | mode iss|cyc]\n"
		"                                  Dump or control 512-entry M10K trace ring buffer\n"
		"  bp [<0|1> <cs:eip|*:eip|eip|off> [fetch]]\n"
		"                                  Show or set hardware PC breakpoint 0 or 1\n"
		"  watchdog <cycles|off> [ign_hlt] Arm issue-stall watchdog (supports k/m suffix)\n"
		"  exc <mask|pf,gp,df,triple|off>  Arm CPU exception/triple-fault halt trigger\n"
		"  mem <phys_addr> [len]           Hexdump guest physical SDRAM/LFB (default 64 bytes)\n"
		"  vmem <cr3|auto> <vaddr> [len]   Walk IA-32 page tables and hexdump virtual memory\n",
		prog);
}

int main(int argc, char **argv)
{
	uint64_t phys_override = 0;
	bool allow_bridge_init = true;
	int argi = 1;

	while (argi < argc && argv[argi][0] == '-') {
		if (!strcmp(argv[argi], "-h") || !strcmp(argv[argi], "--help")) {
			usage(argv[0]);
			return 0;
		} else if (!strcmp(argv[argi], "--regs") && argi + 1 < argc) {
			phys_override = strtoull(argv[++argi], NULL, 0);
			argi++;
		} else if (!strcmp(argv[argi], "--no-bridge-init")) {
			allow_bridge_init = false;
			argi++;
		} else {
			usage(argv[0]);
			return 2;
		}
	}
	if (argi >= argc) {
		usage(argv[0]);
		return 2;
	}

	const char *cmd = argv[argi++];
	struct dbg_ctx ctx;
	if (dbg_open(&ctx, phys_override, allow_bridge_init) != 0)
		return 1;

	int rc = 0;
	if (!strcmp(cmd, "status")) {
		cmd_status(&ctx);
	} else if (!strcmp(cmd, "halt")) {
		uint32_t st = 0;
		reg_write(ctx.regs, REG_DBG_CTRL, DBG_CMD_HALT);
		if (wait_for_halt(ctx.regs, 1000U, &st) != 0) {
			fprintf(stderr, "timed out waiting for halt (status=0x%08x, run=%u)\n",
				st, reg_read(ctx.regs, REG_CONTROL) & 1U);
			rc = 1;
		} else {
			uint32_t seq = dbg_read_sel(ctx.regs, SEL_SEQ_FRONT);
			printf("HALTED at %04x:%08x (reason=%s, uc_addr=0x%03x, cycles=%" PRIu32 ", issued=%" PRIu32 ")\n",
			       reg_read(ctx.regs, REG_CPU_CS) & 0xffffU,
			       reg_read(ctx.regs, REG_CPU_EIP),
			       halt_reason_name((st >> 4) & 0xfU),
			       seq & 0xfffU,
			       dbg_read_sel(ctx.regs, SEL_CYCLES),
			       dbg_read_sel(ctx.regs, SEL_ISSUED));
		}
	} else if (!strcmp(cmd, "resume") || !strcmp(cmd, "run") || !strcmp(cmd, "cont")) {
		reg_write(ctx.regs, REG_DBG_CTRL, DBG_CMD_RESUME);
		printf("RESUMED\n");
	} else if (!strcmp(cmd, "step")) {
		uint32_t n = 1U, st = 0;
		if (argi < argc && z486_dbg_parse_u32(argv[argi], &n) != 0) {
			fprintf(stderr, "invalid cycle count '%s'\n", argv[argi]);
			rc = 2;
			goto done;
		}
		if (!(reg_read(ctx.regs, REG_DBG_STATUS) & DBG_ST_HALTED)) {
			fprintf(stderr, "CPU must be halted before stepping (run 'z486-dbg halt')\n");
			rc = 1;
			goto done;
		}
		reg_write(ctx.regs, REG_DBG_STEP_CNT, n ? n : 1U);
		reg_write(ctx.regs, REG_DBG_CTRL, DBG_CMD_STEP_CYCLES);
		if (wait_for_halt(ctx.regs, 2000U, &st) != 0) {
			fprintf(stderr, "step timed out (status=0x%08x)\n", st);
			rc = 1;
		} else {
			uint32_t seq = dbg_read_sel(ctx.regs, SEL_SEQ_FRONT);
			printf("STEP(%u) -> %04x:%08x uc_addr=0x%03x cycles=%" PRIu32 " issued=%" PRIu32 "\n",
			       n ? n : 1U,
			       reg_read(ctx.regs, REG_CPU_CS) & 0xffffU,
			       reg_read(ctx.regs, REG_CPU_EIP),
			       seq & 0xfffU,
			       dbg_read_sel(ctx.regs, SEL_CYCLES),
			       dbg_read_sel(ctx.regs, SEL_ISSUED));
		}
	} else if (!strcmp(cmd, "stepi")) {
		uint32_t limit = 65536U, st = 0;
		if (argi < argc && z486_dbg_parse_count(argv[argi], &limit) != 0) {
			fprintf(stderr, "invalid max cycle limit '%s'\n", argv[argi]);
			rc = 2;
			goto done;
		}
		if (!(reg_read(ctx.regs, REG_DBG_STATUS) & DBG_ST_HALTED)) {
			fprintf(stderr, "CPU must be halted before stepi (run 'z486-dbg halt')\n");
			rc = 1;
			goto done;
		}
		reg_write(ctx.regs, REG_DBG_STEP_CNT, limit);
		reg_write(ctx.regs, REG_DBG_CTRL, DBG_CMD_STEP_INST);
		if (wait_for_halt(ctx.regs, 2000U, &st) != 0) {
			fprintf(stderr, "stepi timed out (status=0x%08x)\n", st);
			rc = 1;
		} else {
			unsigned reason = (st >> 4) & 0xfU;
			uint32_t seq = dbg_read_sel(ctx.regs, SEL_SEQ_FRONT);
			printf("STEPI (%s) -> %04x:%08x uc_addr=0x%03x cycles=%" PRIu32 " issued=%" PRIu32 "\n",
			       halt_reason_name(reason),
			       reg_read(ctx.regs, REG_CPU_CS) & 0xffffU,
			       reg_read(ctx.regs, REG_CPU_EIP),
			       seq & 0xfffU,
			       dbg_read_sel(ctx.regs, SEL_CYCLES),
			       dbg_read_sel(ctx.regs, SEL_ISSUED));
		}
	} else if (!strcmp(cmd, "regs")) {
		cmd_regs(&ctx);
	} else if (!strcmp(cmd, "pipe")) {
		cmd_pipe(&ctx);
	} else if (!strcmp(cmd, "trace")) {
		cmd_trace(&ctx, argc - argi, argv + argi);
	} else if (!strcmp(cmd, "bp")) {
		if (argi >= argc) {
			print_bp_line(0, reg_read(ctx.regs, REG_DBG_BP0_EIP),
				      reg_read(ctx.regs, REG_DBG_BP0_CTRL));
			print_bp_line(1, reg_read(ctx.regs, REG_DBG_BP1_EIP),
				      reg_read(ctx.regs, REG_DBG_BP1_CTRL));
		} else if (argi + 1 >= argc) {
			fprintf(stderr, "Usage: z486-dbg bp <0|1> <cs:eip|*:eip|eip|off> [fetch]\n");
			rc = 2;
		} else {
			uint32_t idx = 0;
			bool on_fetch = (argi + 2 < argc && !strcasecmp(argv[argi + 2], "fetch"));
			struct z486_bp_spec bp;
			if (z486_dbg_parse_u32(argv[argi], &idx) != 0 || idx > 1U) {
				fprintf(stderr, "breakpoint index must be 0 or 1\n");
				rc = 2;
				goto done;
			}
			if (z486_dbg_parse_bp(argv[argi + 1], on_fetch, &bp) != 0) {
				fprintf(stderr, "invalid breakpoint '%s'\n", argv[argi + 1]);
				rc = 2;
				goto done;
			}
			uint32_t ctrl = (uint32_t)bp.cs |
					(bp.enable ? (1U << 16) : 0U) |
					(bp.cs_wild ? (1U << 17) : 0U) |
					(bp.on_fetch ? (1U << 18) : 0U);
			reg_write(ctx.regs, idx ? REG_DBG_BP1_EIP : REG_DBG_BP0_EIP, bp.eip);
			reg_write(ctx.regs, idx ? REG_DBG_BP1_CTRL : REG_DBG_BP0_CTRL, ctrl);
			print_bp_line((int)idx, bp.eip, ctrl);
		}
	} else if (!strcmp(cmd, "watchdog")) {
		if (argi >= argc) {
			fprintf(stderr, "Usage: z486-dbg watchdog <cycles|off> [ign_hlt]\n");
			rc = 2;
		} else {
			uint32_t lim = 0;
			if (z486_dbg_parse_count(argv[argi], &lim) != 0) {
				fprintf(stderr, "invalid watchdog limit '%s'\n", argv[argi]);
				rc = 2;
				goto done;
			}
			reg_write(ctx.regs, REG_DBG_WATCHDOG, lim);
			if (argi + 1 < argc) {
				uint32_t cfg = reg_read(ctx.regs, REG_DBG_CTRL);
				if (!strcasecmp(argv[argi + 1], "ign_hlt"))
					cfg |= DBG_CFG_WD_IGN_HLT;
				else
					cfg &= ~DBG_CFG_WD_IGN_HLT;
				reg_write(ctx.regs, REG_DBG_CTRL, cfg | DBG_CFG_WRITE);
			}
			printf("watchdog %s (limit=%" PRIu32 " cycles)\n",
			       lim ? "armed" : "disabled", lim);
		}
	} else if (!strcmp(cmd, "exc")) {
		if (argi >= argc) {
			fprintf(stderr, "Usage: z486-dbg exc <mask|pf,gp,df,triple|off>\n");
			rc = 2;
		} else {
			uint32_t mask = 0;
			bool triple = false;
			if (z486_dbg_parse_exc_spec(argv[argi], &mask, &triple) != 0) {
				fprintf(stderr, "invalid exception spec '%s'\n", argv[argi]);
				rc = 2;
				goto done;
			}
			uint32_t cfg = reg_read(ctx.regs, REG_DBG_CTRL);
			if (mask)
				cfg |= DBG_CFG_HALT_FAULT;
			else
				cfg &= ~DBG_CFG_HALT_FAULT;
			if (triple)
				cfg |= DBG_CFG_HALT_TRIPLE;
			else
				cfg &= ~DBG_CFG_HALT_TRIPLE;
			reg_write(ctx.regs, REG_DBG_EXC_MASK, mask);
			reg_write(ctx.regs, REG_DBG_CTRL, cfg | DBG_CFG_WRITE);
			printf("exception trigger: mask=0x%08x (%s), triple_fault=%s\n",
			       mask, mask ? "on" : "off", triple ? "on" : "off");
		}
	} else if (!strcmp(cmd, "mem")) {
		uint32_t phys = 0, len = 64U;
		if (argi >= argc || z486_dbg_parse_u32(argv[argi], &phys) != 0) {
			fprintf(stderr, "Usage: z486-dbg mem <phys_addr> [len]\n");
			rc = 2;
			goto done;
		}
		if (argi + 1 < argc && z486_dbg_parse_u32(argv[argi + 1], &len) != 0) {
			fprintf(stderr, "invalid length '%s'\n", argv[argi + 1]);
			rc = 2;
			goto done;
		}
		cmd_mem(&ctx, phys, len);
	} else if (!strcmp(cmd, "vmem")) {
		uint32_t vaddr = 0, len = 64U;
		if (argi + 1 >= argc || z486_dbg_parse_u32(argv[argi + 1], &vaddr) != 0) {
			fprintf(stderr, "Usage: z486-dbg vmem <cr3|auto> <vaddr> [len]\n");
			rc = 2;
			goto done;
		}
		if (argi + 2 < argc && z486_dbg_parse_u32(argv[argi + 2], &len) != 0) {
			fprintf(stderr, "invalid length '%s'\n", argv[argi + 2]);
			rc = 2;
			goto done;
		}
		cmd_vmem(&ctx, argv[argi], vaddr, len);
	} else {
		fprintf(stderr, "unknown command '%s'\n", cmd);
		usage(argv[0]);
		rc = 2;
	}

done:
	dbg_close(&ctx);
	return rc;
}

#endif /* Z486_DBG_NO_MAIN */
