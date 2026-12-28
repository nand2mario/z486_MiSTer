`timescale 1ns/1ps
// The NetBridge DDR arbiter in front of ddr3_guest_backend, as in system.sv:
// the NE2000's area (B) and the framebuffer (A) share the backend's fb port
// while the CPU (mem0) and DMA (mem1) use guest RAM. Every master checks its
// reads against its own copy of what it wrote, and each must keep moving.
module tb_netbridge_ddr3_share;
    localparam integer OPS = 4000;
    localparam [28:0] FB_BASE  = 29'h7F08000;
    localparam [28:0] NIC_BASE = 29'h7FE4000;

    logic clk = 0, reset = 1;
    always #5 clk = ~clk;
    integer errors = 0, seed = 7;
    integer cyc = 0, worst_nic = 0;
    always @(posedge clk) cyc <= cyc + 1;

    logic        m0_v = 0, m0_w = 0, m0_rdy, m0_rv, m0_lv;
    logic [31:0] m0_a = 0, m0_d = 0, m0_q;
    logic [127:0] m0_lq;
    logic  [3:0] m0_be = 4'hF;
    logic  [7:0] m0_bc = 1;
    logic        m1_v = 0, m1_w = 0, m1_rdy, m1_rv;
    logic [31:0] m1_a = 0, m1_d = 0, m1_q;

    logic [28:0] a_addr = 0, b_addr = 0, f_addr, d_addr;
    logic        a_rd = 0, a_we = 0, a_busy, a_rv, b_rd = 0, b_we = 0, b_busy, b_rv;
    logic [63:0] a_din = 0, b_din = 0, f_din, f_dout, d_din, d_dout;
    logic  [7:0] f_be, f_bc, d_be, d_bc;
    logic        f_rd, f_we, f_busy, f_rv, d_rd, d_we, d_busy, d_rv;

    netbridge_ddram_arb arb (
        .clk, .reset,
        .a_addr, .a_burstcnt(8'd1), .a_rd, .a_we, .a_din, .a_be(8'hFF), .a_busy, .a_dout_ready(a_rv),
        .b_addr, .b_rd, .b_we, .b_din, .b_be(8'hFF), .b_busy, .b_dout_ready(b_rv),
        .ddr_addr(f_addr), .ddr_burstcnt(f_bc), .ddr_rd(f_rd), .ddr_we(f_we), .ddr_din(f_din),
        .ddr_be(f_be), .ddr_busy(f_busy), .ddr_dout_ready(f_rv));

    ddr3_guest_backend backend (
        .clk, .reset, .busy(),
        .mem0_valid(m0_v), .mem0_ready(m0_rdy), .mem0_write(m0_w), .mem0_addr(m0_a), .mem0_din(m0_d),
        .mem0_dout(m0_q), .mem0_resp_valid(m0_rv), .mem0_line_dout(m0_lq), .mem0_line_resp_valid(m0_lv),
        .mem0_be(m0_be), .mem0_burstcount(m0_bc), .mem0_wrap(1'b1),
        .mem1_valid(m1_v), .mem1_ready(m1_rdy), .mem1_write(m1_w), .mem1_addr(m1_a), .mem1_din(m1_d),
        .mem1_dout(m1_q), .mem1_resp_valid(m1_rv), .mem1_be(4'hF), .mem1_burstcount(8'd1),
        .mem2_valid(1'b0), .mem2_ready(), .mem2_addr(32'd0), .mem2_dout(), .mem2_resp_valid(),
        .fb_ddram_addr(f_addr), .fb_ddram_burstcnt(f_bc), .fb_ddram_busy(f_busy), .fb_ddram_dout(f_dout),
        .fb_ddram_dout_ready(f_rv), .fb_ddram_rd(f_rd), .fb_ddram_din(f_din), .fb_ddram_be(f_be),
        .fb_ddram_we(f_we),
        .ddram_busy(d_busy), .ddram_burstcnt(d_bc), .ddram_addr(d_addr), .ddram_dout(d_dout),
        .ddram_dout_ready(d_rv), .ddram_rd(d_rd), .ddram_din(d_din), .ddram_be(d_be), .ddram_we(d_we));

    ddram_sim #(.MEM_BYTES(1024 * 1024)) ddr (
        .clk, .reset, .addr(d_addr), .burstcnt(d_bc), .busy(d_busy), .dout(d_dout), .dout_ready(d_rv),
        .rd(d_rd), .din(d_din), .be(d_be), .we(d_we));

    logic [63:0] fb_copy [0:255], nic_copy [0:255];
    logic [31:0] cpu_copy [0:1023], dma_copy [0:255];

    task automatic bad(input string who, input [63:0] got, input [63:0] want);
        errors++;
        if (errors < 10) $display("  %s: got %h, want %h", who, got, want);
    endtask

    // NE2000 side: single words, request held until busy is low
    task automatic nic_op(input integer i, input logic w);
        integer t0;
        t0 = cyc;
        b_addr = NIC_BASE + i; b_we = w; b_rd = !w; b_din = {$random(seed), $random(seed)};
        do @(posedge clk); while (b_busy);
        if (w) nic_copy[i] = b_din;
        #1 b_we = 0; b_rd = 0;
        if (!w) begin
            do @(posedge clk); while (!b_rv);
            if (f_dout !== nic_copy[i]) bad("nic", f_dout, nic_copy[i]);
            #1;
        end
        if (cyc - t0 > worst_nic) worst_nic = cyc - t0;
    endtask
    task automatic fb_op(input integer i, input logic w);
        a_addr = FB_BASE + i; a_we = w; a_rd = !w; a_din = {$random(seed), $random(seed)};
        do @(posedge clk); while (a_busy);
        if (w) fb_copy[i] = a_din;
        #1 a_we = 0; a_rd = 0;
        if (!w) begin
            do @(posedge clk); while (!a_rv);
            if (f_dout !== fb_copy[i]) bad("fb", f_dout, fb_copy[i]);
            #1;
        end
    endtask
    task automatic cpu_wr(input integer i);
        m0_a = i * 4; m0_w = 1; m0_d = $random(seed); m0_bc = 1; m0_v = 1;
        do @(posedge clk); while (!m0_rdy);
        cpu_copy[i] = m0_d;
        #1 m0_v = 0;
    endtask
    task automatic cpu_line(input integer i);     // 64-byte line, critical word first
        integer q;
        m0_a = i * 4; m0_w = 0; m0_bc = 16; m0_v = 1;
        do @(posedge clk); while (!m0_rdy);
        #1 m0_v = 0;
        for (integer n = 0; n < 8; n++) begin
            do @(posedge clk); while (!m0_lv);
            q = (i / 16) * 16 + (((i / 2) % 8 + n) % 8) * 2;
            // burst 2 restarts at the line base: critical..7, then 0..critical-1
            if (m0_lq[63:0] !== {cpu_copy[q + 1], cpu_copy[q]})
                bad("cpu line", m0_lq[63:0], {cpu_copy[q + 1], cpu_copy[q]});
        end
        #1;
    endtask
    task automatic dma_op(input integer i, input logic w);
        m1_a = 32'h4000 + i * 4; m1_w = w; m1_d = $random(seed); m1_v = 1;
        do @(posedge clk); while (!m1_rdy);
        if (w) dma_copy[i] = m1_d;
        #1 m1_v = 0;
        if (!w) begin
            do @(posedge clk); while (!m1_rv);
            if (m1_q !== dma_copy[i]) bad("dma", m1_q, dma_copy[i]);
            #1;
        end
    endtask

    integer done = 0;
    initial begin
        repeat (8) @(posedge clk); #1 reset = 0;
        for (integer i = 0; i < 256; i++) begin nic_op(i, 1); fb_op(i, 1); dma_op(i, 1); end
        for (integer i = 0; i < 1024; i++) cpu_wr(i);
        worst_nic = 0;
        fork
            for (integer n = 0; n < OPS; n++) begin
                nic_op($urandom_range(255), $urandom_range(1));
                repeat ($urandom_range(12)) @(posedge clk); #1;
            end
            for (integer n = 0; n < OPS; n++) begin
                fb_op($urandom_range(255), $urandom_range(1));
                if ($urandom_range(3) == 0) begin repeat ($urandom_range(20)) @(posedge clk); #1; end
            end
            for (integer n = 0; n < OPS; n++)     // no gaps: the CPU must not starve anyone
                if ($urandom_range(2) != 0) cpu_wr($urandom_range(1023));
                else cpu_line($urandom_range(1023));
            for (integer n = 0; n < OPS / 4; n++) begin
                dma_op($urandom_range(255), $urandom_range(1));
                repeat ($urandom_range(60)) @(posedge clk); #1;
            end
        join
        if (errors) $display("FAIL tb_netbridge_ddr3_share: %0d errors", errors);
        else $display("PASS tb_netbridge_ddr3_share (slowest NE2000 word %0d cycles)", worst_nic);
        $finish;
    end
    initial begin #20000000 $display("FAIL tb_netbridge_ddr3_share: timeout"); $finish; end
endmodule
