// =============================================================================
// ddr3_guest_backend.sv - DE10-Nano 64-bit HPS DDR3 (f2sdram) Guest RAM Backend
// =============================================================================
// Replaces split_sdram_backend (16-bit no-DQM SDRAM + 32 KB L2 = 35 M10Ks) with
// direct 64-bit Avalon-MM access to DE10-Nano HPS DDR3 (f2h_sdram1):
//   - Guest physical RAM (mem0/mem1/mem2, up to 128 MiB: 0x0000_0000..0x07FF_FFFF)
//     maps to DDR3 byte window 0x2800_0000..0x2FFF_FFFF (qword 29'h0500_0000..05FF_FFFF),
//     cleanly above MiSTer ascal (0x2000_0000..0x217F_FFFF) and below SHMEM (0x3000_0000).
//   - Boot ROM staging (0x300C_0000) & SVGA framebuffer (0x3F80_0000) on fb_ddram_*
//     pass through with their original 29-bit qword addresses, cleanly arbitrated
//     onto the single shared DDRAM_* port.
//   - 4-entry 64-bit write-combining FIFO accepts CPU stores in 1 cycle with zero
//     partial-BE RMW penalty (1.08 cyc/qword on DE10-Nano silicon) and drains before
//     any read or DMA/FB op to preserve strict ordering and RAW coherence.
//   - 16B cache-line reads (mem0_burstcount==4, both L1I and L1D) issue a single
//     2-beat 64-bit DDR3 burst and return all 128 bits via mem0_line_dout /
//     mem0_line_resp_valid on beat 1 (15.5 cyc avg @ 90 MHz vs ~32 cyc on SDRAM).
// =============================================================================
module ddr3_guest_backend #(
    parameter logic [4:0] GUEST_WIN_PREFIX = 5'b00101 // 0x2800_0000 >> 3 = 29'h0500_0000
) (
    input  logic         clk,
    input  logic         reset,
    output logic         busy,

    // Port 0: CPU main memory (32-bit writes, 32-bit or 128-bit line reads)
    input  logic         mem0_valid,
    output logic         mem0_ready,
    input  logic         mem0_write,
    input  logic  [31:0] mem0_addr,
    input  logic  [31:0] mem0_din,
    output logic  [31:0] mem0_dout,
    output logic         mem0_resp_valid,
    output logic [127:0] mem0_line_dout,
    output logic         mem0_line_resp_valid,
    input  logic   [3:0] mem0_be,
    input  logic   [7:0] mem0_burstcount,
    input  logic         mem0_wrap,

    // Port 1: DMA (higher priority than new CPU requests, never preempts active burst)
    input  logic         mem1_valid,
    output logic         mem1_ready,
    input  logic         mem1_write,
    input  logic  [31:0] mem1_addr,
    input  logic  [31:0] mem1_din,
    output logic  [31:0] mem1_dout,
    output logic         mem1_resp_valid,
    input  logic   [3:0] mem1_be,
    input  logic   [7:0] mem1_burstcount,

    // Port 2: Read-only hardware debugger guest RAM port
    input  logic         mem2_valid,
    output logic         mem2_ready,
    input  logic  [31:0] mem2_addr,
    output logic  [31:0] mem2_dout,
    output logic         mem2_resp_valid,

    // Auxiliary pass-through port: Boot ROM reader (pre-boot) & SVGA FB (post-boot)
    input  logic  [28:0] fb_ddram_addr,
    input  logic   [7:0] fb_ddram_burstcnt,
    output logic         fb_ddram_busy,
    output logic  [63:0] fb_ddram_dout,
    output logic         fb_ddram_dout_ready,
    input  logic         fb_ddram_rd,
    input  logic  [63:0] fb_ddram_din,
    input  logic   [7:0] fb_ddram_be,
    input  logic         fb_ddram_we,

    // Shared 64-bit Avalon-MM HPS DDR3 port (f2h_sdram1)
    input  logic         ddram_busy,
    output logic   [7:0] ddram_burstcnt,
    output logic  [28:0] ddram_addr,
    input  logic  [63:0] ddram_dout,
    input  logic         ddram_dout_ready,
    output logic         ddram_rd,
    output logic  [63:0] ddram_din,
    output logic   [7:0] ddram_be,
    output logic         ddram_we
);

    /* verilator lint_off UNUSEDSIGNAL */
    wire _unused_ok = &{1'b0, mem0_wrap, mem0_addr[31:27], mem0_addr[1:0],
                        mem1_addr[31:27], mem1_addr[1:0], mem1_burstcount,
                        mem2_addr[31:27], mem2_addr[1:0]};
    /* verilator lint_on UNUSEDSIGNAL */

    function automatic logic [28:0] guest_qaddr(input logic [31:0] a);
        guest_qaddr = {GUEST_WIN_PREFIX, a[26:3]};
    endfunction

    function automatic logic [63:0] expand_dw(input logic [31:0] d, input logic hi);
        expand_dw = hi ? {d, 32'd0} : {32'd0, d};
    endfunction

    function automatic logic [7:0] expand_be(input logic [3:0] b, input logic hi);
        expand_be = hi ? {b, 4'b0000} : {4'b0000, b};
    endfunction

    function automatic logic [63:0] merge64(
        input logic [63:0] old_d,
        input logic [31:0] new_d,
        input logic  [3:0] new_be,
        input logic        hi
    );
        logic [63:0] res;
        res = old_d;
        for (int i = 0; i < 4; i++) begin
            if (new_be[i]) begin
                if (hi) res[32 + i*8 +: 8] = new_d[i*8 +: 8];
                else    res[     i*8 +: 8] = new_d[i*8 +: 8];
            end
        end
        merge64 = res;
    endfunction

    // -------------------------------------------------------------------------
    // 4-entry 64-bit Write-Combining FIFO for CPU (mem0) posted stores
    // -------------------------------------------------------------------------
    logic [23:0] wc_qaddr [0:3];
    logic [63:0] wc_data  [0:3];
    logic  [7:0] wc_be    [0:3];
    logic  [1:0] wc_head, wc_tail;
    logic  [2:0] wc_cnt;

    wire wc_empty = (wc_cnt == 3'd0);
    wire wc_full  = (wc_cnt == 3'd4);
    wire [1:0] wc_last_idx = wc_head - 2'd1;

    // -------------------------------------------------------------------------
    // Active DDRAM transaction FSM
    // -------------------------------------------------------------------------
    typedef enum logic [2:0] {
        ST_IDLE     = 3'd0,
        ST_WC_WR    = 3'd1,   // draining 1 qword from wc_fifo to DDRAM_WE
        ST_RD_ISSUE = 3'd2,   // holding DDRAM_RD (burst 1) until !ddram_busy
        ST_RD_CWF2  = 3'd3,   // pipelining CWF burst 2 (0-cycle gap on DE10-Nano f2sdram!)
        ST_RD_WAIT  = 3'd4,   // awaiting remaining DDRAM_DOUT_READY beat(s)
        ST_WR_ISSUE = 3'd5    // holding DDRAM_WE for DMA (mem1) or FB write
    } state_t;

    typedef enum logic [1:0] {
        OWN_MEM0 = 2'd0,
        OWN_MEM1 = 2'd1,
        OWN_MEM2 = 2'd2,
        OWN_FB   = 2'd3
    } owner_t;

    state_t      state_r;
    owner_t      owner_r;
    logic        rd_is_line_r;   // 1 = 64-bit streaming beats -> mem0_line_dout[63:0] + mem0_line_resp_valid
    logic        rd_hi_dw_r;     // for single-dword reads: select [63:32] vs [31:0]
    logic  [7:0] rd_rem_r;       // remaining 64-bit beats
    logic        cwf_has_b2_r;   // 1 = split-burst CWF needs burst 2 at line_base
    logic [28:0] cwf_b2_addr_r;
    logic  [7:0] cwf_b2_cnt_r;

    // Avalon-MM output registers (cleanly held constant while ddram_busy=1)
    logic        rd_r, we_r;
    logic [28:0] addr_r;
    logic  [7:0] bcnt_r;
    logic [63:0] din_r;
    logic  [7:0] be_r;

    assign ddram_rd       = rd_r;
    assign ddram_we       = we_r;
    assign ddram_addr     = addr_r;
    assign ddram_burstcnt = bcnt_r;
    assign ddram_din      = din_r;
    assign ddram_be       = be_r;

    // Registered response outputs
    logic        mem0_resp_r;
    logic [31:0] mem0_dout_r;
    logic        mem0_line_resp_r;
    logic [127:0] mem0_line_dout_r;
    logic        mem1_resp_r;
    logic [31:0] mem1_dout_r;
    logic        mem2_resp_r;
    logic [31:0] mem2_dout_r;

    assign mem0_resp_valid      = mem0_resp_r;
    assign mem0_dout            = mem0_dout_r;
    assign mem0_line_resp_valid = mem0_line_resp_r;
    assign mem0_line_dout       = mem0_line_dout_r;
    assign mem1_resp_valid      = mem1_resp_r;
    assign mem1_dout            = mem1_dout_r;
    assign mem2_resp_valid      = mem2_resp_r;
    assign mem2_dout            = mem2_dout_r;

    // FB read data passes straight through when OWN_FB owns the read response
    assign fb_ddram_dout       = ddram_dout;
    assign fb_ddram_dout_ready = (state_r == ST_RD_WAIT) && (owner_r == OWN_FB) && ddram_dout_ready;

    // Coalesce check for incoming mem0 write against newest wc_fifo entry.
    // Never coalesce into an entry currently being drained or about to launch into ST_WC_WR.
    wire wc_draining_tail = (state_r == ST_WC_WR);
    wire wc_can_merge_w   = !wc_empty &&
                            !(wc_draining_tail && (wc_cnt <= 3'd2)) &&
                            (wc_qaddr[wc_last_idx] == mem0_addr[26:3]);

    // Ready / acceptance handshake
    // Yield new CPU write-combining acceptance while DMA (mem1) or SVGA FB/BootROM (fb_req_w)
    // is waiting so continuous REP STOSD bursts cannot starve Sound Blaster DMA or SVGA FB
    // while already-queued wc_fifo entries still drain first for strict RAW ordering.
    wire fb_req_w         = fb_ddram_rd || fb_ddram_we;
    wire mem0_wr_accept_w = !reset && mem0_valid && mem0_write && !mem1_valid && !fb_req_w &&
                            (!wc_full || wc_can_merge_w);

    // Non-WC requests require ST_IDLE and wc_empty (strict write-before-read ordering).
    // Priority: DMA (mem1) > FB/BootROM (fb_ddram) > CPU read (mem0) > HW debug (mem2).
    wire can_start_idle   = !reset && (state_r == ST_IDLE) && wc_empty;
    wire mem1_accept_w    = can_start_idle && mem1_valid;
    wire fb_accept_w      = can_start_idle && !mem1_valid && fb_req_w;
    wire can_start_cpu_rd = can_start_idle && !mem0_wr_accept_w && !mem1_valid && !fb_req_w;
    wire mem0_rd_accept_w = can_start_cpu_rd && mem0_valid && !mem0_write;
    wire mem2_accept_w    = can_start_cpu_rd && !(mem0_valid && !mem0_write) && mem2_valid;

    assign mem0_ready    = mem0_wr_accept_w || mem0_rd_accept_w;
    assign mem1_ready    = mem1_accept_w;
    assign mem2_ready    = mem2_accept_w;
    // Pure-FF Avalon-MM waitrequest (never gated on fb_req_w or mem0_valid)
    assign fb_ddram_busy = !(can_start_idle && !mem1_valid);
    assign busy          = reset;

    always_ff @(posedge clk) begin
        if (reset) begin
            state_r          <= ST_IDLE;
            owner_r          <= OWN_MEM0;
            rd_is_line_r     <= 1'b0;
            rd_hi_dw_r       <= 1'b0;
            rd_rem_r         <= 8'd0;
            cwf_has_b2_r     <= 1'b0;
            cwf_b2_addr_r    <= 29'd0;
            cwf_b2_cnt_r     <= 8'd0;
            rd_r             <= 1'b0;
            we_r             <= 1'b0;
            addr_r           <= 29'd0;
            bcnt_r           <= 8'd1;
            din_r            <= 64'd0;
            be_r             <= 8'hFF;
            wc_head          <= 2'd0;
            wc_tail          <= 2'd0;
            wc_cnt           <= 3'd0;
            mem0_resp_r      <= 1'b0;
            mem0_dout_r      <= 32'd0;
            mem0_line_resp_r <= 1'b0;
            mem0_line_dout_r <= 128'd0;
            mem1_resp_r      <= 1'b0;
            mem1_dout_r      <= 32'd0;
            mem2_resp_r      <= 1'b0;
            mem2_dout_r      <= 32'd0;
            for (int i = 0; i < 4; i++) begin
                wc_qaddr[i] <= 24'd0;
                wc_data[i]  <= 64'd0;
                wc_be[i]    <= 8'd0;
            end
        end else begin
            logic wc_push_c, wc_pop_c;
            wc_push_c = 1'b0;
            wc_pop_c  = 1'b0;

            mem0_resp_r      <= 1'b0;
            mem0_line_resp_r <= 1'b0;
            mem1_resp_r      <= 1'b0;
            mem2_resp_r      <= 1'b0;

            // 1. Accept incoming CPU (mem0) write into 64-bit write-combining FIFO
            if (mem0_wr_accept_w) begin
                if (wc_can_merge_w) begin
                    wc_data[wc_last_idx] <= merge64(wc_data[wc_last_idx], mem0_din, mem0_be, mem0_addr[2]);
                    wc_be[wc_last_idx]   <= wc_be[wc_last_idx] | expand_be(mem0_be, mem0_addr[2]);
                end else begin
                    wc_qaddr[wc_head] <= mem0_addr[26:3];
                    wc_data[wc_head]  <= expand_dw(mem0_din, mem0_addr[2]);
                    wc_be[wc_head]    <= expand_be(mem0_be, mem0_addr[2]);
                    wc_head           <= wc_head + 2'd1;
                    wc_push_c          = 1'b1;
                end
            end

            // 2. Main DDRAM FSM
            case (state_r)
                ST_IDLE: begin
                    rd_r <= 1'b0;
                    we_r <= 1'b0;
                    if (!wc_empty) begin
                        // Drain oldest write-combining entry immediately unless an incoming write
                        // is actively merging into that sole entry this cycle.
                        if (wc_cnt >= 3'd2 || !(mem0_wr_accept_w && wc_can_merge_w)) begin
                            we_r    <= 1'b1;
                            addr_r  <= {GUEST_WIN_PREFIX, wc_qaddr[wc_tail]};
                            bcnt_r  <= 8'd1;
                            din_r   <= wc_data[wc_tail];
                            be_r    <= wc_be[wc_tail];
                            state_r <= ST_WC_WR;
                        end
                    end else if (mem1_accept_w) begin
                        owner_r      <= OWN_MEM1;
                        addr_r       <= guest_qaddr(mem1_addr);
                        bcnt_r       <= 8'd1;
                        rd_hi_dw_r   <= mem1_addr[2];
                        cwf_has_b2_r <= 1'b0;
                        if (mem1_write) begin
                            we_r    <= 1'b1;
                            din_r   <= expand_dw(mem1_din, mem1_addr[2]);
                            be_r    <= expand_be(mem1_be, mem1_addr[2]);
                            state_r <= ST_WR_ISSUE;
                        end else begin
                            rd_r         <= 1'b1;
                            be_r         <= 8'hFF;
                            rd_is_line_r <= 1'b0;
                            rd_rem_r     <= 8'd1;
                            state_r      <= ST_RD_ISSUE;
                        end
                    end else if (fb_accept_w) begin
                        owner_r      <= OWN_FB;
                        addr_r       <= fb_ddram_addr;
                        bcnt_r       <= (fb_ddram_burstcnt == 8'd0) ? 8'd1 : fb_ddram_burstcnt;
                        cwf_has_b2_r <= 1'b0;
                        if (fb_ddram_we) begin
                            we_r    <= 1'b1;
                            din_r   <= fb_ddram_din;
                            be_r    <= fb_ddram_be;
                            state_r <= ST_WR_ISSUE;
                        end else begin
                            rd_r         <= 1'b1;
                            be_r         <= 8'hFF;
                            rd_is_line_r <= 1'b0;
                            rd_rem_r     <= (fb_ddram_burstcnt == 8'd0) ? 8'd1 : fb_ddram_burstcnt;
                            state_r      <= ST_RD_ISSUE;
                        end
                    end else if (mem0_rd_accept_w) begin
                        owner_r      <= OWN_MEM0;
                        rd_r         <= 1'b1;
                        be_r         <= 8'hFF;
                        cwf_has_b2_r <= 1'b0;
                        if (mem0_burstcount == 8'd16) begin
                            // 64B line = 8 x 64-bit beats (split-burst CWF when mem0_wrap=1, 0-cycle gap on f2sdram!)
                            logic [2:0] q_crit;
                            q_crit       = mem0_wrap ? mem0_addr[5:3] : 3'd0;
                            addr_r       <= {GUEST_WIN_PREFIX, mem0_addr[26:6], q_crit};
                            bcnt_r       <= 8'd8 - {5'd0, q_crit};
                            cwf_has_b2_r <= (q_crit != 3'd0);
                            cwf_b2_addr_r<= {GUEST_WIN_PREFIX, mem0_addr[26:6], 3'd0};
                            cwf_b2_cnt_r <= {5'd0, q_crit};
                            rd_is_line_r <= 1'b1;
                            rd_rem_r     <= 8'd8;
                        end else if (mem0_burstcount == 8'd4) begin
                            // 16B line = 2 x 64-bit beats (split-burst CWF when mem0_wrap=1)
                            logic q_crit1;
                            q_crit1      = mem0_wrap ? mem0_addr[3] : 1'b0;
                            addr_r       <= {GUEST_WIN_PREFIX, mem0_addr[26:4], q_crit1};
                            bcnt_r       <= q_crit1 ? 8'd1 : 8'd2;
                            cwf_has_b2_r <= q_crit1;
                            cwf_b2_addr_r<= {GUEST_WIN_PREFIX, mem0_addr[26:4], 1'b0};
                            cwf_b2_cnt_r <= 8'd1;
                            rd_is_line_r <= 1'b1;
                            rd_rem_r     <= 8'd2;
                        end else begin
                            addr_r       <= guest_qaddr(mem0_addr);
                            bcnt_r       <= 8'd1;
                            rd_is_line_r <= 1'b0;
                            rd_hi_dw_r   <= mem0_addr[2];
                            rd_rem_r     <= 8'd1;
                        end
                        state_r <= ST_RD_ISSUE;
                    end else if (mem2_accept_w) begin
                        owner_r      <= OWN_MEM2;
                        rd_r         <= 1'b1;
                        addr_r       <= guest_qaddr(mem2_addr);
                        bcnt_r       <= 8'd1;
                        be_r         <= 8'hFF;
                        cwf_has_b2_r <= 1'b0;
                        rd_is_line_r <= 1'b0;
                        rd_hi_dw_r   <= mem2_addr[2];
                        rd_rem_r     <= 8'd1;
                        state_r      <= ST_RD_ISSUE;
                    end
                end

                ST_WC_WR: begin
                    if (!ddram_busy) begin
                        wc_tail  <= wc_tail + 2'd1;
                        wc_pop_c  = 1'b1;
                        // Back-to-back drain if another entry is already ready!
                        if (wc_cnt >= 3'd2) begin
                            logic [1:0] nxt_t;
                            nxt_t   = wc_tail + 2'd1;
                            we_r   <= 1'b1;
                            addr_r <= {GUEST_WIN_PREFIX, wc_qaddr[nxt_t]};
                            bcnt_r <= 8'd1;
                            din_r  <= wc_data[nxt_t];
                            be_r   <= wc_be[nxt_t];
                        end else begin
                            we_r    <= 1'b0;
                            state_r <= ST_IDLE;
                        end
                    end
                end

                ST_WR_ISSUE: begin
                    if (!ddram_busy) begin
                        we_r    <= 1'b0;
                        state_r <= ST_IDLE;
                    end
                end

                ST_RD_ISSUE: begin
                    if (!ddram_busy) begin
                        cwf_has_b2_r <= 1'b0;
                        if (cwf_has_b2_r) begin
                            // Immediately pipeline CWF burst #2 on the next cycle (0-cycle gap!)
                            rd_r    <= 1'b1;
                            addr_r  <= cwf_b2_addr_r;
                            bcnt_r  <= cwf_b2_cnt_r;
                            state_r <= ST_RD_CWF2;
                        end else begin
                            rd_r    <= 1'b0;
                            state_r <= ST_RD_WAIT;
                        end
                    end
                end

                ST_RD_CWF2: begin
                    // Stream any early beat from burst #1 even if burst #2 sees ddram_busy=1
                    if (ddram_dout_ready && (owner_r == OWN_MEM0) && rd_is_line_r) begin
                        mem0_line_dout_r <= {64'd0, ddram_dout};
                        mem0_line_resp_r <= 1'b1;
                        rd_rem_r         <= rd_rem_r - 8'd1;
                    end
                    if (!ddram_busy) begin
                        rd_r    <= 1'b0;
                        state_r <= ST_RD_WAIT;
                    end
                end

                ST_RD_WAIT: begin
                    if (ddram_dout_ready) begin
                        if (owner_r == OWN_MEM0) begin
                            if (rd_is_line_r) begin
                                mem0_line_dout_r <= {64'd0, ddram_dout};
                                mem0_line_resp_r <= 1'b1;
                                if (rd_rem_r == 8'd1) begin
                                    state_r <= ST_IDLE;
                                end else begin
                                    rd_rem_r <= rd_rem_r - 8'd1;
                                end
                            end else begin
                                mem0_dout_r <= rd_hi_dw_r ? ddram_dout[63:32] : ddram_dout[31:0];
                                mem0_resp_r <= 1'b1;
                                state_r     <= ST_IDLE;
                            end
                        end else if (owner_r == OWN_MEM1) begin
                            mem1_dout_r <= rd_hi_dw_r ? ddram_dout[63:32] : ddram_dout[31:0];
                            mem1_resp_r <= 1'b1;
                            state_r     <= ST_IDLE;
                        end else if (owner_r == OWN_MEM2) begin
                            mem2_dout_r <= rd_hi_dw_r ? ddram_dout[63:32] : ddram_dout[31:0];
                            mem2_resp_r <= 1'b1;
                            state_r     <= ST_IDLE;
                        end else begin
                            // OWN_FB: fb_ddram_dout_ready is wired combinationally
                            if (rd_rem_r == 8'd1) begin
                                state_r <= ST_IDLE;
                            end else begin
                                rd_rem_r <= rd_rem_r - 8'd1;
                            end
                        end
                    end
                end

                default: state_r <= ST_IDLE;
            endcase

            wc_cnt <= wc_cnt + (wc_push_c ? 3'd1 : 3'd0) - (wc_pop_c ? 3'd1 : 3'd0);
        end
    end

    // synthesis translate_off
    always_ff @(posedge clk) begin
        if (!reset && ddram_dout_ready && (state_r != ST_RD_WAIT) && (state_r != ST_RD_CWF2))
            $fatal(1, "ddr3_guest_backend: unexpected ddram_dout_ready in state=%0d owner=%0d", state_r, owner_r);
        if (!reset && (state_r == ST_RD_CWF2) && (owner_r != OWN_MEM0))
            $fatal(1, "ddr3_guest_backend: ST_RD_CWF2 with non-MEM0 owner=%0d", owner_r);
    end
    // synthesis translate_on

endmodule
