`timescale 1ns/1ps

// Self-checking unit testbench for z486_axi3_lw_bridge + z486_hw_debug +
// z486_cpu_clock_gate.
// Verifies:
//   1. AXI3 ID echoing, multi-beat bursts, unmapped OKAY reads, magic/ABI 1.11
//   2. SDRAM (mem0 4-dword burst + mem1 DMA) & DDRAM & mgmt_active quiesce-then-gate
//   3. Indirect DBG_SEL/DBG_DATA readout AND SDRAM Port 2 readback while frozen
//   4. Cycle-accurate step 1 and step 5
//   5. Macro-instruction stepi (normal issue & deadlock timeout)
//   6. BP0 (CS:EIP issue match) and BP1 (wildcard CS + fetch match)
//   7. Issue watchdog auto-freeze + ign_hlt suppression
//   8. True CPU exception mask (#PF=14) + triple-fault trigger
//   9. 512x72 M10K trace ring wrap + cycle-trace mode
//  10. Emergency unfreeze on run=0 (OSD/cold reset safety)
/* verilator lint_off PROCASSINIT */
/* verilator lint_off UNUSEDSIGNAL */
/* verilator lint_off UNUSEDPARAM */
module tb_hw_debug;
    localparam logic [20:0] REG_MAGIC          = 21'h000000;
    localparam logic [20:0] REG_ABI            = 21'h000004;
    localparam logic [20:0] REG_CONTROL        = 21'h000008;
    localparam logic [20:0] REG_SIZE           = 21'h000024;
    localparam logic [20:0] REG_DBG_TRACE_IDX  = 21'h0000a0;
    localparam logic [20:0] REG_DBG_TRACE_LO   = 21'h0000a4;
    localparam logic [20:0] REG_DBG_TRACE_HI   = 21'h0000a8;
    localparam logic [20:0] REG_DBG_TRACE_EX   = 21'h0000ac;
    localparam logic [20:0] REG_BUS_STATUS     = 21'h0000b0;
    localparam logic [20:0] REG_DBG_MEM_ADDR   = 21'h0000b4;
    localparam logic [20:0] REG_DBG_MEM_DATA   = 21'h0000b8;
    localparam logic [20:0] REG_CLOCK_HZ       = 21'h0000c8;
    localparam logic [20:0] REG_DBG_CTRL       = 21'h0000d0;
    localparam logic [20:0] REG_DBG_STATUS     = 21'h0000d4;
    localparam logic [20:0] REG_DBG_SEL        = 21'h0000d8;
    localparam logic [20:0] REG_DBG_DATA       = 21'h0000dc;
    localparam logic [20:0] REG_DBG_STEP_CNT   = 21'h0000e0;
    localparam logic [20:0] REG_DBG_WATCHDOG   = 21'h0000e4;
    localparam logic [20:0] REG_DBG_BP0_EIP    = 21'h0000e8;
    localparam logic [20:0] REG_DBG_BP0_CTRL   = 21'h0000ec;
    localparam logic [20:0] REG_DBG_BP1_EIP    = 21'h0000f0;
    localparam logic [20:0] REG_DBG_BP1_CTRL   = 21'h0000f4;
    localparam logic [20:0] REG_DBG_EXC_MASK   = 21'h0000f8;

    logic clk_sys = 1'b0;
    always #5 clk_sys = ~clk_sys;

    logic reset = 1'b1;
    logic h2f_rst_n = 1'b0;
    logic run = 1'b0;
    logic mgmt_active = 1'b0;
    logic [7:0] core_mgmt_req = 8'hA5;
    wire  [7:0] bus_mgmt_req;

    // AXI3 master signals into z486_axi3_lw_bridge
    logic [11:0] s_axi_awid    = 12'd0;
    logic [20:0] s_axi_awaddr  = 21'd0;
    logic  [3:0] s_axi_awlen   = 4'd0;
    logic        s_axi_awvalid = 1'b0;
    wire         s_axi_awready;
    logic [31:0] s_axi_wdata   = 32'd0;
    logic  [3:0] s_axi_wstrb   = 4'h0;
    logic        s_axi_wlast   = 1'b0;
    logic        s_axi_wvalid  = 1'b0;
    wire         s_axi_wready;
    wire  [11:0] s_axi_bid;
    wire   [1:0] s_axi_bresp;
    wire         s_axi_bvalid;
    logic        s_axi_bready  = 1'b0;

    logic [11:0] s_axi_arid    = 12'd0;
    logic [20:0] s_axi_araddr  = 21'd0;
    logic  [3:0] s_axi_arlen   = 4'd0;
    logic        s_axi_arvalid = 1'b0;
    wire         s_axi_arready;
    wire  [11:0] s_axi_rid;
    wire  [31:0] s_axi_rdata;
    wire   [1:0] s_axi_rresp;
    wire         s_axi_rlast;
    wire         s_axi_rvalid;
    logic        s_axi_rready  = 1'b0;

    wire         dbg_reg_wr;
    wire   [5:0] dbg_reg_waddr;
    wire  [31:0] dbg_reg_wdata;
    wire   [5:0] dbg_reg_raddr;
    wire  [31:0] dbg_reg_rdata;

    wire         clk_cpu_ce;
    wire         clk_cpu;
    wire         dbg_frozen;

    // SDRAM & DDRAM buses
    logic        core_mem0_valid, core_mem0_write;
    logic  [7:0] core_mem0_burstcount;
    wire         core_mem0_ready;
    wire         bus_mem0_valid;
    logic        bus_mem0_ready, bus_mem0_resp_valid;

    logic        core_mem1_valid, core_mem1_write;
    logic  [7:0] core_mem1_burstcount;
    wire         core_mem1_ready;
    wire         bus_mem1_valid;
    logic        bus_mem1_ready, bus_mem1_resp_valid;

    wire         dbg_mem2_valid;
    logic        dbg_mem2_ready, dbg_mem2_resp_valid;
    wire  [31:0] dbg_mem2_addr;
    logic [31:0] dbg_mem2_dout;

    logic        core_ddram_rd, core_ddram_we;
    logic  [7:0] core_ddram_burstcnt;
    wire         core_ddram_busy;
    wire         bus_ddram_rd, bus_ddram_we;
    logic        bus_ddram_busy, bus_ddram_dout_ready;
    logic        bus_sdram_busy;

    // Mock CPU state (clocked ONLY on gated clk_cpu!)
    logic [31:0] mock_cycles;
    logic [31:0] mock_issued;
    logic [15:0] mock_cs;
    logic [31:0] mock_eip;
    logic        mock_issue_valid;
    logic [31:0] mock_issue_eip;
    logic [15:0] mock_issue_cs;
    logic [11:0] mock_uip;
    logic        mock_event_valid;
    logic  [7:0] mock_event_vec;
    logic        mock_exc_valid;
    logic  [7:0] mock_exc_vec;
    logic        mock_halted;
    logic        mock_triple_fault;
    logic        mock_fetch_valid;
    logic [31:0] mock_fetch_eip;
    wire   [4:0] cpu_dbg_sel;
    logic [31:0] cpu_dbg_data;

    // Testbench stimulus flags
    logic        tb_deadlock      = 1'b0;
    logic        tb_hlt_state     = 1'b0;
    logic        tb_gen_mem       = 1'b0;
    logic        tb_inject_exc    = 1'b0;
    logic  [7:0] tb_inject_vec    = 8'd0;
    logic        tb_inject_triple = 1'b0;

    z486_axi3_lw_bridge #(
        .ENABLE_HW_DEBUG(1'b1)
    ) u_axi3 (
        .clk          (clk_sys),
        .rst_n        (h2f_rst_n),
        .s_axi_awid   (s_axi_awid),
        .s_axi_awaddr (s_axi_awaddr),
        .s_axi_awlen  (s_axi_awlen),
        .s_axi_awvalid(s_axi_awvalid),
        .s_axi_awready(s_axi_awready),
        .s_axi_wdata  (s_axi_wdata),
        .s_axi_wstrb  (s_axi_wstrb),
        .s_axi_wlast  (s_axi_wlast),
        .s_axi_wvalid (s_axi_wvalid),
        .s_axi_wready (s_axi_wready),
        .s_axi_bid    (s_axi_bid),
        .s_axi_bresp  (s_axi_bresp),
        .s_axi_bvalid (s_axi_bvalid),
        .s_axi_bready (s_axi_bready),
        .s_axi_arid   (s_axi_arid),
        .s_axi_araddr (s_axi_araddr),
        .s_axi_arlen  (s_axi_arlen),
        .s_axi_arvalid(s_axi_arvalid),
        .s_axi_arready(s_axi_arready),
        .s_axi_rid    (s_axi_rid),
        .s_axi_rdata  (s_axi_rdata),
        .s_axi_rresp  (s_axi_rresp),
        .s_axi_rlast  (s_axi_rlast),
        .s_axi_rvalid (s_axi_rvalid),
        .s_axi_rready (s_axi_rready),
        .reg_wr       (dbg_reg_wr),
        .reg_waddr    (dbg_reg_waddr),
        .reg_wdata    (dbg_reg_wdata),
        .reg_raddr    (dbg_reg_raddr),
        .reg_rdata    (dbg_reg_rdata)
    );

    z486_cpu_clock_gate u_gate (
        .clk_in (clk_sys),
        .ce     (clk_cpu_ce),
        .clk_out(clk_cpu)
    );

    z486_hw_debug #(
        .ENABLE_HW_DEBUG (1'b1),
        .TRACE_LOG2_DEPTH(9),
        .CLOCK_RATE_HZ   (32'd85_000_000)
    ) u_dbg (
        .clk                 (clk_sys),
        .reset               (reset),
        .run                 (run),
        .guest_ram_size_code (2'd2), // 64 MiB
        .boot_stage          (3'd4),
        .bios_loaded         (1'b1),
        .first_instruction   (1'b1),
        .post_code           (8'hEE),
        .mgmt_active         (mgmt_active),
        .core_mgmt_req       (core_mgmt_req),
        .bus_mgmt_req        (bus_mgmt_req),
        .reg_wr              (dbg_reg_wr),
        .reg_waddr           (dbg_reg_waddr),
        .reg_wdata           (dbg_reg_wdata),
        .reg_raddr           (dbg_reg_raddr),
        .reg_rdata           (dbg_reg_rdata),
        .clk_cpu_ce          (clk_cpu_ce),
        .dbg_frozen          (dbg_frozen),
        .bus_sdram_busy      (bus_sdram_busy),
        .core_mem0_valid     (core_mem0_valid),
        .core_mem0_ready     (core_mem0_ready),
        .core_mem0_write     (core_mem0_write),
        .core_mem0_burstcount(core_mem0_burstcount),
        .bus_mem0_valid      (bus_mem0_valid),
        .bus_mem0_ready      (bus_mem0_ready),
        .bus_mem0_resp_valid (bus_mem0_resp_valid),
        .bus_mem0_line_resp_valid(1'b0),
        .core_mem1_valid     (core_mem1_valid),
        .core_mem1_ready     (core_mem1_ready),
        .core_mem1_write     (core_mem1_write),
        .core_mem1_burstcount(core_mem1_burstcount),
        .bus_mem1_valid      (bus_mem1_valid),
        .bus_mem1_ready      (bus_mem1_ready),
        .bus_mem1_resp_valid (bus_mem1_resp_valid),
        .dbg_mem2_valid      (dbg_mem2_valid),
        .dbg_mem2_ready      (dbg_mem2_ready),
        .dbg_mem2_addr       (dbg_mem2_addr),
        .dbg_mem2_dout       (dbg_mem2_dout),
        .dbg_mem2_resp_valid (dbg_mem2_resp_valid),
        .core_ddram_rd       (core_ddram_rd),
        .core_ddram_we       (core_ddram_we),
        .core_ddram_burstcnt (core_ddram_burstcnt),
        .core_ddram_busy     (core_ddram_busy),
        .bus_ddram_rd        (bus_ddram_rd),
        .bus_ddram_we        (bus_ddram_we),
        .bus_ddram_busy      (bus_ddram_busy),
        .bus_ddram_dout_ready(bus_ddram_dout_ready),
        .cpu_dbg_sel         (cpu_dbg_sel),
        .cpu_dbg_data        (cpu_dbg_data),
        .cpu_cs              (mock_cs),
        .cpu_eip             (mock_eip),
        .cpu_issue_valid     (mock_issue_valid),
        .cpu_issue_eip       (mock_issue_eip),
        .cpu_issue_cs        (mock_issue_cs),
        .cpu_uip             (mock_uip),
        .cpu_event_valid     (mock_event_valid),
        .cpu_event_vector    (mock_event_vec),
        .cpu_exc_valid       (mock_exc_valid),
        .cpu_exc_vector      (mock_exc_vec),
        .cpu_halted          (mock_halted),
        .cpu_triple_fault    (mock_triple_fault),
        .cpu_fetch_valid     (mock_fetch_valid),
        .cpu_fetch_eip       (mock_fetch_eip)
    );

    // -------------------------------------------------------------------------
    // Mock z486 + SDRAM/DDRAM requesters on GATED clk_cpu
    // -------------------------------------------------------------------------
    logic [1:0] iss_div;
    logic [1:0] m0_state;
    logic [2:0] m0_rem;
    logic [1:0] dd_state;

    always_comb begin
        unique case (cpu_dbg_sel)
            5'h00: cpu_dbg_data = 32'hCAFE_BABE;
            5'h08: cpu_dbg_data = mock_eip;
            5'h0a: cpu_dbg_data = {mock_cs, 16'h0010};
            5'h10: cpu_dbg_data = 32'h0020_0000;
            5'h14: cpu_dbg_data = {8'h89, 8'h01, 4'd0, mock_uip};
            5'h1a: cpu_dbg_data = 32'hEE4F_0000;
            5'h1c: cpu_dbg_data = mock_cycles;
            5'h1d: cpu_dbg_data = mock_issued;
            default: cpu_dbg_data = {27'd0, cpu_dbg_sel};
        endcase
    end

    always_ff @(posedge clk_cpu) begin
        if (reset || !run) begin
            mock_cycles         <= 32'd0;
            mock_issued         <= 32'd0;
            mock_cs             <= 16'h0008;
            mock_eip            <= 32'h0001_0000;
            mock_issue_valid    <= 1'b0;
            mock_issue_eip      <= 32'h0001_0000;
            mock_issue_cs       <= 16'h0008;
            mock_uip            <= 12'h01D;
            mock_event_valid    <= 1'b0;
            mock_event_vec      <= 8'd0;
            mock_exc_valid      <= 1'b0;
            mock_exc_vec        <= 8'd0;
            mock_halted         <= 1'b0;
            mock_triple_fault   <= 1'b0;
            mock_fetch_valid    <= 1'b0;
            mock_fetch_eip      <= 32'h0001_0000;
            iss_div             <= 2'd0;
            m0_state            <= 2'd0;
            m0_rem              <= 3'd0;
            dd_state            <= 2'd0;
            core_mem0_valid     <= 1'b0;
            core_mem0_write     <= 1'b0;
            core_mem0_burstcount<= 8'd4;
            core_mem1_valid     <= 1'b0;
            core_mem1_write     <= 1'b0;
            core_mem1_burstcount<= 8'd1;
            core_ddram_rd       <= 1'b0;
            core_ddram_we       <= 1'b0;
            core_ddram_burstcnt <= 8'd1;
        end else begin
            mock_cycles       <= mock_cycles + 32'd1;
            mock_issue_valid  <= 1'b0;
            mock_event_valid  <= tb_inject_exc;
            mock_event_vec    <= tb_inject_vec;
            mock_exc_valid    <= tb_inject_exc;
            mock_exc_vec      <= tb_inject_vec;
            mock_halted       <= tb_hlt_state;
            mock_triple_fault <= tb_inject_triple;
            mock_uip          <= 12'h100 + mock_cycles[11:0];
            mock_fetch_valid  <= 1'b1;
            mock_fetch_eip    <= mock_eip + 32'h20;

            if (!tb_deadlock && !tb_hlt_state) begin
                iss_div <= iss_div + 2'd1;
                if (iss_div == 2'd3) begin
                    mock_issue_valid <= 1'b1;
                    mock_issue_eip   <= mock_eip;
                    mock_issue_cs    <= mock_cs;
                    mock_eip         <= mock_eip + 32'd4;
                    mock_issued      <= mock_issued + 32'd1;
                end
            end

            // Continuous 4-dword SDRAM cache-line burst requester on mem0
            case (m0_state)
                2'd0: if (tb_gen_mem) begin
                    core_mem0_valid      <= 1'b1;
                    core_mem0_write      <= 1'b0;
                    core_mem0_burstcount <= 8'd4;
                    m0_state             <= 2'd1;
                end
                2'd1: if (core_mem0_valid && core_mem0_ready) begin
                    core_mem0_valid <= 1'b0;
                    m0_rem          <= 3'd4 - {2'd0, bus_mem0_resp_valid};
                    m0_state        <= 2'd2;
                end
                2'd2: if (bus_mem0_resp_valid) begin
                    if (m0_rem <= 3'd1)
                        m0_state <= 2'd0;
                    else
                        m0_rem <= m0_rem - 3'd1;
                end
                default: m0_state <= 2'd0;
            endcase

            // Continuous DDRAM read requester
            case (dd_state)
                2'd0: if (tb_gen_mem) begin
                    core_ddram_rd       <= 1'b1;
                    core_ddram_burstcnt <= 8'd1;
                    dd_state            <= 2'd1;
                end
                2'd1: if (core_ddram_rd && !core_ddram_busy) begin
                    core_ddram_rd <= 1'b0;
                    dd_state      <= 2'd2;
                end
                2'd2: if (bus_ddram_dout_ready) begin
                    dd_state <= 2'd0;
                end
                default: dd_state <= 2'd0;
            endcase
        end
    end

    // -------------------------------------------------------------------------
    // Cycle-accurate SDRAM (registered ready_pulse + 4-beat resp) & DDRAM model
    // on UNGATED clk_sys with protocol stability assertions
    // -------------------------------------------------------------------------
    logic [2:0] sd_state;
    logic [2:0] sd_beats;
    logic [2:0] sd_delay;
    logic [1:0] sd_port;
    logic [2:0] dd_slv_delay;
    logic       prev_m0_valid, prev_m1_valid, prev_dd_rd, prev_dd_we;

    always_ff @(posedge clk_sys) begin
        if (reset) begin
            sd_state             <= 3'd0;
            sd_beats             <= 3'd0;
            sd_delay             <= 3'd0;
            sd_port              <= 2'd0;
            bus_sdram_busy       <= 1'b0;
            bus_mem0_ready       <= 1'b0;
            bus_mem0_resp_valid  <= 1'b0;
            bus_mem1_ready       <= 1'b0;
            bus_mem1_resp_valid  <= 1'b0;
            dbg_mem2_ready       <= 1'b0;
            dbg_mem2_resp_valid  <= 1'b0;
            dbg_mem2_dout        <= 32'd0;
            bus_ddram_busy       <= 1'b1;
            bus_ddram_dout_ready <= 1'b0;
            dd_slv_delay         <= 3'd0;
            prev_m0_valid        <= 1'b0;
            prev_m1_valid        <= 1'b0;
            prev_dd_rd           <= 1'b0;
            prev_dd_we           <= 1'b0;
        end else begin
            // Protocol stability checks: exposed requests must NEVER drop mid-wait,
            // and no core request or response may be active once clk_cpu_ce == 0.
            if (prev_m0_valid) assert (bus_mem0_valid) else $fatal(1, "SDRAM mem0_valid dropped before ready!");
            if (prev_m1_valid) assert (bus_mem1_valid) else $fatal(1, "SDRAM mem1_valid dropped before ready!");
            if (prev_dd_rd)    assert (bus_ddram_rd)   else $fatal(1, "DDRAM rd dropped while busy!");
            if (prev_dd_we)    assert (bus_ddram_we)   else $fatal(1, "DDRAM we dropped while busy!");
            if (!clk_cpu_ce) begin
                assert (!bus_mem0_valid && !bus_mem1_valid && !bus_ddram_rd && !bus_ddram_we &&
                        !bus_mem0_resp_valid && !bus_mem1_resp_valid && !bus_ddram_dout_ready)
                    else $fatal(1, "Core bus active while clk_cpu_ce == 0!");
                assert (bus_mgmt_req == 8'd0)
                    else $fatal(1, "bus_mgmt_req not masked while frozen!");
            end

            bus_mem0_ready       <= 1'b0;
            bus_mem0_resp_valid  <= 1'b0;
            bus_mem1_ready       <= 1'b0;
            bus_mem1_resp_valid  <= 1'b0;
            dbg_mem2_ready       <= 1'b0;
            dbg_mem2_resp_valid  <= 1'b0;
            bus_ddram_dout_ready <= 1'b0;

            case (sd_state)
                3'd0: begin
                    bus_sdram_busy <= 1'b0;
                    if (bus_mem1_valid) begin
                        bus_mem1_ready <= 1'b1;
                        bus_sdram_busy <= 1'b1;
                        sd_port        <= 2'd1;
                        sd_beats       <= 3'd1;
                        sd_delay       <= 3'd2;
                        sd_state       <= 3'd1;
                    end else if (bus_mem0_valid) begin
                        bus_mem0_ready <= 1'b1;
                        bus_sdram_busy <= 1'b1;
                        sd_port        <= 2'd0;
                        sd_beats       <= 3'd4;
                        sd_delay       <= 3'd3;
                        sd_state       <= 3'd1;
                    end else if (dbg_mem2_valid) begin
                        dbg_mem2_ready <= 1'b1;
                        bus_sdram_busy <= 1'b1;
                        sd_port        <= 2'd2;
                        sd_beats       <= 3'd1;
                        sd_delay       <= 3'd2;
                        sd_state       <= 3'd1;
                    end
                end
                3'd1: begin
                    if (sd_delay != 3'd0) begin
                        sd_delay <= sd_delay - 3'd1;
                    end else begin
                        if (sd_port == 2'd0) bus_mem0_resp_valid <= 1'b1;
                        if (sd_port == 2'd1) bus_mem1_resp_valid <= 1'b1;
                        if (sd_port == 2'd2) begin
                            dbg_mem2_resp_valid <= 1'b1;
                            dbg_mem2_dout       <= 32'hA5A5_0000 ^ dbg_mem2_addr;
                        end
                        if (sd_beats <= 3'd1) begin
                            bus_sdram_busy <= 1'b0;
                            sd_state       <= 3'd0;
                        end else begin
                            sd_beats <= sd_beats - 3'd1;
                        end
                    end
                end
                default: sd_state <= 3'd0;
            endcase

            // DDRAM slave with periodic waitrequest (busy)
            bus_ddram_busy <= !bus_ddram_busy;
            if ((bus_ddram_rd || bus_ddram_we) && !bus_ddram_busy) begin
                if (bus_ddram_rd)
                    dd_slv_delay <= 3'd3;
            end else if (dd_slv_delay != 3'd0) begin
                dd_slv_delay <= dd_slv_delay - 3'd1;
                if (dd_slv_delay == 3'd1)
                    bus_ddram_dout_ready <= 1'b1;
            end

            prev_m0_valid <= bus_mem0_valid && !bus_mem0_ready;
            prev_m1_valid <= bus_mem1_valid && !bus_mem1_ready;
            prev_dd_rd    <= bus_ddram_rd   && bus_ddram_busy;
            prev_dd_we    <= bus_ddram_we   && bus_ddram_busy;
        end
    end

    // -------------------------------------------------------------------------
    // AXI3 helper tasks
    // -------------------------------------------------------------------------
    task automatic axi_write_id(input logic [11:0] id, input logic [20:0] addr, input logic [31:0] data);
        @(negedge clk_sys);
        s_axi_awid    = id;
        s_axi_awaddr  = addr;
        s_axi_awlen   = 4'd0;
        s_axi_awvalid = 1'b1;
        do @(posedge clk_sys); while (!s_axi_awready);
        @(negedge clk_sys);
        s_axi_awvalid = 1'b0;
        s_axi_wdata   = data;
        s_axi_wstrb   = 4'hF;
        s_axi_wlast   = 1'b1;
        s_axi_wvalid  = 1'b1;
        s_axi_bready  = 1'b1;
        do @(posedge clk_sys); while (!s_axi_wready);
        @(negedge clk_sys);
        s_axi_wvalid  = 1'b0;
        s_axi_wlast   = 1'b0;
        do @(posedge clk_sys); while (!s_axi_bvalid);
        assert (s_axi_bid == id && s_axi_bresp == 2'b00)
            else $fatal(1, "AXI3 BID/BRESP mismatch: bid=%03x (exp %03x) bresp=%0b", s_axi_bid, id, s_axi_bresp);
        @(negedge clk_sys);
        s_axi_bready  = 1'b0;
    endtask

    task automatic axi_write(input logic [20:0] addr, input logic [31:0] data);
        axi_write_id(12'hA5C, addr, data);
    endtask

    task automatic axi_read_id(input logic [11:0] id, input logic [20:0] addr, output logic [31:0] data);
        @(negedge clk_sys);
        s_axi_arid    = id;
        s_axi_araddr  = addr;
        s_axi_arlen   = 4'd0;
        s_axi_arvalid = 1'b1;
        s_axi_rready  = 1'b1;
        do @(posedge clk_sys); while (!s_axi_arready);
        @(negedge clk_sys);
        s_axi_arvalid = 1'b0;
        do @(posedge clk_sys); while (!s_axi_rvalid);
        assert (s_axi_rid == id && s_axi_rresp == 2'b00 && s_axi_rlast == 1'b1)
            else $fatal(1, "AXI3 RID/RRESP/RLAST mismatch: rid=%03x rresp=%0b rlast=%0b",
                        s_axi_rid, s_axi_rresp, s_axi_rlast);
        data = s_axi_rdata;
        @(negedge clk_sys);
        s_axi_rready  = 1'b0;
    endtask

    task automatic axi_read(input logic [20:0] addr, output logic [31:0] data);
        axi_read_id(12'h3E7, addr, data);
    endtask

    task automatic wait_halted(input int max_wait, output logic [31:0] st);
        int i;
        st = 32'd0;
        for (i = 0; i < max_wait; i++) begin
            axi_read(REG_DBG_STATUS, st);
            if (st[0]) return;
        end
        $fatal(1, "Timed out waiting for HALTED (status=%08x)", st);
    endtask

    task automatic dbg_read_sel(input logic [4:0] sel, output logic [31:0] val);
        logic [31:0] dummy;
        axi_write(REG_DBG_SEL, {27'd0, sel});
        axi_read(REG_DBG_SEL, dummy);
        axi_read(REG_DBG_DATA, val);
    endtask

    // -------------------------------------------------------------------------
    // Main verification sequence
    // -------------------------------------------------------------------------
    initial begin
        logic [31:0] v, st, c0, r0, lo, hi, ex;

        reset     = 1'b1;
        h2f_rst_n = 1'b0;
        run       = 1'b0;
        repeat (5) @(posedge clk_sys);
        h2f_rst_n = 1'b1;
        reset     = 1'b0;
        repeat (3) @(posedge clk_sys);

        // 1. Magic, ABI 1.11, clock rate, RAM size, unmapped OKAY, and AXI3 burst
        axi_read_id(12'h123, REG_MAGIC, v);
        assert (v == 32'h5A34_3836) else $fatal(1, "Bad magic %08x", v);
        axi_read_id(12'h456, REG_ABI, v);
        assert (v == 32'h0001_000B) else $fatal(1, "Bad ABI %08x", v);
        axi_read(REG_CLOCK_HZ, v);
        assert (v == 32'd85_000_000) else $fatal(1, "Bad CLOCK_HZ %0d", v);
        axi_read(REG_SIZE, v);
        assert (v == 32'h0400_0000) else $fatal(1, "Bad REG_SIZE %08x", v);
        axi_read(21'h001000, v);
        assert (v == 32'd0) else $fatal(1, "Unmapped read non-zero: %08x", v);

        // 2-beat AXI3 burst read across REG_MAGIC..REG_ABI
        @(negedge clk_sys);
        s_axi_arid    = 12'h777;
        s_axi_araddr  = REG_MAGIC;
        s_axi_arlen   = 4'd1;
        s_axi_arvalid = 1'b1;
        s_axi_rready  = 1'b1;
        do @(posedge clk_sys); while (!s_axi_arready);
        @(negedge clk_sys);
        s_axi_arvalid = 1'b0;
        do @(posedge clk_sys); while (!s_axi_rvalid);
        assert (s_axi_rdata == 32'h5A34_3836 && !s_axi_rlast && s_axi_rid == 12'h777);
        do @(posedge clk_sys); while (!(s_axi_rvalid && s_axi_rlast));
        assert (s_axi_rdata == 32'h0001_000B && s_axi_rlast && s_axi_rid == 12'h777);
        @(negedge clk_sys);
        s_axi_rready  = 1'b0;

        // 2. Start guest execution with active SDRAM bursts, DDRAM reads, and mgmt pulse
        tb_gen_mem  = 1'b1;
        run         = 1'b1;
        mgmt_active = 1'b1;
        repeat (4) @(posedge clk_sys);
        mgmt_active = 1'b0;
        repeat (20) @(posedge clk_sys);

        // Halt mid-SDRAM/DDRAM/mgmt cooldown and verify clean quiesce before freeze
        axi_write(REG_DBG_CTRL, 32'h1); // CMD_HALT
        wait_halted(200, st);
        assert (st[3] == 1'b1 && st[7:4] == 4'd1 && st[23:16] == 8'd0)
            else $fatal(1, "Bad post-halt status %08x", st);
        c0 = mock_cycles;
        repeat (10) @(posedge clk_sys);
        assert (mock_cycles == c0) else $fatal(1, "clk_cpu ticked while frozen!");

        // 3. Indirect DBG_SEL/DBG_DATA AND SDRAM Port 2 readback while frozen
        dbg_read_sel(5'h00, v);
        assert (v == 32'hCAFE_BABE) else $fatal(1, "DBG_SEL EAX mismatch: %08x", v);
        dbg_read_sel(5'h10, v);
        assert (v == 32'h0020_0000) else $fatal(1, "DBG_SEL CR3 mismatch: %08x", v);
        dbg_read_sel(5'h1a, v);
        assert (v == 32'hEE4F_0000) else $fatal(1, "DBG_SEL SOC_PERIPH mismatch: %08x", v);
        dbg_read_sel(5'h1c, v);
        assert (v == c0) else $fatal(1, "DBG_SEL cycles mismatch: %08x vs %08x", v, c0);

        axi_write(REG_DBG_MEM_ADDR, 32'h0012_3458);
        begin
            int w;
            for (w = 0; w < 50; w++) begin
                axi_read(REG_DBG_MEM_ADDR, v);
                if (v[30] && !v[31]) break;
            end
            assert (v[30] && !v[31]) else $fatal(1, "SDRAM Port 2 read timed out: %08x", v);
            axi_read(REG_DBG_MEM_DATA, v);
            assert (v == (32'hA5A5_0000 ^ 32'h0012_3458))
                else $fatal(1, "SDRAM Port 2 data mismatch: %08x", v);
        end

        // 4. Exact 1-cycle and 5-cycle stepping
        tb_gen_mem = 1'b0;
        if (core_mem0_valid || core_ddram_rd) begin
            axi_write(REG_DBG_STEP_CNT, 32'd20);
            axi_write(REG_DBG_CTRL, 32'h4);
            wait_halted(200, st);
        end
        c0 = mock_cycles;
        axi_write(REG_DBG_STEP_CNT, 32'd1);
        axi_write(REG_DBG_CTRL, 32'h4); // CMD_STEP_CYCLES
        wait_halted(50, st);
        assert (st[7:4] == 4'd2 && mock_cycles == c0 + 32'd1)
            else $fatal(1, "STEP 1 failed: st=%08x dc=%0d", st, mock_cycles - c0);

        c0 = mock_cycles;
        axi_write(REG_DBG_STEP_CNT, 32'd5);
        axi_write(REG_DBG_CTRL, 32'h4);
        wait_halted(50, st);
        assert (st[7:4] == 4'd2 && mock_cycles == c0 + 32'd5)
            else $fatal(1, "STEP 5 failed: st=%08x dc=%0d", st, mock_cycles - c0);

        // 5. STEP_INST: normal retirement AND deadlock timeout
        r0 = mock_issued;
        axi_write(REG_DBG_STEP_CNT, 32'd100);
        axi_write(REG_DBG_CTRL, 32'h8); // CMD_STEP_INST
        wait_halted(100, st);
        assert (st[7:4] == 4'd3 && mock_issued == r0 + 32'd1)
            else $fatal(1, "STEP_INST normal failed: st=%08x r0=%0d r1=%0d", st, r0, mock_issued);

        tb_deadlock = 1'b1;
        r0 = mock_issued;
        axi_write(REG_DBG_STEP_CNT, 32'd12);
        axi_write(REG_DBG_CTRL, 32'h8);
        wait_halted(100, st);
        assert (st[7:4] == 4'd4 && mock_issued == r0)
            else $fatal(1, "STEP_INST timeout failed: st=%08x", st);
        tb_deadlock = 1'b0;

        // 6. BP0 (CS:EIP issue match) and BP1 (wildcard CS + fetch match while stalled)
        axi_write(REG_DBG_BP0_EIP, mock_eip + 32'd16);
        axi_write(REG_DBG_BP0_CTRL, {13'd0, 1'b0, 1'b0, 1'b1, 16'h0008});
        axi_write(REG_DBG_CTRL, 32'h2); // CMD_RESUME
        wait_halted(200, st);
        assert (st[7:4] == 4'd5) else $fatal(1, "BP0 failed: st=%08x", st);
        axi_write(REG_DBG_BP0_CTRL, 32'd0);

        axi_write(REG_DBG_BP1_EIP, mock_eip + 32'h20);
        axi_write(REG_DBG_BP1_CTRL, {13'd0, 1'b1, 1'b1, 1'b1, 16'hFFFF}); // fetch + wildcard
        tb_deadlock = 1'b1; // even if issue is stalled, fetch BP fires!
        axi_write(REG_DBG_CTRL, 32'h2);
        wait_halted(200, st);
        assert (st[7:4] == 4'd6) else $fatal(1, "BP1 fetch/wildcard failed: st=%08x", st);
        tb_deadlock = 1'b0;
        axi_write(REG_DBG_BP1_CTRL, 32'd0);

        // 7. Watchdog with ign_hlt check + stall trip
        axi_write(REG_DBG_WATCHDOG, 32'd20);
        axi_write(REG_DBG_CTRL, 32'h8000_1100); // CFG_WRITE | TRACE_EN | WD_IGN_HLT
        tb_hlt_state = 1'b1;
        axi_write(REG_DBG_CTRL, 32'h2); // CMD_RESUME
        repeat (40) @(posedge clk_sys);
        axi_read(REG_DBG_STATUS, st);
        assert (!st[0]) else $fatal(1, "Watchdog falsely tripped during HLT with ign_hlt=1!");
        tb_hlt_state = 1'b0;
        tb_deadlock  = 1'b1;
        wait_halted(200, st);
        assert (st[7:4] == 4'd7) else $fatal(1, "Watchdog failed to trip on stall: st=%08x", st);
        tb_deadlock = 1'b0;
        axi_write(REG_DBG_WATCHDOG, 32'd0);

        // 8. Exception vector mask (#PF = 14) + triple-fault trigger
        axi_write(REG_DBG_EXC_MASK, 32'h0000_4000);
        axi_write(REG_DBG_CTRL, 32'h8000_0D00); // CFG_WRITE | TRACE_EN | HALT_TRIPLE | HALT_FAULT
        axi_write(REG_DBG_CTRL, 32'h2);
        repeat (4) @(posedge clk_sys);
        // Unmasked #UD (vec 6) must NOT halt
        @(negedge clk_sys);
        tb_inject_vec = 8'd6;
        tb_inject_exc = 1'b1;
        @(negedge clk_sys);
        tb_inject_exc = 1'b0;
        repeat (6) @(posedge clk_sys);
        axi_read(REG_DBG_STATUS, st);
        assert (!st[0]) else $fatal(1, "Unmasked #UD halted CPU!");

        // Masked #PF (vec 14) MUST halt
        @(negedge clk_sys);
        tb_inject_vec = 8'd14;
        tb_inject_exc = 1'b1;
        @(negedge clk_sys);
        tb_inject_exc = 1'b0;
        wait_halted(100, st);
        assert (st[7:4] == 4'd8 && st[15:8] == 8'd14)
            else $fatal(1, "Exception #PF trigger failed: st=%08x", st);

        axi_write(REG_DBG_CTRL, 32'h2);
        repeat (4) @(posedge clk_sys);
        @(negedge clk_sys);
        tb_inject_triple = 1'b1;
        @(negedge clk_sys);
        tb_inject_triple = 1'b0;
        wait_halted(100, st);
        assert (st[7:4] == 4'd9) else $fatal(1, "Triple-fault trigger failed: st=%08x", st);

        // 9. 512x72 M10K trace ring wrap + cycle-trace mode
        axi_write(REG_DBG_CTRL, 32'h8000_0100); // CFG_WRITE | TRACE_EN
        axi_write(REG_DBG_CTRL, 32'h10);        // CMD_TRACE_CLEAR
        axi_write(REG_DBG_CTRL, 32'h2);         // CMD_RESUME
        repeat (2300) @(posedge clk_sys);
        axi_write(REG_DBG_CTRL, 32'h1);         // CMD_HALT
        wait_halted(100, st);
        axi_read(REG_DBG_TRACE_IDX, v);
        assert (v[31] == 1'b1) else $fatal(1, "Trace ring did not wrap: %08x", v);
        begin
            logic [8:0] last_slot;
            last_slot = v[24:16] - 9'd1;
            axi_write(REG_DBG_TRACE_IDX, {23'd0, last_slot});
            axi_read(REG_DBG_TRACE_IDX, v);
            axi_read(REG_DBG_TRACE_LO, lo);
            axi_read(REG_DBG_TRACE_HI, hi);
            axi_read(REG_DBG_TRACE_EX, ex);
            assert (hi[15:0] == 16'h0008 && hi[31] == 1'b0)
                else $fatal(1, "Bad trace entry: lo=%08x hi=%08x ex=%08x", lo, hi, ex);
        end

        axi_write(REG_DBG_CTRL, 32'h8000_0300); // CFG_WRITE | TRACE_EN | TRACE_CYCLE
        axi_write(REG_DBG_CTRL, 32'h10);
        axi_write(REG_DBG_STEP_CNT, 32'd4);
        axi_write(REG_DBG_CTRL, 32'h4);
        wait_halted(100, st);
        axi_read(REG_DBG_TRACE_IDX, v);
        assert (v[24:16] == 9'd4) else $fatal(1, "Cycle-trace expected 4 entries, got %0d", v[24:16]);
        axi_write(REG_DBG_TRACE_IDX, 32'd0);
        axi_read(REG_DBG_TRACE_IDX, v);
        axi_read(REG_DBG_TRACE_HI, hi);
        assert (hi[31] == 1'b1) else $fatal(1, "Cycle-trace missing cyc_flag: hi=%08x", hi);

        // 10. Emergency unfreeze on run=0 (OSD/cold reset safety)
        assert (st[0] == 1'b1 && clk_cpu_ce == 1'b0);
        run = 1'b0;
        repeat (3) @(posedge clk_sys);
        axi_read(REG_DBG_STATUS, st);
        assert (st[0] == 1'b0 && clk_cpu_ce == 1'b1)
            else $fatal(1, "run=0 did not unfreeze clk_cpu: st=%08x ce=%0b", st, clk_cpu_ce);

        $display("PASS tb_hw_debug (all 10 z486 hardware debugger checks passed)");
        $finish;
    end
endmodule
/* verilator lint_on UNUSEDPARAM */
/* verilator lint_on UNUSEDSIGNAL */
/* verilator lint_on PROCASSINIT */
