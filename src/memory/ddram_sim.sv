// =============================================================================
// ddram_sim.sv - Calibrated DE10-Nano Cyclone V f2sdram 64-bit DDR3 Model
// =============================================================================
// Calibrated directly against 35.ddr_test hardware measurements at 90 MHz:
//   - Row size: 4 KB (512 qwords), 8 banks (addr[11:9] = bank, addr[28:12] = row)
//   - Read latency (first beat): 13 cyc open-row hit (144 ns), 15 cyc row-miss (167 ns)
//   - Periodic DDR3 refresh: every 702 cyc (7.8 us @ 90 MHz) adds ~28 cyc stall (~2% tail)
//   - Burst streaming: 1 x 64-bit beat/cycle back-to-back, 0-cycle split-burst CWF gap
//   - Read command queue: 8 entries (hits 719 MB/s pipelined wire speed)
//   - Write path: 16-entry posted write FIFO, 1 beat/cycle, 0 partial-BE penalty,
//     drains at 1 beat/cycle (row hit) or 1.6 cyc/beat (random row miss)
//   - RAW turnaround: +2 cyc after recent write (same row) / +5 cyc (same bank diff row)
// =============================================================================
module ddram_sim #(
    parameter integer MEM_BYTES    = 128 * 1024 * 1024, // 128 MiB default
    parameter integer LAT_ROW_HIT  = 12,
    parameter integer LAT_ROW_MISS = 14,
    parameter integer REF_PERIOD   = 702,               // 7.8 us @ 90 MHz
    parameter integer REF_PENALTY  = 24,
    parameter bit     ENABLE_REFRESH = 1'b1
) (
    input  logic        clk,
    input  logic        reset,

    input  logic [28:0] addr,          // 64-bit word address (byte_addr >> 3)
    input  logic  [7:0] burstcnt,
    output logic        busy,
    output logic [63:0] dout,
    output logic        dout_ready,
    input  logic        rd,
    input  logic [63:0] din,
    input  logic  [7:0] be,
    input  logic        we
);

    localparam integer MEM_QWORDS = MEM_BYTES / 8;
    localparam integer ADDR_BITS  = $clog2(MEM_QWORDS);

    // Backing storage (mapped modulo MEM_QWORDS; also accessible via DPI/hierarchical load)
    logic [63:0] mem [0:MEM_QWORDS-1];

    // 8-bank open-row tracker (4 KB page = 512 qwords -> addr[8:0] col, [11:9] bank, [28:12] row)
    logic        bank_open [0:7];
    logic [16:0] bank_row  [0:7];
    logic  [7:0] last_wr_age;
    logic  [2:0] last_wr_bank;
    logic [16:0] last_wr_row;

    // Periodic refresh counter
    logic [11:0] ref_cnt;
    logic  [5:0] ref_stall;

    // Read request queue (8 entries)
    typedef struct packed {
        logic        valid;
        logic [28:0] addr;
        logic  [7:0] rem;
        logic  [7:0] delay;
    } rqe_t;

    rqe_t       rq [0:7];
    logic [2:0] rq_head, rq_tail;
    logic [3:0] rq_cnt;

    // Write burst tracking + posted write FIFO occupancy credit model
    logic  [7:0] wr_rem;
    logic [28:0] wr_addr;
    logic  [4:0] wr_fifo_used;
    logic  [2:0] wr_drain_cd;

    assign busy = (rq_cnt >= 4'd8) || (wr_fifo_used >= 5'd16);

    wire rd_fire = rd && !busy;
    wire we_fire = we && !busy;

    function automatic logic [7:0] calc_rd_delay(
        input logic [28:0] a,
        input logic        b_open,
        input logic [16:0] b_row,
        input logic  [7:0] wr_age,
        input logic  [2:0] wr_b,
        input logic [16:0] wr_r,
        input logic  [5:0] r_stall
    );
        logic [7:0] lat;
        logic [2:0] bk;
        logic [16:0] rw;
        bk = a[11:9];
        rw = a[28:12];
        lat = (b_open && (b_row == rw)) ? 8'(LAT_ROW_HIT) : 8'(LAT_ROW_MISS);
        if (wr_age != 8'd0) begin
            if (bk == wr_b && rw != wr_r)
                lat = lat + 8'd5;
            else
                lat = lat + 8'd1;
        end
        lat = lat + {2'b0, r_stall};
        // -2 because rd_fire registers delay, then countdown reaches 0, then dout_ready registers
        calc_rd_delay = (lat > 8'd2) ? (lat - 8'd2) : 8'd0;
    endfunction

    always_ff @(posedge clk) begin
        if (reset) begin
            dout         <= 64'd0;
            dout_ready   <= 1'b0;
            rq_head      <= 3'd0;
            rq_tail      <= 3'd0;
            rq_cnt       <= 4'd0;
            wr_rem       <= 8'd0;
            wr_addr      <= 29'd0;
            wr_fifo_used <= 5'd0;
            wr_drain_cd  <= 3'd0;
            last_wr_age  <= 8'd0;
            last_wr_bank <= 3'd0;
            last_wr_row  <= 17'd0;
            ref_cnt      <= 12'd0;
            ref_stall    <= 6'd0;
            for (int i = 0; i < 8; i++) begin
                rq[i]        <= '0;
                bank_open[i] <= 1'b0;
                bank_row[i]  <= 17'd0;
            end
        end else begin
            logic       pop_rq;
            logic [4:0] next_wf;

            dout_ready <= 1'b0;
            pop_rq      = 1'b0;

            // Periodic refresh generator
            if (ENABLE_REFRESH) begin
                if (ref_stall != 6'd0)
                    ref_stall <= ref_stall - 6'd1;
                if (ref_cnt == 12'(REF_PERIOD - 1)) begin
                    ref_cnt   <= 12'd0;
                    ref_stall <= 6'(REF_PENALTY);
                end else begin
                    ref_cnt <= ref_cnt + 12'd1;
                end
            end

            if (last_wr_age != 8'd0)
                last_wr_age <= last_wr_age - 8'd1;

            // Posted write FIFO drain (1 beat/cyc seq hit, 2 cyc on bank miss)
            next_wf = wr_fifo_used;
            if (wr_drain_cd != 3'd0) begin
                wr_drain_cd <= wr_drain_cd - 3'd1;
            end else if (next_wf != 5'd0 && (ref_stall == 6'd0)) begin
                next_wf = next_wf - 5'd1;
            end

            // Accept write beat
            if (we_fire) begin
                logic [28:0] wa;
                logic [2:0]  wbk;
                logic [16:0] wrw;
                if (wr_rem == 8'd0) begin
                    wa      = addr;
                    wr_addr <= addr + 29'd1;
                    wr_rem  <= (burstcnt > 8'd1) ? (burstcnt - 8'd1) : 8'd0;
                end else begin
                    wa      = wr_addr;
                    wr_addr <= wr_addr + 29'd1;
                    wr_rem  <= wr_rem - 8'd1;
                end
                wbk = wa[11:9];
                wrw = wa[28:12];
                if (!bank_open[wbk] || (bank_row[wbk] != wrw))
                    wr_drain_cd <= 3'd1; // +1 cyc on random write row miss (~1.6 cyc/wr)
                bank_open[wbk] <= 1'b1;
                bank_row[wbk]  <= wrw;
                last_wr_age    <= 8'd8;
                last_wr_bank   <= wbk;
                last_wr_row    <= wrw;
                next_wf         = next_wf + 5'd1;

                for (int b = 0; b < 8; b++) begin
                    if (be[b])
                        mem[wa[ADDR_BITS-1:0]][b*8 +: 8] <= din[b*8 +: 8];
                end
            end
            wr_fifo_used <= next_wf;

            // Countdown read queue delays
            for (int i = 0; i < 8; i++) begin
                if (rq[i].valid && rq[i].delay > 8'd0)
                    rq[i].delay <= rq[i].delay - 8'd1;
            end

            // Emit read beat from head of queue
            if (rq_cnt > 4'd0 && rq[rq_head].valid && rq[rq_head].delay == 8'd0) begin
                dout_ready <= 1'b1;
                dout       <= mem[rq[rq_head].addr[ADDR_BITS-1:0]];
                if (rq[rq_head].rem == 8'd1) begin
                    rq[rq_head].valid <= 1'b0;
                    rq_head <= rq_head + 3'd1;
                    pop_rq   = 1'b1;
                end else begin
                    rq[rq_head].addr <= rq[rq_head].addr + 29'd1;
                    rq[rq_head].rem  <= rq[rq_head].rem - 8'd1;
                end
            end

            // Accept new read burst
            if (rd_fire) begin
                logic [2:0]  rbk;
                logic [16:0] rrw;
                rbk = addr[11:9];
                rrw = addr[28:12];
                rq[rq_tail].valid <= 1'b1;
                rq[rq_tail].addr  <= addr;
                rq[rq_tail].rem   <= (burstcnt == 8'd0) ? 8'd1 : burstcnt;
                rq[rq_tail].delay <= calc_rd_delay(addr, bank_open[rbk], bank_row[rbk],
                                                   last_wr_age, last_wr_bank, last_wr_row, ref_stall);
                rq_tail <= rq_tail + 3'd1;
                bank_open[rbk] <= 1'b1;
                bank_row[rbk]  <= rrw;
            end

            rq_cnt <= rq_cnt + (rd_fire ? 4'd1 : 4'd0) - (pop_rq ? 4'd1 : 4'd0);
        end
    end

endmodule
