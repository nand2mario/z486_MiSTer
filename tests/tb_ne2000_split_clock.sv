`timescale 1ns/1ps
// The NE2000 behind the I/O bus adapter with the 2:1 clock split of system.sv:
// the adapter on clk_soc, the card on clk_sys with its strobes gated by soc_ph.
// Each bus access must reach the card once: 16-bit data port reads and writes
// advance the remote DMA address by one word.
module tb_ne2000_split_clock;
    parameter GATE = 1;             // 0: strobes as they are, to show the failure

    reg clk_sys = 0, clk_soc = 0;
    always #5 begin
        clk_sys = ~clk_sys;
        if (clk_sys) clk_soc = ~clk_soc;
    end
    // as in system.sv
    reg soc_tg = 0, soc_tg_cpu = 0;
    always @(posedge clk_soc) soc_tg <= ~soc_tg;
    always @(posedge clk_sys) soc_tg_cpu <= soc_tg;
    wire soc_ph = GATE ? (soc_tg == soc_tg_cpu) : 1'b1;

    reg         rst = 1;
    reg  [31:2] a = 0;
    reg   [3:0] be = 0;
    reg  [31:0] din = 0;
    reg         rd = 0, wr = 0;
    wire [31:0] dout;
    wire        ready;
    wire [15:0] io_address;
    wire        io_read, io_write;
    wire  [7:0] io_wd, io_rd;

    iobus_adapter #(.CLOCK_RATE_HZ(45_000_000), .SPLIT_SOC_CLK(1'b1)) adapter (
        .clk(clk_soc), .reset_n(!rst), .cpu_addr(a), .cpu_be(be), .cpu_din(din), .cpu_dout(dout),
        .cpu_io_rd(rd), .cpu_io_wr(wr), .cpu_io_ready(ready),
        .io_address(io_address), .io_address_next(), .io_address_load(),
        .io_read(io_read), .io_write(io_write), .io_writedata(io_wd), .io_readdata(io_rd),
        .ide_address(), .ide_read(), .ide_write(), .ide_writedata(), .ide_readdata(32'h0),
        .ide_32(), .ide_hold(1'b0), .vga_wr_pending(1'b0), .direct_readdata(8'hff), .direct_handled(1'b0));

    netbridge_ne2000 card (
        .clk(clk_sys), .reset(rst), .enable(1'b1),
        .io_address(io_address[4:0]), .io_read(io_read && soc_ph), .io_write(io_write && soc_ph),
        .io_cs(io_address[15:5] == 11'h018), .io_writedata(io_wd), .io_readdata(io_rd), .irq(),
        .ddr_addr(), .ddr_rd(), .ddr_we(), .ddr_din(), .ddr_be(),
        .ddr_busy(1'b1), .ddr_dout(64'd0), .ddr_dout_ready(1'b0));

    integer errors = 0;
    task access(input [15:0] port, input [1:0] n, input w, input [15:0] d, output [15:0] q);
        @(posedge clk_soc); #1;
        a = {16'd0, port[15:2]}; be = (n == 2 ? 4'b0011 : 4'b0001) << port[1:0];
        din = {16'd0, d} << (8 * port[1:0]); rd = !w; wr = w;
        do begin @(posedge clk_soc); #1; end while (!ready);
        q = dout >> (8 * port[1:0]); rd = 0; wr = 0;
        repeat (2) @(posedge clk_soc);
    endtask
    reg [15:0] q;
    task outb(input [15:0] p, input [7:0] d); access(p, 1, 1, {8'd0, d}, q); endtask
    task dma(input [15:0] addr, input [15:0] cnt, input [7:0] cmd);
        outb(16'h308, addr[7:0]); outb(16'h309, addr[15:8]);
        outb(16'h30A, cnt[7:0]);  outb(16'h30B, cnt[15:8]); outb(16'h300, cmd);
    endtask
    task check(input [255:0] what, input [15:0] got, input [15:0] want);
        if (got !== want) begin
            errors = errors + 1;
            if (errors < 6) $display("  %0s: got %h, want %h", what, got, want);
        end
    endtask

    integer i;
    reg [7:0] mac [0:5];
    initial begin
        mac[0]=8'h02; mac[1]=8'h4E; mac[2]=8'h45; mac[3]=8'h32; mac[4]=8'h4B; mac[5]=8'h01;
        repeat (8) @(posedge clk_soc); rst = 0; repeat (4) @(posedge clk_soc);
        outb(16'h300, 8'h21); outb(16'h30E, 8'h49);
        outb(16'h301, 8'h46); outb(16'h302, 8'h80);
        dma(16'h0000, 16'd32, 8'h0A);
        for (i = 0; i < 16; i = i + 1) begin
            access(16'h310, 2, 0, 0, q);
            check("PROM word", q, i < 6 ? {2{mac[i]}} : i >= 14 ? 16'h5757 : 16'h0000);
        end
        dma(16'h4000, 16'd64, 8'h12);
        for (i = 0; i < 32; i = i + 1) access(16'h310, 2, 1, 16'hA500 + i * 16'h0103, q);
        access(16'h307, 1, 0, 0, q); check("RDC after write", q[6], 1);
        dma(16'h4000, 16'd64, 8'h0A);
        for (i = 0; i < 32; i = i + 1) begin
            access(16'h310, 2, 0, 0, q); check("RAM word", q, 16'hA500 + i * 16'h0103);
        end
        if (errors) $display("FAIL tb_ne2000_split_clock GATE=%0d: %0d errors", GATE, errors);
        else        $display("PASS tb_ne2000_split_clock GATE=%0d", GATE);
        $finish;
    end
    initial begin #2000000 $display("FAIL timeout"); $finish; end
endmodule
