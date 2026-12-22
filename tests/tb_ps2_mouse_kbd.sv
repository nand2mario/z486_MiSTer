`timescale 1ns/1ps

module tb_ps2_mouse_kbd;
    reg clk = 1'b0;
    reg rst_n = 1'b0;
    always #10 clk = ~clk;

    wire irq_keyb, irq_mouse;
    reg [3:0] io_address = 4'h0;
    reg io_read = 1'b0;
    wire [7:0] io_readdata;
    reg io_write = 1'b0;
    reg [7:0] io_writedata = 8'h00;
    reg io_cs = 1'b0;

    ps2 dut (
        .clk(clk),
        .rst_n(rst_n),
        .irq_keyb(irq_keyb),
        .irq_mouse(irq_mouse),
        .io_address(io_address),
        .io_read(io_read),
        .io_readdata(io_readdata),
        .io_write(io_write),
        .io_writedata(io_writedata),
        .io_cs(io_cs),
        .ctl_cs(1'b0),
        .output_a20_enable(),
        .output_reset_n(),
        .a20_enable(),
        .ps2_kbclk(1'b1),
        .ps2_kbdat(1'b1),
        .ps2_kbclk_out(),
        .ps2_kbdat_out(),
        .ps2_mouseclk(1'b1),
        .ps2_mousedat(1'b1),
        .ps2_mouseclk_out(),
        .ps2_mousedat_out()
    );

    task automatic io_wr(input [3:0] addr, input [7:0] val);
        begin
            @(negedge clk);
            io_cs = 1'b1;
            io_address = addr;
            io_writedata = val;
            io_write = 1'b1;
            @(posedge clk);
            @(negedge clk);
            io_write = 1'b0;
            io_cs = 1'b0;
            repeat (2) @(posedge clk);
        end
    endtask

    task automatic io_rd(input [3:0] addr, output [7:0] val);
        begin
            @(negedge clk);
            io_cs = 1'b1;
            io_address = addr;
            io_read = 1'b1;
            @(posedge clk);
            @(negedge clk);
            val = io_readdata;
            io_read = 1'b0;
            io_cs = 1'b0;
            repeat (2) @(posedge clk);
        end
    endtask

    reg [7:0] st, dat;

    initial begin
        repeat (5) @(posedge clk);
        rst_n = 1'b1;
        repeat (5) @(posedge clk);

        // Push a keyboard byte (0xC8 = Up Arrow break) via 0xD2 command so keyboard owns port 0x60.
        io_wr(4'h4, 8'hD2);
        io_wr(4'h0, 8'hC8);
        repeat (5) @(posedge clk);

        // While keyboard byte is still unread in port 0x60, push a mouse byte (0x08) via 0xD3.
        io_wr(4'h4, 8'hD3);
        io_wr(4'h0, 8'h08);
        repeat (5) @(posedge clk);

        // Port 0x64 status MUST report OBF=1, AUXB=0 because port 0x60 holds the keyboard byte!
        io_rd(4'h4, st);
        if (!st[0]) $fatal(1, "expected OBF=1 with keyboard byte pending, got %02x", st);
        if (st[5])  $fatal(1, "AUXB=1 while keyboard owns port 0x60 (status=%02x)! Mouse would steal key break code.", st);

        // Reading port 0x60 must yield the keyboard byte (0xC8), then promote the mouse byte (0x08).
        io_rd(4'h0, dat);
        if (dat != 8'hC8) $fatal(1, "expected keyboard byte 0xC8, got %02x", dat);
        repeat (4) @(posedge clk);

        // Now port 0x64 must report OBF=1, AUXB=1 and port 0x60 must yield 0x08.
        io_rd(4'h4, st);
        if (!st[0] || !st[5]) $fatal(1, "expected OBF=1 & AUXB=1 for promoted mouse byte, got %02x", st);
        io_rd(4'h0, dat);
        if (dat != 8'h08) $fatal(1, "expected mouse byte 0x08, got %02x", dat);

        $display("ps2 mouse/keyboard AUXB status ownership test passed");
        $finish;
    end
endmodule
