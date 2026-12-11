`timescale 1ns/1ps

// Always-on cyclonev_clkena hardware debugger for z486_MiSTer (DE10-Nano).
// Runs entirely on ungated clk_sys so ARM Linux (z486-dbg over 0xFF200000) can
// inspect CPU/SoC state, configure hardware breakpoints/watchdogs/fault traps,
// dump the 512x72 M10K trace ring, read guest SDRAM via Port 2, single-step,
// and resume while clk_cpu is cleanly frozen.
//
// SDRAM / DDRAM / HPS quiesce invariant:
// Before clk_cpu_ce drops to 0, mem_gate_allow_q blocks any new SDRAM (mem0,
// mem1) or DDRAM (rd, we) requests and masks fdd/ide requests to hps_ext while
// allowing all already-exposed or in-flight bursts (and any active hps_ext
// mgmt transfer) to finish cleanly. While !run (cold/OSD reset, ioctl download,
// or BIOS boot copy), clk_cpu_ce and mem_gate_allow are forced high.
(* altera_attribute = "-name OPTIMIZATION_TECHNIQUE AREA; -name QII_AUTO_PACKED_REGISTERS NORMAL" *)
module z486_hw_debug #(
    parameter bit     ENABLE_HW_DEBUG  = 1'b1,
    parameter integer TRACE_LOG2_DEPTH = 9,
    parameter [31:0]  CLOCK_RATE_HZ    = 32'd50_000_000
) (
    input  logic        clk,
    input  logic        reset,
    input  logic        run,

    // Board / boot metadata for status registers
    input  logic  [1:0] guest_ram_size_code,
    input  logic  [2:0] boot_stage,
    input  logic        bios_loaded,
    input  logic        first_instruction,
    input  logic  [7:0] post_code,

    // HPS management bus activity & peripheral request masking
    input  logic        mgmt_active,
    input  logic  [7:0] core_mgmt_req,
    output logic  [7:0] bus_mgmt_req,

    // 256-byte (64 x 32-bit word) MMIO register sideband on ungated clk_sys
    input  logic        reg_wr,
    input  logic  [5:0] reg_waddr,
    input  logic [31:0] reg_wdata,
    input  logic  [5:0] reg_raddr,
    output logic [31:0] reg_rdata,

    // Clock gate and platform freeze handshake
    output logic        clk_cpu_ce,
    output logic        dbg_frozen,

    // SDRAM Port 0 (CPU/cache) & Port 1 (DMA) quiesce shim
    input  logic        bus_sdram_busy,
    input  logic        core_mem0_valid,
    output logic        core_mem0_ready,
    input  logic        core_mem0_write,
    input  logic  [7:0] core_mem0_burstcount,
    output logic        bus_mem0_valid,
    input  logic        bus_mem0_ready,
    input  logic        bus_mem0_resp_valid,
    input  logic        bus_mem0_line_resp_valid,

    input  logic        core_mem1_valid,
    output logic        core_mem1_ready,
    input  logic        core_mem1_write,
    input  logic  [7:0] core_mem1_burstcount,
    output logic        bus_mem1_valid,
    input  logic        bus_mem1_ready,
    input  logic        bus_mem1_resp_valid,

    // Auxiliary SDRAM Port 2 read-only inspector (ungated clk_sys)
    output logic        dbg_mem2_valid,
    input  logic        dbg_mem2_ready,
    output logic [31:0] dbg_mem2_addr,
    input  logic [31:0] dbg_mem2_dout,
    input  logic        dbg_mem2_resp_valid,

    // DDRAM (HPS f2sdram Avalon-MM) quiesce shim
    input  logic        core_ddram_rd,
    input  logic        core_ddram_we,
    input  logic  [7:0] core_ddram_burstcnt,
    output logic        core_ddram_busy,
    output logic        bus_ddram_rd,
    output logic        bus_ddram_we,
    input  logic        bus_ddram_busy,
    input  logic        bus_ddram_dout_ready,

    // Read-only CPU debug & retirement/issue tap (from system / z486)
    output logic  [4:0] cpu_dbg_sel,
    input  logic [31:0] cpu_dbg_data,
    input  logic [15:0] cpu_cs,
    input  logic [31:0] cpu_eip,
    input  logic        cpu_issue_valid,
    input  logic [31:0] cpu_issue_eip,
    input  logic [15:0] cpu_issue_cs,
    input  logic [11:0] cpu_uip,
    input  logic        cpu_event_valid,
    input  logic  [7:0] cpu_event_vector,
    input  logic        cpu_exc_valid,
    input  logic  [7:0] cpu_exc_vector,
    input  logic        cpu_halted,
    input  logic        cpu_triple_fault,
    input  logic        cpu_fetch_valid,
    input  logic [31:0] cpu_fetch_eip
);
    localparam integer TRACE_DEPTH = 1 << TRACE_LOG2_DEPTH;
    localparam [6:0]   TRACE_LOG2_U7 = TRACE_LOG2_DEPTH[6:0];

    localparam logic [31:0] Z486_MAGIC      = 32'h5A34_3836; // "Z486"
    localparam logic [31:0] ABI_VERSION_DBG = 32'h0001_000B; // v1.11

    localparam logic [1:0] ST_RUN    = 2'd0;
    localparam logic [1:0] ST_STEP   = 2'd1;
    localparam logic [1:0] ST_DRAIN  = 2'd2;
    localparam logic [1:0] ST_HALTED = 2'd3;

    localparam logic [3:0] REASON_NONE         = 4'd0;
    localparam logic [3:0] REASON_MANUAL       = 4'd1;
    localparam logic [3:0] REASON_STEP_CYC     = 4'd2;
    localparam logic [3:0] REASON_STEP_INST    = 4'd3;
    localparam logic [3:0] REASON_STEP_TIMEOUT = 4'd4;
    localparam logic [3:0] REASON_BP0          = 4'd5;
    localparam logic [3:0] REASON_BP1          = 4'd6;
    localparam logic [3:0] REASON_WATCHDOG     = 4'd7;
    localparam logic [3:0] REASON_FAULT        = 4'd8;
    localparam logic [3:0] REASON_TRIPLE       = 4'd9;

    generate
        if (!ENABLE_HW_DEBUG) begin : gen_disabled
            assign clk_cpu_ce      = 1'b1;
            assign dbg_frozen      = 1'b0;
            assign reg_rdata       = 32'd0;
            assign cpu_dbg_sel     = 5'd0;
            assign bus_mgmt_req    = core_mgmt_req;
            assign bus_mem0_valid  = core_mem0_valid;
            assign core_mem0_ready = bus_mem0_ready;
            assign bus_mem1_valid  = core_mem1_valid;
            assign core_mem1_ready = bus_mem1_ready;
            assign dbg_mem2_valid  = 1'b0;
            assign dbg_mem2_addr   = 32'd0;
            assign bus_ddram_rd    = core_ddram_rd;
            assign bus_ddram_we    = core_ddram_we;
            assign core_ddram_busy = bus_ddram_busy;
        end else begin : gen_enabled
            // -----------------------------------------------------------------
            // Control, configuration, and trigger registers (clk_sys domain)
            // -----------------------------------------------------------------
            logic [1:0]  dbg_state_q;
            logic        clk_cpu_ce_q;
            logic        clk_cpu_ticked_q;
            logic        mem_gate_allow_q;
            logic        run_prev_q;

            logic        cfg_trace_en_q;
            logic        cfg_trace_cycle_q;
            logic        cfg_halt_on_triple_q;
            logic        cfg_halt_on_fault_q;
            logic        cfg_wd_ignore_hlt_q;

            logic [3:0]  halt_reason_q;
            logic [3:0]  pending_reason_q;
            logic [7:0]  last_exc_vec_q;

            logic [4:0]  dbg_sel_q;
            logic [31:0] dbg_data_q;

            logic [19:0] step_cnt_q;
            logic [19:0] step_rem_q;
            logic        step_is_inst_q;
            logic        step_exact_no_mem_q;

            logic [31:0] wd_limit_q;
            logic [31:0] wd_rem_q;

            logic [31:0] bp0_eip_q, bp1_eip_q;
            logic [15:0] bp0_cs_q,  bp1_cs_q;
            logic        bp0_en_q,  bp1_en_q;
            logic        bp0_cs_wild_q, bp1_cs_wild_q;
            logic        bp0_on_fetch_q, bp1_on_fetch_q;

            logic [17:0] exc_mask_q;

            // -----------------------------------------------------------------
            // SDRAM / DDRAM / HPS mgmt quiesce shim and live burst trackers
            // -----------------------------------------------------------------
            logic        mem0_exposed_q;
            logic        mem1_exposed_q;
            logic        ddram_exposed_q;
            logic [3:0]  mem0_rd_rem_q;
            logic [3:0]  mem1_rd_rem_q;
            logic [7:0]  ddram_rd_rem_q;
            logic [3:0]  mgmt_cool_q;

            wire mem0_pass  = mem_gate_allow_q || mem0_exposed_q;
            wire mem1_pass  = mem_gate_allow_q || mem1_exposed_q;
            wire ddram_pass = mem_gate_allow_q || ddram_exposed_q;

            assign bus_mem0_valid  = core_mem0_valid && mem0_pass;
            assign core_mem0_ready = bus_mem0_ready  && mem0_pass;
            assign bus_mem1_valid  = core_mem1_valid && mem1_pass;
            assign core_mem1_ready = bus_mem1_ready  && mem1_pass;

            assign bus_ddram_rd    = core_ddram_rd && ddram_pass;
            assign bus_ddram_we    = core_ddram_we && ddram_pass;
            assign core_ddram_busy = bus_ddram_busy || !ddram_pass;

            assign bus_mgmt_req    = dbg_frozen ? 8'd0 : core_mgmt_req;

            wire mem0_accept  = bus_mem0_valid && bus_mem0_ready;
            wire mem1_accept  = bus_mem1_valid && bus_mem1_ready;
            wire ddram_req    = bus_ddram_rd || bus_ddram_we;
            wire ddram_accept = ddram_req && !bus_ddram_busy;

            wire [3:0] eff_burst0 = (core_mem0_burstcount[3:0] == 4'd0) ? 4'd1 : core_mem0_burstcount[3:0];
            wire [3:0] eff_burst1 = (core_mem1_burstcount[3:0] == 4'd0) ? 4'd1 : core_mem1_burstcount[3:0];
            wire [7:0] eff_ddram_burst = (core_ddram_burstcnt == 8'd0) ? 8'd1 : core_ddram_burstcnt;

            wire mgmt_busy_live = mgmt_active || (mgmt_cool_q != 4'd0);
            wire mem_idle_live  = !mem0_exposed_q && !mem1_exposed_q && !ddram_exposed_q &&
                                  (mem0_rd_rem_q == 4'd0) &&
                                  (mem1_rd_rem_q == 4'd0) &&
                                  (ddram_rd_rem_q == 8'd0);
            wire mem_quiesced   = !mem_gate_allow_q && mem_idle_live;

            always_ff @(posedge clk) begin : mem_tracker_ff
                if (reset) begin
                    mem0_exposed_q  <= 1'b0;
                    mem1_exposed_q  <= 1'b0;
                    ddram_exposed_q <= 1'b0;
                    mem0_rd_rem_q   <= 4'd0;
                    mem1_rd_rem_q   <= 4'd0;
                    ddram_rd_rem_q  <= 8'd0;
                    mgmt_cool_q     <= 4'd0;
                end else begin
                    // Exposed-valid latches ensure VALID/RD/WE never drop mid-handshake.
                    if (bus_mem0_valid && !bus_mem0_ready)
                        mem0_exposed_q <= 1'b1;
                    else if (mem0_accept)
                        mem0_exposed_q <= 1'b0;

                    if (bus_mem1_valid && !bus_mem1_ready)
                        mem1_exposed_q <= 1'b1;
                    else if (mem1_accept)
                        mem1_exposed_q <= 1'b0;

                    if (ddram_req && bus_ddram_busy)
                        ddram_exposed_q <= 1'b1;
                    else if (ddram_accept)
                        ddram_exposed_q <= 1'b0;

                    // Track outstanding read response beats so clk_cpu stays active
                    // through the final resp_valid / dout_ready beat (wide L2 line hits
                    // retire 4 beats in one cycle).
                    begin : mem0_rd_track
                        logic [3:0] mem0_dec;
                        mem0_dec = bus_mem0_line_resp_valid ? 4'd4 : {3'd0, bus_mem0_resp_valid};
                        if (mem0_accept && !core_mem0_write)
                            mem0_rd_rem_q <= mem0_rd_rem_q + eff_burst0 - mem0_dec;
                        else if (mem0_dec != 4'd0)
                            mem0_rd_rem_q <= (mem0_rd_rem_q > mem0_dec) ? (mem0_rd_rem_q - mem0_dec) : 4'd0;
                    end

                    if (mem1_accept && !core_mem1_write)
                        mem1_rd_rem_q <= mem1_rd_rem_q + eff_burst1 - {3'd0, bus_mem1_resp_valid};
                    else if (bus_mem1_resp_valid && (mem1_rd_rem_q != 4'd0))
                        mem1_rd_rem_q <= mem1_rd_rem_q - 4'd1;

                    if (bus_ddram_rd && !bus_ddram_busy)
                        ddram_rd_rem_q <= ddram_rd_rem_q + eff_ddram_burst - {7'd0, bus_ddram_dout_ready};
                    else if (bus_ddram_dout_ready && (ddram_rd_rem_q != 8'd0))
                        ddram_rd_rem_q <= ddram_rd_rem_q - 8'd1;

                    if (mgmt_active)
                        mgmt_cool_q <= 4'd15;
                    else if (mgmt_cool_q != 4'd0)
                        mgmt_cool_q <= mgmt_cool_q - 4'd1;
                end
            end

            // -----------------------------------------------------------------
            // Auxiliary SDRAM Port 2 single-dword reader (for z486-dbg mem/vmem)
            // -----------------------------------------------------------------
            logic        dbg_mem_req_q;
            logic        dbg_mem_busy_q;
            logic        dbg_mem_done_q;
            logic [26:2] dbg_mem_addr_q;
            logic [31:0] dbg_mem_data_q;

            assign dbg_mem2_valid = dbg_mem_req_q;
            assign dbg_mem2_addr  = {5'd0, dbg_mem_addr_q, 2'b00};

            always_ff @(posedge clk) begin : dbg_mem2_ff
                if (reset) begin
                    dbg_mem_req_q  <= 1'b0;
                    dbg_mem_busy_q <= 1'b0;
                    dbg_mem_done_q <= 1'b0;
                    dbg_mem_addr_q <= 25'd0;
                    dbg_mem_data_q <= 32'd0;
                end else begin
                    if (dbg_mem_req_q && dbg_mem2_ready)
                        dbg_mem_req_q <= 1'b0;

                    if (dbg_mem2_resp_valid) begin
                        dbg_mem_data_q <= dbg_mem2_dout;
                        dbg_mem_busy_q <= 1'b0;
                        dbg_mem_done_q <= 1'b1;
                    end

                    if (reg_wr && (reg_waddr == 6'h2D) && !dbg_mem_busy_q) begin
                        dbg_mem_addr_q <= reg_wdata[26:2];
                        dbg_mem_req_q  <= 1'b1;
                        dbg_mem_busy_q <= 1'b1;
                        dbg_mem_done_q <= 1'b0;
                    end
                end
            end

            // -----------------------------------------------------------------
            // Trigger evaluation (qualified by clk_cpu_ticked_q so each CPU
            // clock edge is observed once, never re-firing on frozen state)
            // -----------------------------------------------------------------
            wire [15:0] bp_issue_cs = cpu_issue_valid ? cpu_issue_cs : cpu_cs;

            wire bp0_cs_ok = bp0_cs_wild_q ||
                             ((bp0_on_fetch_q ? cpu_cs : bp_issue_cs) == bp0_cs_q);
            wire bp0_hit   = bp0_en_q && bp0_cs_ok &&
                             (bp0_on_fetch_q ? (cpu_fetch_valid && (cpu_fetch_eip == bp0_eip_q))
                                             : (cpu_issue_valid && (cpu_issue_eip == bp0_eip_q)));

            wire bp1_cs_ok = bp1_cs_wild_q ||
                             ((bp1_on_fetch_q ? cpu_cs : bp_issue_cs) == bp1_cs_q);
            wire bp1_hit   = bp1_en_q && bp1_cs_ok &&
                             (bp1_on_fetch_q ? (cpu_fetch_valid && (cpu_fetch_eip == bp1_eip_q))
                                             : (cpu_issue_valid && (cpu_issue_eip == bp1_eip_q)));

            wire exc_vec_match = cpu_exc_valid && (cpu_exc_vector < 8'd18) &&
                                 exc_mask_q[cpu_exc_vector[4:0]];
            wire exc_hit    = cfg_halt_on_fault_q  && exc_vec_match;
            wire triple_hit = cfg_halt_on_triple_q && cpu_triple_fault;

            wire wd_counting = run && (dbg_state_q == ST_RUN) && clk_cpu_ticked_q &&
                               (wd_limit_q != 32'd0) && !cpu_issue_valid &&
                               !(cfg_wd_ignore_hlt_q && cpu_halted);
            wire wd_trip = wd_counting && (wd_rem_q[31:1] == 31'd0);

            wire cmd_write       = reg_wr && (reg_waddr == 6'h34);
            wire cmd_halt        = cmd_write && reg_wdata[0];
            wire cmd_resume      = cmd_write && reg_wdata[1];
            wire cmd_step_cycles = cmd_write && reg_wdata[2];
            wire cmd_step_inst   = cmd_write && reg_wdata[3];
            wire cmd_trace_clear = cmd_write && reg_wdata[4];
            wire cmd_clr_reason  = cmd_write && reg_wdata[5];
            wire cmd_cfg_write   = cmd_write && reg_wdata[31];

            // -----------------------------------------------------------------
            // 512 x 72-bit Trace Ring Buffer (2 M10Ks on ungated clk_sys)
            // Format: {cycle_delta[7:0], cyc_flag, ev_flag, uip14_or_vec[13:0],
            //          cs[15:0], eip[31:0]}
            // -----------------------------------------------------------------
            (* ramstyle = "M10K" *) logic [71:0] trace_ram [0:TRACE_DEPTH-1];
            logic [TRACE_LOG2_DEPTH-1:0] trace_wr_ptr_q;
            logic [TRACE_LOG2_DEPTH-1:0] trace_rd_idx_q;
            logic                        trace_wrapped_q;
            logic [7:0]                  trace_delta_q;
            logic [71:0]                 trace_rdata_q;

            wire trace_fire = run && clk_cpu_ticked_q && cfg_trace_en_q &&
                              (cfg_trace_cycle_q ? 1'b1 : (cpu_issue_valid || cpu_event_valid));
            wire [31:0] trace_eip_in = cpu_issue_valid ? cpu_issue_eip : cpu_eip;
            wire [15:0] trace_cs_in  = cpu_issue_valid ? cpu_issue_cs  : cpu_cs;
            wire [13:0] trace_uip_in = cpu_event_valid ? {5'd0, cpu_exc_valid, cpu_event_vector}
                                                       : {2'd0, cpu_uip};
            wire [71:0] trace_wdata  = {trace_delta_q, cfg_trace_cycle_q, cpu_event_valid,
                                        trace_uip_in, trace_cs_in, trace_eip_in};

            always_ff @(posedge clk) begin : trace_ram_ff
                if (trace_fire)
                    trace_ram[trace_wr_ptr_q] <= trace_wdata;
                trace_rdata_q <= trace_ram[trace_rd_idx_q];
            end

            // -----------------------------------------------------------------
            // Debugger FSM, register writes, trace pointers, and data capture
            // -----------------------------------------------------------------
            assign clk_cpu_ce  = clk_cpu_ce_q;
            assign dbg_frozen  = (dbg_state_q == ST_HALTED) || (dbg_state_q == ST_DRAIN);
            assign cpu_dbg_sel = dbg_sel_q;

            wire [19:0] step_eff_cycles = (step_cnt_q == 20'd0) ? 20'd1 : step_cnt_q;
            wire        no_mem_waiting  = !core_mem0_valid && !core_mem1_valid &&
                                          !core_ddram_rd && !core_ddram_we;

            always_ff @(posedge clk) begin : dbg_main_ff
                if (reset) begin
                    dbg_state_q          <= ST_RUN;
                    clk_cpu_ce_q         <= 1'b1;
                    clk_cpu_ticked_q     <= 1'b0;
                    mem_gate_allow_q     <= 1'b1;
                    run_prev_q           <= 1'b0;
                    cfg_trace_en_q       <= 1'b1;
                    cfg_trace_cycle_q    <= 1'b0;
                    cfg_halt_on_triple_q <= 1'b0;
                    cfg_halt_on_fault_q  <= 1'b0;
                    cfg_wd_ignore_hlt_q  <= 1'b0;
                    halt_reason_q        <= REASON_NONE;
                    pending_reason_q     <= REASON_NONE;
                    last_exc_vec_q       <= 8'd0;
                    dbg_sel_q            <= 5'd0;
                    dbg_data_q           <= 32'd0;
                    step_cnt_q           <= 20'd1;
                    step_rem_q           <= 20'd0;
                    step_is_inst_q       <= 1'b0;
                    step_exact_no_mem_q  <= 1'b0;
                    wd_limit_q           <= 32'd0;
                    wd_rem_q             <= 32'd0;
                    bp0_eip_q            <= 32'd0;
                    bp0_cs_q             <= 16'd0;
                    bp0_en_q             <= 1'b0;
                    bp0_cs_wild_q        <= 1'b0;
                    bp0_on_fetch_q       <= 1'b0;
                    bp1_eip_q            <= 32'd0;
                    bp1_cs_q             <= 16'd0;
                    bp1_en_q             <= 1'b0;
                    bp1_cs_wild_q        <= 1'b0;
                    bp1_on_fetch_q       <= 1'b0;
                    exc_mask_q           <= 18'd0;
                    trace_wr_ptr_q       <= {TRACE_LOG2_DEPTH{1'b0}};
                    trace_rd_idx_q       <= {TRACE_LOG2_DEPTH{1'b0}};
                    trace_wrapped_q      <= 1'b0;
                    trace_delta_q        <= 8'd0;
                end else begin
                    clk_cpu_ticked_q <= clk_cpu_ce_q;
                    run_prev_q       <= run;
                    dbg_data_q       <= cpu_dbg_data;

                    if (run && clk_cpu_ticked_q && cpu_exc_valid)
                        last_exc_vec_q <= cpu_exc_vector;

                    if (cmd_trace_clear || (run && !run_prev_q)) begin
                        trace_wr_ptr_q  <= {TRACE_LOG2_DEPTH{1'b0}};
                        trace_wrapped_q <= 1'b0;
                        trace_delta_q   <= 8'd0;
                    end else if (trace_fire) begin
                        trace_wr_ptr_q <= trace_wr_ptr_q + {{(TRACE_LOG2_DEPTH-1){1'b0}}, 1'b1};
                        if (trace_wr_ptr_q == {TRACE_LOG2_DEPTH{1'b1}})
                            trace_wrapped_q <= 1'b1;
                        trace_delta_q <= 8'd0;
                    end else if (run && clk_cpu_ticked_q && (trace_delta_q != 8'hFF)) begin
                        trace_delta_q <= trace_delta_q + 8'd1;
                    end

                    if (!run || (dbg_state_q == ST_HALTED) || (wd_limit_q == 32'd0) ||
                        cmd_resume || cmd_clr_reason || (clk_cpu_ticked_q && cpu_issue_valid)) begin
                        wd_rem_q <= wd_limit_q;
                    end else if (wd_counting && (wd_rem_q != 32'd0)) begin
                        wd_rem_q <= wd_rem_q - 32'd1;
                    end

                    if (cmd_cfg_write) begin
                        cfg_trace_en_q       <= reg_wdata[8];
                        cfg_trace_cycle_q    <= reg_wdata[9];
                        cfg_halt_on_triple_q <= reg_wdata[10];
                        cfg_halt_on_fault_q  <= reg_wdata[11];
                        cfg_wd_ignore_hlt_q  <= reg_wdata[12];
                    end
                    if (cmd_clr_reason)
                        halt_reason_q <= REASON_NONE;

                    if (reg_wr) begin
                        case (reg_waddr)
                            6'h28: trace_rd_idx_q <= reg_wdata[TRACE_LOG2_DEPTH-1:0];
                            6'h36: dbg_sel_q      <= reg_wdata[4:0];
                            6'h38: step_cnt_q     <= (|reg_wdata[31:20]) ? 20'hF_FFFF : reg_wdata[19:0];
                            6'h39: begin
                                wd_limit_q <= reg_wdata;
                                wd_rem_q   <= reg_wdata;
                            end
                            6'h3A: bp0_eip_q <= reg_wdata;
                            6'h3B: begin
                                bp0_cs_q       <= reg_wdata[15:0];
                                bp0_en_q       <= reg_wdata[16];
                                bp0_cs_wild_q  <= reg_wdata[17];
                                bp0_on_fetch_q <= reg_wdata[18];
                            end
                            6'h3C: bp1_eip_q <= reg_wdata;
                            6'h3D: begin
                                bp1_cs_q       <= reg_wdata[15:0];
                                bp1_en_q       <= reg_wdata[16];
                                bp1_cs_wild_q  <= reg_wdata[17];
                                bp1_on_fetch_q <= reg_wdata[18];
                            end
                            6'h3E: exc_mask_q <= reg_wdata[17:0];
                            default: ;
                        endcase
                    end

                    // Emergency unfreeze during cold/OSD reset, ioctl load, or BIOS copy.
                    if (!run) begin
                        dbg_state_q         <= ST_RUN;
                        clk_cpu_ce_q        <= 1'b1;
                        mem_gate_allow_q    <= 1'b1;
                        step_rem_q          <= 20'd0;
                        step_is_inst_q      <= 1'b0;
                        step_exact_no_mem_q <= 1'b0;
                        if (run_prev_q) begin
                            halt_reason_q    <= REASON_NONE;
                            pending_reason_q <= REASON_NONE;
                        end
                    end else begin
                        case (dbg_state_q)
                            ST_RUN: begin
                                clk_cpu_ce_q     <= 1'b1;
                                mem_gate_allow_q <= 1'b1;
                                if (cmd_halt) begin
                                    dbg_state_q      <= ST_DRAIN;
                                    mem_gate_allow_q <= 1'b0;
                                    pending_reason_q <= REASON_MANUAL;
                                end else if (clk_cpu_ticked_q && triple_hit) begin
                                    dbg_state_q      <= ST_DRAIN;
                                    mem_gate_allow_q <= 1'b0;
                                    pending_reason_q <= REASON_TRIPLE;
                                end else if (clk_cpu_ticked_q && exc_hit) begin
                                    dbg_state_q      <= ST_DRAIN;
                                    mem_gate_allow_q <= 1'b0;
                                    pending_reason_q <= REASON_FAULT;
                                end else if (clk_cpu_ticked_q && bp0_hit) begin
                                    dbg_state_q      <= ST_DRAIN;
                                    mem_gate_allow_q <= 1'b0;
                                    pending_reason_q <= REASON_BP0;
                                end else if (clk_cpu_ticked_q && bp1_hit) begin
                                    dbg_state_q      <= ST_DRAIN;
                                    mem_gate_allow_q <= 1'b0;
                                    pending_reason_q <= REASON_BP1;
                                end else if (wd_trip) begin
                                    dbg_state_q      <= ST_DRAIN;
                                    mem_gate_allow_q <= 1'b0;
                                    pending_reason_q <= REASON_WATCHDOG;
                                end
                            end

                            ST_STEP: begin
                                if (cmd_resume) begin
                                    dbg_state_q         <= ST_RUN;
                                    clk_cpu_ce_q        <= 1'b1;
                                    mem_gate_allow_q    <= 1'b1;
                                    step_rem_q          <= 20'd0;
                                    step_exact_no_mem_q <= 1'b0;
                                    halt_reason_q       <= REASON_NONE;
                                end else if (cmd_halt) begin
                                    dbg_state_q         <= ST_DRAIN;
                                    mem_gate_allow_q    <= 1'b0;
                                    step_exact_no_mem_q <= 1'b0;
                                    pending_reason_q    <= REASON_MANUAL;
                                end else if (!step_is_inst_q) begin
                                    if (step_rem_q[19:1] == 19'd0) begin
                                        step_rem_q          <= 20'd0;
                                        step_exact_no_mem_q <= 1'b0;
                                        if (step_exact_no_mem_q || (mem_quiesced && !mgmt_busy_live)) begin
                                            dbg_state_q      <= ST_HALTED;
                                            clk_cpu_ce_q     <= 1'b0;
                                            mem_gate_allow_q <= 1'b0;
                                            halt_reason_q    <= REASON_STEP_CYC;
                                        end else begin
                                            dbg_state_q      <= ST_DRAIN;
                                            mem_gate_allow_q <= 1'b0;
                                            pending_reason_q <= REASON_STEP_CYC;
                                        end
                                    end else begin
                                        step_rem_q <= step_rem_q - 20'd1;
                                        if (step_rem_q == 20'd2)
                                            mem_gate_allow_q <= 1'b0;
                                    end
                                end else begin
                                    if (clk_cpu_ticked_q && cpu_issue_valid) begin
                                        dbg_state_q      <= ST_DRAIN;
                                        mem_gate_allow_q <= 1'b0;
                                        pending_reason_q <= REASON_STEP_INST;
                                    end else if (clk_cpu_ticked_q && triple_hit) begin
                                        dbg_state_q      <= ST_DRAIN;
                                        mem_gate_allow_q <= 1'b0;
                                        pending_reason_q <= REASON_TRIPLE;
                                    end else if (clk_cpu_ticked_q && exc_hit) begin
                                        dbg_state_q      <= ST_DRAIN;
                                        mem_gate_allow_q <= 1'b0;
                                        pending_reason_q <= REASON_FAULT;
                                    end else if (step_rem_q[19:1] == 19'd0) begin
                                        dbg_state_q      <= ST_DRAIN;
                                        mem_gate_allow_q <= 1'b0;
                                        step_rem_q       <= 20'd0;
                                        pending_reason_q <= REASON_STEP_TIMEOUT;
                                    end else begin
                                        step_rem_q <= step_rem_q - 20'd1;
                                    end
                                end
                            end

                            ST_DRAIN: begin
                                mem_gate_allow_q <= 1'b0;
                                if (cmd_resume) begin
                                    dbg_state_q      <= ST_RUN;
                                    clk_cpu_ce_q     <= 1'b1;
                                    mem_gate_allow_q <= 1'b1;
                                    halt_reason_q    <= REASON_NONE;
                                end else if (mem_quiesced && !mgmt_busy_live) begin
                                    dbg_state_q   <= ST_HALTED;
                                    clk_cpu_ce_q  <= 1'b0;
                                    halt_reason_q <= pending_reason_q;
                                end else begin
                                    clk_cpu_ce_q <= 1'b1;
                                end
                            end

                            ST_HALTED: begin
                                if (cmd_resume) begin
                                    dbg_state_q         <= ST_RUN;
                                    clk_cpu_ce_q        <= 1'b1;
                                    mem_gate_allow_q    <= 1'b1;
                                    step_exact_no_mem_q <= 1'b0;
                                    halt_reason_q       <= REASON_NONE;
                                end else if (cmd_step_cycles) begin
                                    dbg_state_q    <= ST_STEP;
                                    clk_cpu_ce_q   <= 1'b1;
                                    step_rem_q     <= step_eff_cycles;
                                    step_is_inst_q <= 1'b0;
                                    halt_reason_q  <= REASON_NONE;
                                    if ((step_eff_cycles == 20'd1) && no_mem_waiting && !mgmt_busy_live) begin
                                        mem_gate_allow_q    <= 1'b0;
                                        step_exact_no_mem_q <= 1'b1;
                                    end else begin
                                        mem_gate_allow_q    <= 1'b1;
                                        step_exact_no_mem_q <= 1'b0;
                                    end
                                end else if (cmd_step_inst) begin
                                    dbg_state_q         <= ST_STEP;
                                    clk_cpu_ce_q        <= 1'b1;
                                    mem_gate_allow_q    <= 1'b1;
                                    step_rem_q          <= (step_cnt_q == 20'd0) ? 20'd65536 : step_cnt_q;
                                    step_is_inst_q      <= 1'b1;
                                    step_exact_no_mem_q <= 1'b0;
                                    halt_reason_q       <= REASON_NONE;
                                end else begin
                                    clk_cpu_ce_q     <= 1'b0;
                                    mem_gate_allow_q <= 1'b0;
                                end
                            end

                            default: begin
                                dbg_state_q      <= ST_RUN;
                                clk_cpu_ce_q     <= 1'b1;
                                mem_gate_allow_q <= 1'b1;
                            end
                        endcase
                    end
                end
            end

            // -----------------------------------------------------------------
            // 256-byte MMIO register readback mux
            // -----------------------------------------------------------------
            wire [31:0] guest_ram_bytes = (guest_ram_size_code == 2'd0) ? 32'h0100_0000 :
                                          (guest_ram_size_code == 2'd1) ? 32'h0200_0000 :
                                          (guest_ram_size_code == 2'd2) ? 32'h0400_0000 :
                                                                          32'h0800_0000;
            wire [3:0] sdram_inflight4  = mem0_rd_rem_q | mem1_rd_rem_q |
                                          {3'd0, mem0_exposed_q | mem1_exposed_q};
            wire [3:0] ddram_inflight4  = (|ddram_rd_rem_q[7:4]) ? 4'hF :
                                          (ddram_rd_rem_q[3:0] | {3'd0, ddram_exposed_q});
            wire [9:0] trace_wr_ptr10   = {{(10-TRACE_LOG2_DEPTH){1'b0}}, trace_wr_ptr_q};
            wire [9:0] trace_rd_idx10   = {{(10-TRACE_LOG2_DEPTH){1'b0}}, trace_rd_idx_q};

            always_comb begin : dbg_reg_read_mux
                case (reg_raddr)
                    6'h00: reg_rdata = Z486_MAGIC;
                    6'h01: reg_rdata = ABI_VERSION_DBG;
                    6'h02: reg_rdata = {30'd0, dbg_frozen, run};
                    6'h09,
                    6'h1F: reg_rdata = guest_ram_bytes;
                    6'h0A: reg_rdata = {16'd0, post_code, 3'd0,
                                        first_instruction, bios_loaded, boot_stage};
                    6'h0B: reg_rdata = {16'd0, cpu_cs};
                    6'h0C: reg_rdata = cpu_eip;

                    6'h28: reg_rdata = {trace_wrapped_q, 5'd0, trace_wr_ptr10,
                                        6'd0, trace_rd_idx10};
                    6'h29: reg_rdata = trace_rdata_q[31:0];
                    6'h2A: reg_rdata = trace_rdata_q[63:32];
                    6'h2B: reg_rdata = {24'd0, trace_rdata_q[71:64]};

                    6'h2C: reg_rdata = {14'd0, dbg_mem_done_q, dbg_mem_busy_q,
                                        ddram_inflight4, mem1_rd_rem_q, mem0_rd_rem_q,
                                        mgmt_busy_live, bus_ddram_busy, bus_sdram_busy, mem_idle_live};
                    6'h2D: reg_rdata = {dbg_mem_busy_q, dbg_mem_done_q, 3'd0, dbg_mem_addr_q, 2'b00};
                    6'h2E: reg_rdata = dbg_mem_data_q;
                    6'h32: reg_rdata = CLOCK_RATE_HZ;

                    6'h34: reg_rdata = {19'd0, cfg_wd_ignore_hlt_q, cfg_halt_on_fault_q,
                                        cfg_halt_on_triple_q, cfg_trace_cycle_q,
                                        cfg_trace_en_q, 8'd0};
                    6'h35: reg_rdata = {TRACE_LOG2_U7, 1'b1,
                                        ddram_inflight4, sdram_inflight4,
                                        last_exc_vec_q, halt_reason_q,
                                        mem_idle_live,
                                        (dbg_state_q == ST_STEP),
                                        (dbg_state_q == ST_DRAIN),
                                        (dbg_state_q == ST_HALTED)};
                    6'h36: reg_rdata = {27'd0, dbg_sel_q};
                    6'h37: reg_rdata = dbg_data_q;
                    6'h38: reg_rdata = {12'd0, (dbg_state_q == ST_STEP) ? step_rem_q : step_cnt_q};
                    6'h39: reg_rdata = wd_limit_q;
                    6'h3A: reg_rdata = bp0_eip_q;
                    6'h3B: reg_rdata = {13'd0, bp0_on_fetch_q, bp0_cs_wild_q, bp0_en_q, bp0_cs_q};
                    6'h3C: reg_rdata = bp1_eip_q;
                    6'h3D: reg_rdata = {13'd0, bp1_on_fetch_q, bp1_cs_wild_q, bp1_en_q, bp1_cs_q};
                    6'h3E: reg_rdata = {14'd0, exc_mask_q};
                    6'h3F: reg_rdata = wd_rem_q;
                    default: reg_rdata = 32'd0;
                endcase
            end

            /* verilator lint_off UNUSEDSIGNAL */
            wire _unused_burst_hi = &{1'b0, core_mem0_burstcount[7:4], core_mem1_burstcount[7:4]};
            /* verilator lint_on UNUSEDSIGNAL */
        end
    endgenerate
endmodule

// AXI3 slave bridge for Cyclone V's lightweight HPS-to-FPGA aperture (0xFF200000).
// Echoes 12-bit AWID/ARID, drains multi-beat write bursts until WLAST, serves
// multi-beat read bursts up to 16 beats with registered rdata, and returns OKAY
// (0x00000000) on unmapped offsets in the 2 MB window so stray ARM reads never
// bus-fault or hang NIC-301.
/* verilator lint_off DECLFILENAME */
module z486_axi3_lw_bridge #(
    parameter bit ENABLE_HW_DEBUG = 1'b1
) (
    input  logic        clk,
    input  logic        rst_n,

    input  logic [11:0] s_axi_awid,
    input  logic [20:0] s_axi_awaddr,
    input  logic  [3:0] s_axi_awlen,
    input  logic        s_axi_awvalid,
    output logic        s_axi_awready,

    input  logic [31:0] s_axi_wdata,
    input  logic  [3:0] s_axi_wstrb,
    input  logic        s_axi_wlast,
    input  logic        s_axi_wvalid,
    output logic        s_axi_wready,

    output logic [11:0] s_axi_bid,
    output logic  [1:0] s_axi_bresp,
    output logic        s_axi_bvalid,
    input  logic        s_axi_bready,

    input  logic [11:0] s_axi_arid,
    input  logic [20:0] s_axi_araddr,
    input  logic  [3:0] s_axi_arlen,
    input  logic        s_axi_arvalid,
    output logic        s_axi_arready,

    output logic [11:0] s_axi_rid,
    output logic [31:0] s_axi_rdata,
    output logic  [1:0] s_axi_rresp,
    output logic        s_axi_rlast,
    output logic        s_axi_rvalid,
    input  logic        s_axi_rready,

    output logic        reg_wr,
    output logic  [5:0] reg_waddr,
    output logic [31:0] reg_wdata,
    output logic  [5:0] reg_raddr,
    input  logic [31:0] reg_rdata
);
    localparam logic [1:0] WR_IDLE = 2'd0;
    localparam logic [1:0] WR_DATA = 2'd1;
    localparam logic [1:0] WR_RESP = 2'd2;

    localparam logic [1:0] RD_IDLE    = 2'd0;
    localparam logic [1:0] RD_CAPTURE = 2'd1;
    localparam logic [1:0] RD_RESP    = 2'd2;

    logic [1:0]  wr_state_q;
    logic [11:0] awid_q;
    logic  [5:0] aw_waddr_q;
    logic        aw_in_win_q;

    /* verilator lint_off UNUSEDSIGNAL */
    wire _unused_awlen = &{1'b0, s_axi_awlen, s_axi_awaddr[1:0], s_axi_araddr[1:0]};
    /* verilator lint_on UNUSEDSIGNAL */

    logic [1:0]  rd_state_q;
    logic [11:0] arid_q;
    logic        ar_in_win_q;
    logic  [3:0] arlen_q;
    logic [31:0] rdata_q;
    logic  [5:0] raddr_q;

    logic        reg_wr_q;
    logic  [5:0] reg_waddr_q;
    logic [31:0] reg_wdata_q;

    assign s_axi_awready = (wr_state_q == WR_IDLE);
    assign s_axi_wready  = (wr_state_q == WR_DATA);
    assign s_axi_bvalid  = (wr_state_q == WR_RESP);
    assign s_axi_bid     = awid_q;
    assign s_axi_bresp   = 2'b00;

    assign s_axi_arready = (rd_state_q == RD_IDLE);
    assign s_axi_rvalid  = (rd_state_q == RD_RESP);
    assign s_axi_rid     = arid_q;
    assign s_axi_rdata   = rdata_q;
    assign s_axi_rresp   = 2'b00;
    assign s_axi_rlast   = (arlen_q == 4'd0);

    assign reg_wr    = ENABLE_HW_DEBUG ? reg_wr_q    : 1'b0;
    assign reg_waddr = ENABLE_HW_DEBUG ? reg_waddr_q : 6'd0;
    assign reg_wdata = ENABLE_HW_DEBUG ? reg_wdata_q : 32'd0;
    assign reg_raddr = ENABLE_HW_DEBUG ? raddr_q     : 6'd0;

    always_ff @(posedge clk) begin
        reg_wr_q <= 1'b0;
        if (!rst_n) begin
            wr_state_q  <= WR_IDLE;
            awid_q      <= 12'd0;
            aw_waddr_q  <= 6'd0;
            aw_in_win_q <= 1'b0;
            rd_state_q  <= RD_IDLE;
            arid_q      <= 12'd0;
            ar_in_win_q <= 1'b0;
            arlen_q     <= 4'd0;
            rdata_q     <= 32'd0;
            raddr_q     <= 6'd0;
            reg_waddr_q <= 6'd0;
            reg_wdata_q <= 32'd0;
        end else begin
            case (wr_state_q)
                WR_IDLE: begin
                    if (s_axi_awvalid) begin
                        awid_q      <= s_axi_awid;
                        aw_waddr_q  <= s_axi_awaddr[7:2];
                        aw_in_win_q <= (s_axi_awaddr[20:8] == 13'd0);
                        wr_state_q  <= WR_DATA;
                    end
                end
                WR_DATA: begin
                    if (s_axi_wvalid) begin
                        if (ENABLE_HW_DEBUG && aw_in_win_q && (|s_axi_wstrb)) begin
                            reg_wr_q    <= 1'b1;
                            reg_waddr_q <= aw_waddr_q;
                            reg_wdata_q <= s_axi_wdata;
                        end
                        aw_in_win_q <= 1'b0;
                        if (s_axi_wlast)
                            wr_state_q <= WR_RESP;
                    end
                end
                WR_RESP: begin
                    if (s_axi_bready)
                        wr_state_q <= WR_IDLE;
                end
                default: wr_state_q <= WR_IDLE;
            endcase

            case (rd_state_q)
                RD_IDLE: begin
                    if (s_axi_arvalid) begin
                        arid_q      <= s_axi_arid;
                        ar_in_win_q <= (s_axi_araddr[20:8] == 13'd0);
                        arlen_q     <= s_axi_arlen;
                        raddr_q     <= s_axi_araddr[7:2];
                        rd_state_q  <= RD_CAPTURE;
                    end
                end
                RD_CAPTURE: begin
                    rdata_q    <= (ENABLE_HW_DEBUG && ar_in_win_q) ? reg_rdata : 32'd0;
                    rd_state_q <= RD_RESP;
                end
                RD_RESP: begin
                    if (s_axi_rready) begin
                        if (arlen_q == 4'd0) begin
                            rd_state_q <= RD_IDLE;
                        end else begin
                            arlen_q <= arlen_q - 4'd1;
                            raddr_q <= raddr_q + 6'd1;
                            if (raddr_q == 6'h3F)
                                ar_in_win_q <= 1'b0;
                            rd_state_q <= RD_CAPTURE;
                        end
                    end
                end
                default: rd_state_q <= RD_IDLE;
            endcase
        end
    end
endmodule
/* verilator lint_on DECLFILENAME */
