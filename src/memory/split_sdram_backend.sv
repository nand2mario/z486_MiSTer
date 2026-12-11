// DE10-Nano/legacy-simulation guest-memory backend with 32 KB 2-way write-through
// unified L2 cache (35 M10Ks, 128-bit 2-cycle line hits, 0-wait miss launch, DMA-snooped).
//
// This is intentionally outside system.sv: physical SDRAM is the special
// DE10 deployment, while the portable PC and KV260 use abstract request ports.
// Port 1 carries deadline-sensitive DMA and wins over new CPU transactions;
// already accepted CPU bursts are never preempted.
(* altera_attribute = "-name OPTIMIZATION_TECHNIQUE AREA; -name QII_AUTO_PACKED_REGISTERS NORMAL" *)
module split_sdram_backend #(
    parameter FREQ = 50_000_000,
    parameter HAS_DQM = 1'b1,
    parameter FAST_GRADE = 1'b1,
    parameter bit ENABLE_L2 = 1'b1
) (
    input         clk,
    input         reset,
    input         refresh_allowed,
    input  [1:0]  sdram_size,
    output        busy,

    input         mem0_valid,
    output        mem0_ready,
    input         mem0_write,
    input  [31:0] mem0_addr,
    input  [31:0] mem0_din,
    output [31:0] mem0_dout,
    output        mem0_resp_valid,
    output [127:0] mem0_line_dout,
    output        mem0_line_resp_valid,
    input   [3:0] mem0_be,
    input   [7:0] mem0_burstcount,
    input         mem0_wrap,      // line read: dwords wrap from the requested one

    input         mem1_valid,
    output        mem1_ready,
    input         mem1_write,
    input  [31:0] mem1_addr,
    input  [31:0] mem1_din,
    output [31:0] mem1_dout,
    output        mem1_resp_valid,
    input   [3:0] mem1_be,
    input   [7:0] mem1_burstcount,

    // Read-only auxiliary port 2 (hardware debugger SDRAM inspection)
    input         mem2_valid,
    output        mem2_ready,
    input  [31:0] mem2_addr,
    output [31:0] mem2_dout,
    output        mem2_resp_valid,

    inout  [15:0] sdram_dq,
    output [12:0] sdram_a,
    output  [1:0] sdram_ba,
    output  [1:0] sdram_dqm,
    output        sdram_nwe,
    output        sdram_nras,
    output        sdram_ncas,
    output        sdram_ncs,
    output        sdram_cke
);

wire        sd_busy;
wire        sd_valid0;
wire        sd_ready0;
wire        sd_wr0;
wire [26:0] sd_addr0;
wire [31:0] sd_din0;
wire [31:0] sd_dout0;
wire        sd_resp_valid0;
wire  [3:0] sd_be0;
wire  [3:0] sd_burst0;
wire        sd_wrap0;

