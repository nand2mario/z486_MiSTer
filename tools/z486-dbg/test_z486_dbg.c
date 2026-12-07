// SPDX-License-Identifier: MIT
#define Z486_DBG_NO_MAIN
#include "z486-dbg.c"

#include <assert.h>

static void write_le32(uint8_t *p, uint32_t v)
{
	p[0] = (uint8_t)(v & 0xffU);
	p[1] = (uint8_t)((v >> 8) & 0xffU);
	p[2] = (uint8_t)((v >> 16) & 0xffU);
	p[3] = (uint8_t)((v >> 24) & 0xffU);
}

int main(void)
{
	/* Breakpoint parser checks */
	struct z486_bp_spec bp;
	assert(z486_dbg_parse_bp("f000:fff0", false, &bp) == 0);
	assert(bp.enable && !bp.cs_wild && !bp.on_fetch && bp.cs == 0xf000 && bp.eip == 0xfff0);

	assert(z486_dbg_parse_bp("*:0010abcd", true, &bp) == 0);
	assert(bp.enable && bp.cs_wild && bp.on_fetch && bp.eip == 0x0010abcd);

	assert(z486_dbg_parse_bp("c0100000", false, &bp) == 0);
	assert(bp.enable && bp.cs_wild && !bp.on_fetch && bp.eip == 0xc0100000);

	assert(z486_dbg_parse_bp("off", false, &bp) == 0);
	assert(!bp.enable);

	assert(z486_dbg_parse_bp("10000:0", false, &bp) != 0);
	assert(z486_dbg_parse_bp(":1234", false, &bp) != 0);

	/* Watchdog / count parser checks */
	uint32_t cnt = 0;
	assert(z486_dbg_parse_count("off", &cnt) == 0 && cnt == 0);
	assert(z486_dbg_parse_count("500k", &cnt) == 0 && cnt == 500000U);
	assert(z486_dbg_parse_count("85m", &cnt) == 0 && cnt == 85000000U);
	assert(z486_dbg_parse_count("0x1000", &cnt) == 0 && cnt == 4096U);
	assert(z486_dbg_parse_count("bad", &cnt) != 0);

	/* Exception spec parser checks */
	uint32_t mask = 0;
	bool triple = false;
	assert(z486_dbg_parse_exc_spec("pf,gp,#df,triple", &mask, &triple) == 0);
	assert(mask == ((1U << 14) | (1U << 13) | (1U << 8)) && triple);
	assert(z486_dbg_parse_exc_spec("0x4040", &mask, &triple) == 0);
	assert(mask == 0x4040U && !triple);
	assert(z486_dbg_parse_exc_spec("off", &mask, &triple) == 0);
	assert(mask == 0 && !triple);
	assert(z486_dbg_parse_exc_spec("bogus", &mask, &triple) != 0);

	/* 32-bit IA-32 page-table walker checks (4 KiB + 4 MiB PSE + OOB) */
	size_t ram_sz = 16U * 1024U * 1024U;
	uint8_t *ram = calloc(1, ram_sz);
	assert(ram != NULL);

	uint32_t cr3 = 0x00100000U;
	uint32_t pt0 = 0x00101000U;
	write_le32(ram + cr3 + 768U * 4U, pt0 | 0x07U);
	write_le32(ram + pt0 + 1U * 4U, 0x00205000U | 0x67U);
	write_le32(ram + cr3 + 513U * 4U, 0x00400000U | 0xe3U);

	struct z486_ptw_result r;
	assert(z486_dbg_walk_pt32(ram, ram_sz, cr3, false, 0xc0001234U, &r) == 0);
	assert(r.present && !r.large_4m && r.paddr == 0x00205234U && r.page_rem == 0xdccU);

	assert(z486_dbg_walk_pt32(ram, ram_sz, cr3, true, 0x80567890U, &r) == 0);
	assert(r.present && r.large_4m && r.paddr == 0x00567890U &&
	       r.page_rem == (0x00400000U - 0x00167890U));

	assert(z486_dbg_walk_pt32(ram, ram_sz, cr3, false, 0x00004000U, &r) == 0);
	assert(!r.present);

	assert(z486_dbg_walk_pt32(ram, ram_sz, 0x04000000U, false, 0x00001000U, &r) != 0);

	/* Cyclone V FPGA manager & sysfs readiness checks */
	assert(Z486_FPGAMGR_GPI_OFF == 0x14U);
	assert(z486_dbg_fpgamgr_ready(0x00000004U, 0x00000000U));
	assert(!z486_dbg_fpgamgr_ready(0x00000002U, 0x00000000U));
	assert(!z486_dbg_fpgamgr_ready(0x00000004U, 0x80000000U));

	{
		char tmpl[] = "/tmp/z486_dbg_fpga_XXXXXX";
		int fd = mkstemp(tmpl);
		assert(fd >= 0);
		assert(write(fd, "user mode\n", 10) == 10);
		close(fd);
		assert(z486_dbg_fpga_operating(tmpl));

		FILE *f = fopen(tmpl, "w");
		assert(f != NULL);
		fputs("operating\n", f);
		fclose(f);
		assert(z486_dbg_fpga_operating(tmpl));

		f = fopen(tmpl, "w");
		assert(f != NULL);
		fputs("reset phase\n", f);
		fclose(f);
		assert(!z486_dbg_fpga_operating(tmpl));
		unlink(tmpl);
		assert(!z486_dbg_fpga_operating(tmpl));
	}

	free(ram);
	printf("PASS test_z486_dbg\n");
	return 0;
}
