`timescale 1ns/1ps

module tb_sound_dsp;
    reg clk = 1'b0;
    reg rst_n = 1'b0;
    always #10 clk = ~clk; // 50 MHz

    reg [5:0] us_cnt = 0;
    wire ce_1us = (us_cnt == 6'd49);
    always @(posedge clk) begin
        if (!rst_n) us_cnt <= 0;
        else if (ce_1us) us_cnt <= 0;
        else us_cnt <= us_cnt + 1'b1;
    end

    wire irq8, irq16;
    reg [3:0] io_address = 4'h0;
    reg io_read = 1'b0;
    wire [7:0] io_readdata;
    reg io_write = 1'b0;
    reg [7:0] io_writedata = 8'h00;

    wire dma_req8, dma_req16;
    reg dma_ack = 1'b0;
    reg [15:0] dma_readdata = 16'h8080;
    wire [15:0] dma_writedata;
    wire [15:0] sample_l, sample_r;

    sound_dsp dut (
        .clk(clk),
        .rst_n(rst_n),
        .clock_rate(28'd50_000_000),
        .ce_1us(ce_1us),
        .irq8(irq8),
        .irq16(irq16),
        .io_address(io_address),
        .io_read(io_read),
        .io_readdata(io_readdata),
        .io_write(io_write),
        .io_writedata(io_writedata),
        .dma_req8(dma_req8),
        .dma_req16(dma_req16),
        .dma_ack(dma_ack),
        .dma_readdata(dma_readdata),
        .dma_writedata(dma_writedata),
        .dma_16_en(1'b0),
        .sbp(1'b1),
        .sbp_stereo(1'b0),
        .sbp_stereo_ff_rst(1'b0),
        .sample_value_l(sample_l),
        .sample_value_r(sample_r)
    );

    task automatic dsp_write(input [3:0] addr, input [7:0] val);
        begin
            @(negedge clk);
            io_address = addr;
            io_writedata = val;
            io_write = 1'b1;
            @(posedge clk);
            @(negedge clk);
            io_write = 1'b0;
            repeat (2) @(posedge clk);
        end
    endtask

    task automatic dsp_read(input [3:0] addr, output [7:0] val);
        begin
            @(negedge clk);
            io_address = addr;
            io_read = 1'b1;
            #1;
            val = io_readdata;
            @(posedge clk);
            @(negedge clk);
            io_read = 1'b0;
            repeat (2) @(posedge clk);
        end
    endtask

    reg [7:0] st, dat;
    integer i;

    initial begin
        repeat (5) @(posedge clk);
        rst_n = 1'b1;
        repeat (5) @(posedge clk);

        // 1. Standard DSP reset -> 0xAA
        dsp_write(4'h6, 8'h01);
        dsp_write(4'h6, 8'h00);
        dsp_read(4'hE, st);
        if (!st[7]) $fatal(1, "expected read_ready after normal reset, got %02x", st);
        dsp_read(4'hA, dat);
        if (dat != 8'hAA) $fatal(1, "expected 0xAA after normal reset, got %02x", dat);

        // 2. Enter high-speed DMA mode (cmd 0x90), then abort with standard reset (1 -> 0 to 2x6h).
        //    Must still latch reset_reg=1 and respond with 0xAA!
        dsp_write(4'hC, 8'h48); // set block size = 16
        dsp_write(4'hC, 8'h0F);
        dsp_write(4'hC, 8'h00);
        dsp_write(4'hC, 8'h90); // high-speed auto DMA
        repeat (4) @(posedge clk);
        dsp_read(4'hC, st);
        if (!st[7]) $fatal(1, "expected DSP busy during high-speed mode, got %02x", st);

        dsp_write(4'h6, 8'h01); // aborts high-speed mode AND latches reset_reg=1
        dsp_write(4'h6, 8'h00); // triggers sw_reset -> 0xAA
        dsp_read(4'hE, st);
        if (!st[7]) $fatal(1, "expected read_ready after high-speed abort reset, got %02x", st);
        dsp_read(4'hA, dat);
        if (dat != 8'hAA) $fatal(1, "expected 0xAA after high-speed abort reset, got %02x", dat);

        // 3. E2h DMA ID authentication (CT-VOICE.DRV sequence: 9Ch -> B4h, FEh -> 0Fh)
        dsp_write(4'hC, 8'hE2);
        dsp_write(4'hC, 8'h9C);
        repeat (4) @(posedge clk);
        if (!dma_req8 || dma_writedata[7:0] != 8'hB4)
            $fatal(1, "E2h #1 mismatch: req=%b data=%02x (exp B4)", dma_req8, dma_writedata[7:0]);
        @(negedge clk); dma_ack = 1'b1; @(posedge clk);
        @(negedge clk); dma_ack = 1'b0; repeat (4) @(posedge clk);

        dsp_write(4'hC, 8'hE2);
        dsp_write(4'hC, 8'hFE);
        repeat (4) @(posedge clk);
        if (!dma_req8 || dma_writedata[7:0] != 8'h0F)
            $fatal(1, "E2h #2 mismatch: req=%b data=%02x (exp 0F)", dma_req8, dma_writedata[7:0]);
        @(negedge clk); dma_ack = 1'b1; @(posedge clk);
        @(negedge clk); dma_ack = 1'b0; repeat (4) @(posedge clk);

        $display("sound_dsp reset/highspeed-abort/E2h tests passed");
        $finish;
    end
endmodule