sdram #(
    .FREQ(FREQ),
    .HAS_DQM(HAS_DQM),
    .FAST_GRADE(FAST_GRADE)
) memory (
    .clk(clk),
    .nce(1'b0),
    .resetn(~reset),
    .refresh_allowed(refresh_allowed),
    .busy(sd_busy),
    .sdram_size(sdram_size),

    .valid0(sd_valid0),
    .ready0(sd_ready0),
    .wr0(sd_wr0),
    .addr0(sd_addr0),
    .din0(sd_din0),
    .dout0(sd_dout0),
    .resp_valid0(sd_resp_valid0),
    .be0(sd_be0),
    .burst_cnt0(sd_burst0),
    .burst_wrap0(sd_wrap0),
    .burst_done0(),

    .valid1(mem1_valid),
    .ready1(mem1_ready),
    .wr1(mem1_write),
    .addr1(mem1_addr[26:0]),
    .din1(mem1_din),
    .dout1(mem1_dout),
    .resp_valid1(mem1_resp_valid),
    .be1(mem1_be),
    .burst_cnt1(mem1_burstcount[3:0]),
    .burst_wrap1(1'b0),
    .burst_done1(),

    .valid2(mem2_valid),
    .ready2(mem2_ready),
    .wr2(1'b0),
    .addr2(mem2_addr[26:0]),
    .din2(32'd0),
    .dout2(mem2_dout),
    .resp_valid2(mem2_resp_valid),
    .be2(4'hF),
    .burst_cnt2(4'd1),
    .burst_wrap2(1'b0),
    .burst_done2(),

    .SDRAM_DQ(sdram_dq),
    .SDRAM_A(sdram_a),
    .SDRAM_DQM(sdram_dqm),
    .SDRAM_BA(sdram_ba),
    .SDRAM_nWE(sdram_nwe),
    .SDRAM_nRAS(sdram_nras),
    .SDRAM_nCAS(sdram_ncas),
    .SDRAM_nCS(sdram_ncs),
    .SDRAM_CKE(sdram_cke)
);

generate
if (!ENABLE_L2) begin : gen_no_l2
    assign busy                 = sd_busy;
    assign sd_valid0            = mem0_valid;
    assign mem0_ready           = sd_ready0;
    assign sd_wr0               = mem0_write;
    assign sd_addr0             = mem0_addr[26:0];
    assign sd_din0              = mem0_din;
    assign mem0_dout            = sd_dout0;
    assign mem0_resp_valid      = sd_resp_valid0;
    assign mem0_line_dout       = 128'd0;
    assign mem0_line_resp_valid = 1'b0;
    assign sd_be0               = mem0_be;
    assign sd_burst0            = mem0_burstcount[3:0];
    assign sd_wrap0             = mem0_wrap;
end else begin : gen_l2
    // -------------------------------------------------------------------------
    // 32 KB 2-Way Write-Through Unified L2 Cache (35 M10Ks: 32 data + 2 tag + 1 LRU)
    // 1024 sets x 2 ways x 16 bytes (128 bits/line).
    // Address [26:0]: tag=[26:14] (13b), set=[13:4] (10b), word=[3:2] (2b).
    // - 2-cycle 128-bit line hits via mem0_line_resp_valid
    // - 0-wait combinational SDRAM launch on L2 misses (local FF req_addr_r only!)
    // - Registered SDRAM launch on write-through/bypass (severs ext_addr_r -> SDRAM_A!)
    // -------------------------------------------------------------------------
    localparam integer L2_SET_BITS = 10;
    localparam integer L2_SETS     = (1 << L2_SET_BITS);
    localparam integer L2_TAG_BITS = 13;

    (* ramstyle = "M10K, no_rw_check" *) reg [L2_TAG_BITS:0] tag_w0  [0:L2_SETS-1];
    (* ramstyle = "M10K, no_rw_check" *) reg [L2_TAG_BITS:0] tag_w1  [0:L2_SETS-1];
    (* ramstyle = "M10K, no_rw_check" *) reg [127:0]         data_w0 [0:L2_SETS-1];
    (* ramstyle = "M10K, no_rw_check" *) reg [127:0]         data_w1 [0:L2_SETS-1];
    (* ramstyle = "M10K, no_rw_check" *) reg                 lru_mem [0:L2_SETS-1];

    localparam [2:0] L2_INIT      = 3'd0;
    localparam [2:0] L2_IDLE      = 3'd1;
    localparam [2:0] L2_RD_TAG    = 3'd2;
    localparam [2:0] L2_FILL      = 3'd3;
    localparam [2:0] L2_WR_UPD    = 3'd4;
    localparam [2:0] L2_BYPASS_RD = 3'd5;

    reg [2:0] l2_state;
    reg [L2_SET_BITS-1:0] init_set;

    // Latched request state
    reg [26:0] req_addr_r;
    reg [31:0] req_din_r;
    reg  [3:0] req_be_r;
    reg        req_wrap_r;
    reg  [3:0] bypass_rem_r;
    reg        fill_way_r;

    wire [L2_SET_BITS-1:0] req_set  = req_addr_r[3+L2_SET_BITS:4];
    wire [L2_TAG_BITS-1:0] req_tag  = req_addr_r[26:4+L2_SET_BITS];
    wire [1:0]             req_word = req_addr_r[3:2];

    // Synchronous RAM read registers
    reg [L2_TAG_BITS:0] rd_t0_r, rd_t1_r;
    reg [127:0]         rd_d0_r, rd_d1_r;
    reg                 rd_lru_r;

    // SDRAM port 0 command holding registers (used when sdram doesn't accept on launch cycle)
    reg        sd_v_r;
    reg        sd_wr_r;
    reg [26:0] sd_a_r;
    reg [31:0] sd_d_r;
    reg  [3:0] sd_be_r;
    reg  [3:0] sd_bc_r;
    reg        sd_wrap_r;

    // L2 fill assembly buffer
    reg   [1:0] fill_word_r;
    reg   [1:0] fill_cnt_r;
    reg         fill_snoop_abort_r;
    reg [127:0] fill_buf_r;

    // DMA write snoop state (port 1 writes invalidate both ways of matching L2 set)
    reg                   snoop_pend_r;
    reg [L2_SET_BITS-1:0] snoop_set_r;
    wire                  dma_wr_live = mem1_valid && mem1_write;
    wire [L2_SET_BITS-1:0] dma_wr_set = mem1_addr[3+L2_SET_BITS:4];

    // Next-word assembly for L2 fill completion
    logic [127:0] fill_line_next;
    always_comb begin
        fill_line_next = fill_buf_r;
        fill_line_next[{fill_word_r, 5'd0} +: 32] = sd_dout0;
    end

    function automatic [31:0] merge32(input [31:0] old_d, input [31:0] new_d, input [3:0] be);
        merge32 = {
            be[3] ? new_d[31:24] : old_d[31:24],
            be[2] ? new_d[23:16] : old_d[23:16],
            be[1] ? new_d[15:8]  : old_d[15:8],
            be[0] ? new_d[7:0]   : old_d[7:0]
        };
    endfunction

    wire hit0 = rd_t0_r[L2_TAG_BITS] && (rd_t0_r[L2_TAG_BITS-1:0] == req_tag);
    wire hit1 = rd_t1_r[L2_TAG_BITS] && (rd_t1_r[L2_TAG_BITS-1:0] == req_tag);
    wire snoop_blocks_rd = (snoop_pend_r && (snoop_set_r == req_set)) ||
                           (dma_wr_live && (dma_wr_set == req_set));
    wire l2_rd_hit = (hit0 || hit1) && !snoop_blocks_rd;

    // Victim selection: prefer invalid way, else LRU way
    wire victim_way = !rd_t0_r[L2_TAG_BITS] ? 1'b0 :
                      !rd_t1_r[L2_TAG_BITS] ? 1'b1 : rd_lru_r;

    wire [31:0] wr_old_w0 = rd_d0_r[{req_word, 5'd0} +: 32];
    wire [31:0] wr_old_w1 = rd_d1_r[{req_word, 5'd0} +: 32];
    wire [31:0] wr_m_w0   = merge32(wr_old_w0, req_din_r, req_be_r);
    wire [31:0] wr_m_w1   = merge32(wr_old_w1, req_din_r, req_be_r);

    logic [127:0] wr_line0, wr_line1;
    always_comb begin
        wr_line0 = rd_d0_r;
        wr_line0[{req_word, 5'd0} +: 32] = wr_m_w0;
        wr_line1 = rd_d1_r;
        wr_line1[{req_word, 5'd0} +: 32] = wr_m_w1;
    end

    // Accept CPU request in L2_IDLE (only when no pending DMA snoop clear and SDRAM command slot free)
    wire accept_l2_req    = (l2_state == L2_IDLE) && mem0_valid && !snoop_pend_r && (!sd_v_r || sd_ready0);
    // 0-wait combinational miss launch uses ONLY local FFs (req_addr_r/req_wrap_r), never mem0_addr!
    wire comb_miss_launch = (l2_state == L2_RD_TAG) && !l2_rd_hit;

    // Single-process M10K write controls
    wire fill_done_now    = (l2_state == L2_FILL) && sd_resp_valid0 && (fill_cnt_r == 2'd3);
    wire fill_install_now = fill_done_now && !fill_snoop_abort_r &&
                            !(dma_wr_live && (dma_wr_set == req_set)) &&
                            !(snoop_pend_r && (snoop_set_r == req_set));
    wire snoop_clear_now  = snoop_pend_r && (l2_state != L2_INIT) && !fill_install_now;

    wire tag_w0_we = (l2_state == L2_INIT) || snoop_clear_now || (fill_install_now && !fill_way_r);
    wire tag_w1_we = (l2_state == L2_INIT) || snoop_clear_now || (fill_install_now &&  fill_way_r);
    wire [L2_SET_BITS-1:0] tag_waddr = (l2_state == L2_INIT) ? init_set :
                                       snoop_clear_now       ? snoop_set_r : req_set;
    wire [L2_TAG_BITS:0] tag_wdata = ((l2_state == L2_INIT) || snoop_clear_now)
                                   ? {(L2_TAG_BITS+1){1'b0}}
                                   : {1'b1, req_tag};

    wire wr_patch_w0 = (l2_state == L2_WR_UPD) && hit0 && !snoop_blocks_rd;
    wire wr_patch_w1 = (l2_state == L2_WR_UPD) && hit1 && !snoop_blocks_rd;
    wire d_w0_we     = (fill_install_now && !fill_way_r) || wr_patch_w0;
    wire d_w1_we     = (fill_install_now &&  fill_way_r) || wr_patch_w1;
    wire [127:0] d_wdata0 = fill_install_now ? fill_line_next : wr_line0;
    wire [127:0] d_wdata1 = fill_install_now ? fill_line_next : wr_line1;

    wire lru_we   = (l2_state == L2_INIT) ||
                    ((l2_state == L2_RD_TAG) && l2_rd_hit) ||
                    fill_install_now;
    wire [L2_SET_BITS-1:0] lru_waddr = (l2_state == L2_INIT) ? init_set : req_set;
    wire lru_wdata = (l2_state == L2_INIT) ? 1'b0 :
                     fill_install_now      ? ~fill_way_r : hit0;

    wire [L2_SET_BITS-1:0] rd_set_in = mem0_addr[3+L2_SET_BITS:4];

    // Synchronous M10K/MLAB RAM blocks (1 read port + 1 write port per array)
    always_ff @(posedge clk) begin
        if (accept_l2_req) begin
            rd_t0_r  <= tag_w0[rd_set_in];
            rd_t1_r  <= tag_w1[rd_set_in];
            rd_d0_r  <= data_w0[rd_set_in];
            rd_d1_r  <= data_w1[rd_set_in];
            rd_lru_r <= lru_mem[rd_set_in];
        end

        if (tag_w0_we) tag_w0[tag_waddr] <= tag_wdata;
        if (tag_w1_we) tag_w1[tag_waddr] <= tag_wdata;
        if (d_w0_we)   data_w0[req_set]  <= d_wdata0;
        if (d_w1_we)   data_w1[req_set]  <= d_wdata1;
        if (lru_we)    lru_mem[lru_waddr]<= lru_wdata;
    end

    wire [3:0] bypass_bc_c = (mem0_burstcount[3:0] == 4'd0) ? 4'd1 : mem0_burstcount[3:0];

    always_ff @(posedge clk) begin
        if (reset) begin
            l2_state           <= L2_INIT;
            init_set           <= {L2_SET_BITS{1'b0}};
            req_addr_r         <= 27'd0;
            req_din_r          <= 32'd0;
            req_be_r           <= 4'd0;
            req_wrap_r         <= 1'b0;
            bypass_rem_r       <= 4'd0;
            fill_way_r         <= 1'b0;
            sd_v_r             <= 1'b0;
            sd_wr_r            <= 1'b0;
            sd_a_r             <= 27'd0;
            sd_d_r             <= 32'd0;
            sd_be_r            <= 4'd0;
            sd_bc_r            <= 4'd0;
            sd_wrap_r          <= 1'b0;
            fill_word_r        <= 2'd0;
            fill_cnt_r         <= 2'd0;
            fill_snoop_abort_r <= 1'b0;
            fill_buf_r         <= 128'd0;
            snoop_pend_r       <= 1'b0;
            snoop_set_r        <= {L2_SET_BITS{1'b0}};
        end else begin
            if (sd_v_r && sd_ready0)
                sd_v_r <= 1'b0;

            // Track DMA writes to invalidate matching L2 set
            if (snoop_clear_now)
                snoop_pend_r <= 1'b0;
            if (mem1_valid && mem1_write && mem1_ready) begin
                snoop_pend_r <= 1'b1;
                snoop_set_r  <= mem1_addr[3+L2_SET_BITS:4];
            end
            if ((l2_state == L2_FILL) && dma_wr_live && (dma_wr_set == req_set))
                fill_snoop_abort_r <= 1'b1;

            case (l2_state)
                L2_INIT: begin
                    if (init_set == {L2_SET_BITS{1'b1}})
                        l2_state <= L2_IDLE;
                    else
                        init_set <= init_set + 1'b1;
                end

                L2_IDLE: begin
                    if (accept_l2_req) begin
                        req_addr_r <= mem0_addr[26:0];
                        req_din_r  <= mem0_din;
                        req_be_r   <= mem0_be;
                        req_wrap_r <= mem0_wrap;
                        if (mem0_write) begin
                            // Combinational sd_valid0 launched on this cycle; hold in sd_*_r until sd_ready0
                            sd_v_r    <= 1'b1;
                            sd_wr_r   <= 1'b1;
                            sd_a_r    <= mem0_addr[26:0];
                            sd_d_r    <= mem0_din;
                            sd_be_r   <= mem0_be;
                            sd_bc_r   <= 4'd1;
                            sd_wrap_r <= 1'b0;
                            l2_state  <= L2_WR_UPD;
                        end else if (mem0_burstcount == 8'd4) begin
                            l2_state  <= L2_RD_TAG;
                        end else begin
                            // Combinational sd_valid0 launched on this cycle
                            sd_v_r       <= 1'b1;
                            sd_wr_r      <= 1'b0;
                            sd_a_r       <= mem0_addr[26:0];
                            sd_d_r       <= 32'd0;
                            sd_be_r      <= mem0_be;
                            sd_bc_r      <= bypass_bc_c;
                            sd_wrap_r    <= 1'b0;
                            bypass_rem_r <= bypass_bc_c;
                            l2_state     <= L2_BYPASS_RD;
                        end
                    end
                end

                L2_RD_TAG: begin
                    if (l2_rd_hit) begin
                        // 1-cycle 128-bit line return via mem0_line_resp_valid
                        l2_state <= L2_IDLE;
                    end else begin
                        // Combinational sd_valid0 launched on this cycle; hold until sd_ready0
                        sd_v_r             <= 1'b1;
                        sd_wr_r            <= 1'b0;
                        sd_a_r             <= req_addr_r;
                        sd_d_r             <= 32'd0;
                        sd_be_r            <= 4'hF;
                        sd_bc_r            <= 4'd4;
                        sd_wrap_r          <= req_wrap_r;
                        fill_way_r         <= victim_way;
                        fill_word_r        <= req_wrap_r ? req_addr_r[3:2] : 2'd0;
                        fill_cnt_r         <= 2'd0;
                        fill_snoop_abort_r <= snoop_blocks_rd;
                        fill_buf_r         <= 128'd0;
                        l2_state           <= L2_FILL;
                    end
                end

                L2_FILL: begin
                    if (sd_resp_valid0) begin
                        fill_buf_r  <= fill_line_next;
                        fill_word_r <= fill_word_r + 2'd1;
                        if (fill_cnt_r == 2'd3) begin
                            l2_state <= L2_IDLE;
                        end else begin
                            fill_cnt_r <= fill_cnt_r + 2'd1;
                        end
                    end
                end

                L2_WR_UPD: begin
                    l2_state <= L2_IDLE;
                end

                L2_BYPASS_RD: begin
                    if (sd_resp_valid0) begin
                        if (bypass_rem_r <= 4'd1)
                            l2_state <= L2_IDLE;
                        else
                            bypass_rem_r <= bypass_rem_r - 4'd1;
                    end
                end

                default: l2_state <= L2_IDLE;
            endcase
        end
    end

    assign busy                 = sd_busy || (l2_state == L2_INIT);
    assign mem0_ready           = accept_l2_req;
    assign mem0_dout            = sd_dout0;
    assign mem0_resp_valid      = ((l2_state == L2_FILL) || (l2_state == L2_BYPASS_RD)) && sd_resp_valid0;
    assign mem0_line_dout       = hit1 ? rd_d1_r : rd_d0_r;
    assign mem0_line_resp_valid = (l2_state == L2_RD_TAG) && l2_rd_hit;

    // Registered write/bypass SDRAM launch + 0-wait local-FF miss launch (keeps ext_addr_r off SDRAM_A!)
    assign sd_valid0 = (sd_v_r && !sd_ready0) || comb_miss_launch;
    assign sd_wr0    = comb_miss_launch ? 1'b0       : sd_wr_r;
    assign sd_addr0  = comb_miss_launch ? req_addr_r : sd_a_r;
    assign sd_din0   = sd_d_r;
    assign sd_be0    = comb_miss_launch ? 4'hF       : sd_be_r;
    assign sd_burst0 = comb_miss_launch ? 4'd4       : sd_bc_r;
    assign sd_wrap0  = comb_miss_launch ? req_wrap_r : sd_wrap_r;
end
endgenerate

endmodule
