`timescale 1ns/1ps

module tb_iobus_adapter;
    reg clk = 1'b0;
    reg reset_n = 1'b0;
    always #5 clk = ~clk;

    reg [31:2] cpu_addr = '0;
    reg [3:0] cpu_be = '0;
    reg [31:0] cpu_din = '0;
    wire [31:0] cpu_dout;
    reg cpu_io_rd = 1'b0;
    reg cpu_io_wr = 1'b0;
    wire cpu_io_ready;
    wire [15:0] io_address;
    wire io_read;
    wire io_write;
    wire [7:0] io_writedata;
    reg  [7:0] io_readdata = 8'hff;

    // Model SB16 DSP read FIFO at 0x22A (matches sound.v:89 + sound_dsp.v:
    // io_readdata is updated every cycle from the head of the FIFO, and an
    // io_read pulse pops the FIFO on that same clock edge so the byte is only
    // valid on io_readdata for ONE cycle before being overwritten by the next entry).
    reg [23:0] sb_fifo = 24'hAA_04_05;
    always @(posedge clk) begin
        if (io_address == 16'h022A) begin
            io_readdata <= sb_fifo[23:16];
            if (io_read)
                sb_fifo <= {sb_fifo[15:0], 8'h00};
        end else begin
            io_readdata <= 8'hff;
        end
    end

    iobus_adapter dut (
        .clk(clk),
        .reset_n(reset_n),
        .cpu_addr(cpu_addr),
        .cpu_be(cpu_be),
        .cpu_din(cpu_din),
        .cpu_dout(cpu_dout),
        .cpu_io_rd(cpu_io_rd),
        .cpu_io_wr(cpu_io_wr),
        .cpu_io_ready(cpu_io_ready),
        .io_address(io_address),
        .io_read(io_read),
        .io_write(io_write),
        .io_writedata(io_writedata),
        .io_readdata(io_readdata),
        .ide_address(),
        .ide_read(),
        .ide_write(),
        .ide_writedata(),
        .ide_readdata(32'h0),
        .ide_32(),
        .ide_hold(1'b0),
        .vga_wr_pending(1'b0),
        .direct_readdata(8'hff),
        .direct_handled(1'b0)
    );

    integer write_count = 0;
    reg previous_write = 1'b0;
    always @(posedge clk) begin
        if (io_write) begin
            if (previous_write)
                $fatal(1, "adjacent bytes were merged into one io_write level");
            case (write_count)
                0: if (io_address != 16'h0388 || io_writedata != 8'haa)
                       $fatal(1, "first byte mismatch: %04x=%02x", io_address, io_writedata);
                1: if (io_address != 16'h0389 || io_writedata != 8'h55)
                       $fatal(1, "second byte mismatch: %04x=%02x", io_address, io_writedata);
                default: $fatal(1, "unexpected extra write pulse");
            endcase
            write_count <= write_count + 1;
        end
        previous_write <= io_write;
    end

    task automatic measure_io_read(input [15:0] port, output integer cycles, output [7:0] rbyte);
        integer c;
        reg [31:0] captured;
        begin
            @(negedge clk);
            cpu_addr  = {16'h0, port[15:2]};
            cpu_be    = 4'b0001 << port[1:0];
            cpu_io_rd = 1'b1;
            c = 0;
            do begin
                @(posedge clk);
                c = c + 1;
            end while (!cpu_io_ready);
            captured = cpu_dout;
            @(negedge clk);
            cpu_io_rd = 1'b0;
            repeat (2) @(posedge clk);
            cycles = c;
            rbyte = captured[port[1:0]*8 +: 8];
        end
    endtask

    integer c_unpaced, c_joy, c_sbdsp, c_sb0, c_sb1, c_sb2;
    reg [7:0] r_dummy, r_sb0, r_sb1, r_sb2;

    initial begin
        repeat (4) @(posedge clk);
        reset_n = 1'b1;

        @(negedge clk);
        cpu_addr = 16'h0388 >> 2;
        cpu_be = 4'b0011;
        cpu_din = 32'h0000_55aa;
        cpu_io_wr = 1'b1;
        do @(posedge clk); while (!cpu_io_ready);
        @(negedge clk);
        cpu_io_wr = 1'b0;
        repeat (3) @(posedge clk);

        if (write_count != 2)
            $fatal(1, "expected two byte-write pulses, got %0d", write_count);

        // Unpaced port (0x80) vs ISA-paced gameport (0x201) and SB DSP status (0x22C)
        measure_io_read(16'h0080, c_unpaced, r_dummy);
        measure_io_read(16'h0201, c_joy, r_dummy);
        measure_io_read(16'h022C, c_sbdsp, r_dummy);
        if (c_unpaced > 6)
            $fatal(1, "unpaced port 0x80 took too long: %0d cycles", c_unpaced);
        if (c_joy < 50)
            $fatal(1, "gameport 0x201 was not ISA-paced: %0d cycles", c_joy);
        if (c_sbdsp < 50)
            $fatal(1, "SB DSP 0x22C was not ISA-paced: %0d cycles", c_sbdsp);

        // Regression test for GitHub #146: destructive-read SB16 DSP FIFO 0x22A
        // must capture io_readdata immediately after io_read before ISA pacing wait.
        measure_io_read(16'h022A, c_sb0, r_sb0);
        measure_io_read(16'h022A, c_sb1, r_sb1);
        measure_io_read(16'h022A, c_sb2, r_sb2);
        if (r_sb0 !== 8'hAA || r_sb1 !== 8'h04 || r_sb2 !== 8'h05)
            $fatal(1, "SB16 0x22A FIFO read corrupted: got %02x %02x %02x, expected AA 04 05",
                   r_sb0, r_sb1, r_sb2);
        if (c_sb0 < 50 || c_sb1 < 50 || c_sb2 < 50)
            $fatal(1, "SB16 0x22A reads were not ISA-paced: %0d %0d %0d", c_sb0, c_sb1, c_sb2);

        $display("iobus_adapter test passed (0x80=%0dc, 0x201=%0dc, 0x22C=%0dc, 0x22A=[%02x %02x %02x] %0dc)",
                 c_unpaced, c_joy, c_sbdsp, r_sb0, r_sb1, r_sb2, c_sb0);
        $finish;
    end
endmodule
