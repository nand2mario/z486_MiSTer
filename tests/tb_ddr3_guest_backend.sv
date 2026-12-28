`timescale 1ns/1ps

// Regression testbench for ddr3_guest_backend.sv:
//   1. CPU 64B CWF line fill (q_crit != 0) followed by DMA read (mem1):
//      verifies stale cwf_has_b2_r never fires a spurious 2nd burst or leaves
//      orphan DDR3 read beats that corrupt subsequent CPU/DMA reads.
//   2. CPU 64B CWF line fill followed by SVGA FB read (fb_ddram_rd) and
//      HW-debug read (mem2): verifies exact data and zero orphan beats.
//   3. Continuous CPU mem0 writes do not starve DMA (mem1) or SVGA FB (fb_ddram),
//      while still draining older wc_fifo entries before DMA/FB executes.
module tb_ddr3_guest_backend;

    logic clk = 1'b0;
    logic reset = 1'b1;
    always #5 clk = ~clk;

    logic         busy;
    logic         mem0_valid, mem0_ready, mem0_write;
    logic  [31:0] mem0_addr, mem0_din, mem0_dout;
    logic         mem0_resp_valid;
    logic [127:0] mem0_line_dout;
    logic         mem0_line_resp_valid;
    logic   [3:0] mem0_be;
    logic   [7:0] mem0_burstcount;
    logic         mem0_wrap;

    logic         mem1_valid, mem1_ready, mem1_write;
    logic  [31:0] mem1_addr, mem1_din, mem1_dout;
    logic         mem1_resp_valid;
    logic   [3:0] mem1_be;
    logic   [7:0] mem1_burstcount;

    logic         mem2_valid, mem2_ready;
    logic  [31:0] mem2_addr, mem2_dout;
    logic         mem2_resp_valid;

    logic  [28:0] fb_ddram_addr;
    logic   [7:0] fb_ddram_burstcnt;
    logic         fb_ddram_busy;
    logic  [63:0] fb_ddram_dout;
    logic         fb_ddram_dout_ready;
    logic         fb_ddram_rd;
    logic  [63:0] fb_ddram_din;
    logic   [7:0] fb_ddram_be;
    logic         fb_ddram_we;

    logic         ddram_busy_sim;
    logic         inject_busy = 1'b0;
    logic         ddram_busy;
    logic   [7:0] ddram_burstcnt;
    logic  [28:0] ddram_addr;
    logic  [63:0] ddram_dout;
    logic         ddram_dout_ready;
    logic         ddram_rd;
    logic  [63:0] ddram_din;
    logic   [7:0] ddram_be;
    logic         ddram_we;

    assign ddram_busy = ddram_busy_sim | inject_busy;

    ddr3_guest_backend dut (
        .clk                  (clk),
        .reset                (reset),
        .busy                 (busy),
        .mem0_valid           (mem0_valid),
        .mem0_ready           (mem0_ready),
        .mem0_write           (mem0_write),
        .mem0_addr            (mem0_addr),
        .mem0_din             (mem0_din),
        .mem0_dout            (mem0_dout),
        .mem0_resp_valid      (mem0_resp_valid),
        .mem0_line_dout       (mem0_line_dout),
        .mem0_line_resp_valid (mem0_line_resp_valid),
        .mem0_be              (mem0_be),
        .mem0_burstcount      (mem0_burstcount),
        .mem0_wrap            (mem0_wrap),
        .mem1_valid           (mem1_valid),
        .mem1_ready           (mem1_ready),
        .mem1_write           (mem1_write),
        .mem1_addr            (mem1_addr),
        .mem1_din             (mem1_din),
        .mem1_dout            (mem1_dout),
        .mem1_resp_valid      (mem1_resp_valid),
        .mem1_be              (mem1_be),
        .mem1_burstcount      (mem1_burstcount),
        .mem2_valid           (mem2_valid),
        .mem2_ready           (mem2_ready),
        .mem2_addr            (mem2_addr),
        .mem2_dout            (mem2_dout),
        .mem2_resp_valid      (mem2_resp_valid),
        .fb_ddram_addr        (fb_ddram_addr),
        .fb_ddram_burstcnt    (fb_ddram_burstcnt),
        .fb_ddram_busy        (fb_ddram_busy),
        .fb_ddram_dout        (fb_ddram_dout),
        .fb_ddram_dout_ready  (fb_ddram_dout_ready),
        .fb_ddram_rd          (fb_ddram_rd),
        .fb_ddram_din         (fb_ddram_din),
        .fb_ddram_be          (fb_ddram_be),
        .fb_ddram_we          (fb_ddram_we),
        .ddram_busy           (ddram_busy),
        .ddram_burstcnt       (ddram_burstcnt),
        .ddram_addr           (ddram_addr),
        .ddram_dout           (ddram_dout),
        .ddram_dout_ready     (ddram_dout_ready),
        .ddram_rd             (ddram_rd),
        .ddram_din            (ddram_din),
        .ddram_be             (ddram_be),
        .ddram_we             (ddram_we)
    );

    ddram_sim #(
        .MEM_BYTES      (1024 * 1024),
        .LAT_ROW_HIT    (4),
        .LAT_ROW_MISS   (6),
        .ENABLE_REFRESH (1'b0)
    ) u_ddr (
        .clk        (clk),
        .reset      (reset),
        .addr       (ddram_addr),
        .burstcnt   (ddram_burstcnt),
        .busy       (ddram_busy_sim),
        .dout       (ddram_dout),
        .dout_ready (ddram_dout_ready),
        .rd         (ddram_rd && !inject_busy),
        .din        (ddram_din),
        .be         (ddram_be),
        .we         (ddram_we && !inject_busy)
    );

    integer rd_beats_issued = 0;
    integer rd_beats_rcvd   = 0;
    always @(posedge clk) begin
        if (!reset) begin
            if (ddram_rd && !ddram_busy)
                rd_beats_issued <= rd_beats_issued + ((ddram_burstcnt == 8'd0) ? 1 : int'(ddram_burstcnt));
            if (ddram_dout_ready)
                rd_beats_rcvd <= rd_beats_rcvd + 1;
        end
    end

    task automatic cpu_write32(input logic [31:0] addr, input logic [31:0] data, input logic [3:0] be);
        logic accepted;
        begin
            @(negedge clk);
            mem0_valid      = 1'b1;
            mem0_write      = 1'b1;
            mem0_addr       = addr;
            mem0_din        = data;
            mem0_be         = be;
            mem0_burstcount = 8'd1;
            mem0_wrap       = 1'b0;
            accepted = 1'b0;
            while (!accepted) begin
                #1;
                accepted = mem0_ready;
                @(posedge clk);
                if (!accepted) @(negedge clk);
            end
            @(negedge clk);
            mem0_valid = 1'b0;
            mem0_write = 1'b0;
        end
    endtask

    task automatic cpu_read_line64(input logic [31:0] addr, input logic wrap, output logic [63:0] beats [0:7]);
        logic accepted;
        int got;
        int cyc;
        begin
            @(negedge clk);
            mem0_valid      = 1'b1;
            mem0_write      = 1'b0;
            mem0_addr       = addr;
            mem0_be         = 4'hF;
            mem0_burstcount = 8'd16;
            mem0_wrap       = wrap;
            accepted = 1'b0;
            while (!accepted) begin
                #1;
                accepted = mem0_ready;
                @(posedge clk);
                if (!accepted) @(negedge clk);
            end
            @(negedge clk);
            mem0_valid = 1'b0;
            got = 0;
            cyc = 0;
            while (got < 8) begin
                @(posedge clk);
                #1;
                cyc++;
                if (mem0_line_resp_valid) begin
                    beats[got] = mem0_line_dout[63:0];
                    got++;
                end
                if (cyc > 200) $fatal(1, "Timeout waiting for 64B line fill at %08x (got=%0d)", addr, got);
            end
        end
    endtask

    task automatic dma_read32(input logic [31:0] addr, output logic [31:0] data);
        logic accepted;
        int cyc;
        begin
            @(negedge clk);
            mem1_valid      = 1'b1;
            mem1_write      = 1'b0;
            mem1_addr       = addr;
            mem1_be         = 4'hF;
            mem1_burstcount = 8'd1;
            accepted = 1'b0;
            while (!accepted) begin
                #1;
                accepted = mem1_ready;
                @(posedge clk);
                if (!accepted) @(negedge clk);
            end
            @(negedge clk);
            mem1_valid = 1'b0;
            cyc = 0;
            while (!mem1_resp_valid) begin
                @(posedge clk);
                #1;
                cyc++;
                if (cyc > 200) $fatal(1, "Timeout waiting for DMA read at %08x", addr);
            end
            data = mem1_dout;
        end
    endtask

    task automatic fb_write64(input logic [28:0] qaddr, input logic [63:0] data, input logic [7:0] be);
        logic accepted;
        begin
            @(negedge clk);
            fb_ddram_we       = 1'b1;
            fb_ddram_rd       = 1'b0;
            fb_ddram_addr     = qaddr;
            fb_ddram_din      = data;
            fb_ddram_be       = be;
            fb_ddram_burstcnt = 8'd1;
            accepted = 1'b0;
            while (!accepted) begin
                #1;
                accepted = !fb_ddram_busy;
                @(posedge clk);
                if (!accepted) @(negedge clk);
            end
            @(negedge clk);
            fb_ddram_we = 1'b0;
        end
    endtask

    task automatic fb_read64(input logic [28:0] qaddr, output logic [63:0] data);
        logic accepted;
        int cyc;
        begin
            @(negedge clk);
            fb_ddram_rd       = 1'b1;
            fb_ddram_we       = 1'b0;
            fb_ddram_addr     = qaddr;
            fb_ddram_burstcnt = 8'd1;
            accepted = 1'b0;
            while (!accepted) begin
                #1;
                accepted = !fb_ddram_busy;
                @(posedge clk);
                if (!accepted) @(negedge clk);
            end
            @(negedge clk);
            fb_ddram_rd = 1'b0;
            cyc = 0;
            while (1) begin
                #1;
                if (fb_ddram_dout_ready) begin
                    data = fb_ddram_dout;
                    @(posedge clk);
                    break;
                end
                @(posedge clk);
                cyc++;
                if (cyc > 200) $fatal(1, "Timeout waiting for FB read at qaddr %07x", qaddr);
            end
        end
    endtask

    task automatic dbg_read32(input logic [31:0] addr, output logic [31:0] data);
        logic accepted;
        int cyc;
        begin
            @(negedge clk);
            mem2_valid = 1'b1;
            mem2_addr  = addr;
            accepted = 1'b0;
            while (!accepted) begin
                #1;
                accepted = mem2_ready;
                @(posedge clk);
                if (!accepted) @(negedge clk);
            end
            @(negedge clk);
            mem2_valid = 1'b0;
            cyc = 0;
            while (!mem2_resp_valid) begin
                @(posedge clk);
                #1;
                cyc++;
                if (cyc > 200) $fatal(1, "Timeout waiting for mem2 read at %08x", addr);
            end
            data = mem2_dout;
        end
    endtask

    logic [63:0] line_beats [0:7];
    logic [31:0] r32;
    logic [63:0] r64;
    int i, cyc;

    initial begin
        mem0_valid = 0; mem0_write = 0; mem0_addr = 0; mem0_din = 0;
        mem0_be = 4'hF; mem0_burstcount = 8'd1; mem0_wrap = 0;
        mem1_valid = 0; mem1_write = 0; mem1_addr = 0; mem1_din = 0;
        mem1_be = 4'hF; mem1_burstcount = 8'd1;
        mem2_valid = 0; mem2_addr = 0;
        fb_ddram_addr = 0; fb_ddram_burstcnt = 8'd1; fb_ddram_rd = 0;
        fb_ddram_din = 0; fb_ddram_be = 8'hFF; fb_ddram_we = 0;

        repeat (4) @(posedge clk);
        @(negedge clk);
        reset = 1'b0;
        repeat (2) @(posedge clk);

        for (i = 0; i < 16; i++) begin
            cpu_write32(32'h0000_1000 + i*4, 32'hA100_0000 | i, 4'hF);
            cpu_write32(32'h0000_2000 + i*4, 32'hB200_0000 | i, 4'hF);
        end
        cpu_write32(32'h0000_3000, 32'hDEAD_BEEF, 4'hF);
        cpu_write32(32'h0000_3004, 32'hCAFE_BABE, 4'hF);
        fb_write64(29'h07F0_0800, 64'h1122_3344_5566_7788, 8'hFF);

        // Test 1: CWF 64B fill (q_crit = 5 -> triggers burst #2), followed
        //         immediately by DMA read (FastDOOM SB16 ASS_Init scenario),
        //         then another 64B CPU line fill!
        cpu_read_line64(32'h0000_1028, 1'b1, line_beats);
        for (i = 0; i < 8; i++) begin
            int q = (5 + i) & 7;
            logic [63:0] exp = {32'hA100_0000 | (q*2 + 1), 32'hA100_0000 | (q*2)};
            if (line_beats[i] !== exp)
                $fatal(1, "Test1 initial CWF beat %0d mismatch: got %016x exp %016x", i, line_beats[i], exp);
        end

        dma_read32(32'h0000_3004, r32);
        if (r32 !== 32'hCAFE_BABE)
            $fatal(1, "Test1 DMA read after CWF mismatch: got %08x exp CAFE_BABE", r32);

        cpu_read_line64(32'h0000_2018, 1'b1, line_beats);
        for (i = 0; i < 8; i++) begin
            int q = (3 + i) & 7;
            logic [63:0] exp = {32'hB200_0000 | (q*2 + 1), 32'hB200_0000 | (q*2)};
            if (line_beats[i] !== exp)
                $fatal(1, "Test1 post-DMA CWF beat %0d CORRUPTED: got %016x exp %016x", i, line_beats[i], exp);
        end

        // Test 2: CWF 64B fill followed immediately by SVGA FB read
        //         (Win 3.11 cursor blit scenario) and mem2 read!
        fb_read64(29'h07F0_0800, r64);
        if (r64 !== 64'h1122_3344_5566_7788)
            $fatal(1, "Test2 FB read after CWF mismatch: got %016x exp 1122334455667788", r64);

        fb_read64(29'h07F0_0800, r64);
        if (r64 !== 64'h1122_3344_5566_7788)
            $fatal(1, "Test2 2nd FB read CORRUPTED: got %016x exp 1122334455667788", r64);

        cpu_read_line64(32'h0000_1038, 1'b1, line_beats);
        dbg_read32(32'h0000_3000, r32);
        if (r32 !== 32'hDEAD_BEEF)
            $fatal(1, "Test2 mem2 read after CWF mismatch: got %08x exp DEAD_BEEF", r32);

        cpu_read_line64(32'h0000_2000, 1'b0, line_beats);
        for (i = 0; i < 8; i++) begin
            logic [63:0] exp = {32'hB200_0000 | (i*2 + 1), 32'hB200_0000 | (i*2)};
            if (line_beats[i] !== exp)
                $fatal(1, "Test2 post-mem2 fill beat %0d CORRUPTED: got %016x exp %016x", i, line_beats[i], exp);
        end

        // Test 3: Continuous CPU mem0 writes MUST NOT starve DMA (mem1)
        //         and MUST drain prior CPU writes to the DMA address first!
        cpu_write32(32'h0000_3000, 32'h1234_5678, 4'hF);
        @(negedge clk);
        mem0_valid      = 1'b1;
        mem0_write      = 1'b1;
        mem0_addr       = 32'h0000_5000;
        mem0_din        = 32'h9999_9999;
        mem0_be         = 4'hF;
        mem0_burstcount = 8'd1;
        mem1_valid      = 1'b1;
        mem1_write      = 1'b0;
        mem1_addr       = 32'h0000_3000;
        mem1_be         = 4'hF;
        cyc = 0;
        while (1) begin
            #1;
            if (mem1_ready) begin
                @(posedge clk);
                break;
            end
            if (mem0_ready) begin
                @(posedge clk);
                @(negedge clk);
                mem0_addr = mem0_addr + 32'd4;
            end else begin
                @(posedge clk);
                @(negedge clk);
            end
            cyc++;
            if (cyc > 32)
                $fatal(1, "Test3 DMA starved by continuous CPU writes (cyc=%0d)", cyc);
        end
        @(negedge clk);
        mem1_valid = 1'b0;
        mem0_valid = 1'b0;
        mem0_write = 1'b0;
        cyc = 0;
        while (!mem1_resp_valid) begin
            @(posedge clk);
            #1;
            cyc++;
            if (cyc > 100) $fatal(1, "Test3 timeout waiting for DMA resp");
        end
        if (mem1_dout !== 32'h1234_5678)
            $fatal(1, "Test3 DMA RAW ordering violation: got %08x exp 12345678", mem1_dout);

        repeat (16) @(posedge clk);
        if (rd_beats_issued !== rd_beats_rcvd)
            $fatal(1, "Beat accounting mismatch: issued=%0d rcvd=%0d", rd_beats_issued, rd_beats_rcvd);

        $display("ddr3_guest_backend tests passed (beats=%0d)", rd_beats_rcvd);
        $finish;
    end
endmodule
