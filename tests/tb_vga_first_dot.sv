`timescale 1ns/1ps
// The first dots of the picture when the horizontal blanking ends in the character right
// before the picture, with no border character between the two.
//
// IBM's mode tables end the blanking one or two characters before the end of the line and
// leave that much border at the left of the picture. A program is free to end it in the last
// character, and the VGA BIOS's 800x600 sets do (CRTC 02h = 63h, 03h = 83h on a line of 132
// characters). The bench programs modes 12h and 13h from IBM's tables, then moves the blanking
// the same way (02h = 01h, end of blanking = the last character of the line), fills the screen
// with white on a red border and looks at one line in the middle of the picture: every dot
// inside the display window must be white, the first one included.
module tb_vga_first_dot;
    logic clk_sys = 0; wire clk_vga = clk_sys;
    logic rst_n = 0;
    logic [3:0] io_address = 0; logic io_read = 0; wire [7:0] io_readdata; logic io_write = 0; logic [7:0] io_writedata = 0;
    logic io_b_cs = 0, io_c_cs = 0, io_d_cs = 0;
    logic [16:0] mem_address = 0; logic mem_read = 0; wire [7:0] mem_readdata; logic mem_write = 0; logic [7:0] mem_writedata = 0;
    logic mem_write_dword = 0; logic [31:0] mem_writedata_dword = 0; wire mem_dword_write_ok;
    wire irq;
    logic [27:0] clock_rate_vga = 28'd25_175_000;   // = the dot rate: one dot per clock
    wire vga_ce;
    logic vga_f60 = 0;
    wire [2:0] vga_memmode; wire vga_blank_n, vga_off, vga_horiz_sync, vga_vert_sync;
    wire [7:0] vga_r, vga_g, vga_b; wire [17:0] vga_pal_d; wire [7:0] vga_pal_a; wire vga_pal_we;
    wire [19:0] vga_start_addr; wire [5:0] vga_wr_seg, vga_rd_seg; wire [8:0] vga_width, vga_stride; wire [10:0] vga_height;
    wire [3:0] vga_flags; wire vga_chain4; wire [3:0] vga_map_mask; wire [1:0] vga_read_plane, vga_write_mode;
    logic vga_lores = 0, vga_border = 0;
    logic scanline_req_valid = 0; wire scanline_req_ready; logic scanline_frame_start = 0; logic [10:0] scanline_y = 0;
    wire [10:0] scanline_width, scanline_height; wire [31:0] scanline_native_frames; wire scanline_done;

    always #5 clk_sys = ~clk_sys;
    vga dut (.*);

    task automatic outp(input [11:0] port, input [7:0] d);
        io_b_cs = (port[11:4] == 8'h3B); io_c_cs = (port[11:4] == 8'h3C); io_d_cs = (port[11:4] == 8'h3D);
        io_address = port[3:0]; io_writedata = d; io_write = 1'b1;
        @(posedge clk_sys); #1; io_write = 1'b0; io_b_cs = 0; io_c_cs = 0; io_d_cs = 0;
        @(posedge clk_sys); #1;
    endtask
    task automatic inp(input [11:0] port);
        io_b_cs = (port[11:4] == 8'h3B); io_c_cs = (port[11:4] == 8'h3C); io_d_cs = (port[11:4] == 8'h3D);
        io_address = port[3:0]; io_read = 1'b1;
        @(posedge clk_sys); #1; io_read = 1'b0; io_b_cs = 0; io_c_cs = 0; io_d_cs = 0;
        @(posedge clk_sys); #1; @(posedge clk_sys); #1;
    endtask

    // IBM's register sets: misc, sequencer 1..4, CRTC 0..18h, graphics 0..8, attribute 10h..14h
    reg [7:0] crtc [0:24]; reg [7:0] seqr [1:4]; reg [7:0] gfx [0:8]; reg [7:0] atc [16:20]; reg [7:0] misc;
    reg [199:0] crtc_v;
    reg [127:0] pal16 = 128'h00_01_02_03_04_05_14_07_38_39_3A_3B_3C_3D_3E_3F;
    task automatic set_mode(input integer mode, input bit blank_to_line_end);
        integer i;
        case (mode)
        'h12: begin misc = 8'hE3; {seqr[1],seqr[2],seqr[3],seqr[4]} = 32'h01_0F_00_06;
              crtc_v = 200'h5F_4F_50_82_54_80_0B_3E_00_40_00_00_00_00_00_00_EA_8C_DF_28_00_E7_04_E3_FF;
              {gfx[0],gfx[1],gfx[2],gfx[3],gfx[4],gfx[5],gfx[6],gfx[7],gfx[8]} = 72'h00_00_00_00_00_00_05_0F_FF;
              {atc[16],atc[17],atc[18],atc[19],atc[20]} = 40'h01_00_0F_00_00; end
        'h13: begin misc = 8'h63; {seqr[1],seqr[2],seqr[3],seqr[4]} = 32'h01_0F_00_0E;
              crtc_v = 200'h5F_4F_50_82_54_80_BF_1F_00_41_00_00_00_00_00_00_9C_8E_8F_28_40_96_B9_A3_FF;
              {gfx[0],gfx[1],gfx[2],gfx[3],gfx[4],gfx[5],gfx[6],gfx[7],gfx[8]} = 72'h00_00_00_00_00_40_05_0F_FF;
              {atc[16],atc[17],atc[18],atc[19],atc[20]} = 40'h41_00_0F_00_00; end
        default: $fatal(1, "no table for mode %0h", mode);
        endcase
        for (i = 0; i < 25; i = i + 1) crtc[i] = crtc_v[(24 - i) * 8 +: 8];
        if (blank_to_line_end) begin
            crtc[2] = crtc[1];                                   // blanking starts where the picture ends
            crtc[3] = (crtc[3] & 8'hE0) | 8'h03;                 // and ends in character 99 of 100 (63h: low
            crtc[5] = crtc[5] | 8'h80;                           // five bits 03h, bit 5 set), the last of the line
        end
        outp(12'h3C2, misc);
        outp(12'h3C4, 8'h00); outp(12'h3C5, 8'h01);
        for (i = 1; i <= 4; i = i + 1) begin outp(12'h3C4, i[7:0]); outp(12'h3C5, seqr[i]); end
        outp(12'h3C4, 8'h00); outp(12'h3C5, 8'h03);
        outp(12'h3D4, 8'h11); outp(12'h3D5, 8'h00);              // unprotect CRTC 0..7
        for (i = 0; i < 25; i = i + 1) begin outp(12'h3D4, i[7:0]); outp(12'h3D5, crtc[i]); end
        for (i = 0; i < 9; i = i + 1) begin outp(12'h3CE, i[7:0]); outp(12'h3CF, gfx[i]); end
        inp(12'h3DA);                                            // attribute flip-flop to "index"
        for (i = 0; i < 16; i = i + 1) begin
            outp(12'h3C0, i[7:0]);
            outp(12'h3C0, (mode == 'h13) ? i[7:0] : pal16[(15 - i) * 8 +: 8]);
        end
        for (i = 16; i <= 20; i = i + 1) begin
            outp(12'h3C0, i[7:0]);
            outp(12'h3C0, (i == 17) ? 8'h01 : atc[i]);            // overscan: colour 1, red below
        end
        outp(12'h3C0, 8'h20);                                    // palette address source on
    endtask

    // one line of the display window: its dots, how many are white, and the first three
    reg arm = 0, in_run = 0, done = 0, de_prev = 0;
    integer n_de = 0, n_white = 0;
    reg [23:0] first [0:2];
    always @(posedge clk_vga) if (vga_ce) begin
        if (arm && !done) begin
            if (vga_blank_n) begin
                if (!de_prev) begin in_run = 1; n_de = 0; n_white = 0; end
                if (in_run) begin
                    if (n_de < 3) first[n_de] = {vga_r, vga_g, vga_b};
                    if ({vga_r, vga_g, vga_b} == 24'hFFFFFF) n_white = n_white + 1;
                    n_de = n_de + 1;
                end
            end
            else if (in_run) begin in_run = 0; done = 1; end
        end
        de_prev = vga_blank_n;
    end

    integer fails = 0;
    task automatic run_case(input [8*44:1] name, input integer mode, input bit blank_to_line_end);
        set_mode(mode, blank_to_line_end);
        repeat (3) @(vga_vert_sync);
        repeat (100) @(posedge vga_blank_n);
        arm = 1; wait (done); arm = 0; done = 0;
        $display("  %0s: %0d dots in the window, %0d white, the first three %06x %06x %06x: %0s", name,
                 n_de, n_white, first[0], first[1], first[2], (n_de == 640 && n_white == 640) ? "PASS" : "FAIL");
        if (!(n_de == 640 && n_white == 640)) fails = fails + 1;
    endtask

    integer i;
    initial begin : main
        for (i = 0; i < 65536; i = i + 1) begin
            dut.plane_ram_0.default_ram.ram.mem[i] = 8'hFF; dut.plane_ram_1.default_ram.ram.mem[i] = 8'hFF;
            dut.plane_ram_2.default_ram.ram.mem[i] = 8'hFF; dut.plane_ram_3.default_ram.ram.mem[i] = 8'hFF;
        end
        dut.dac_ram.mem[0] = 18'h00000;                           // black
        dut.dac_ram.mem[1] = 18'h3F000;                           // red: the border
        for (i = 2; i < 256; i = i + 1) dut.dac_ram.mem[i] = 18'h3FFFF;
        repeat (8) @(posedge clk_sys); rst_n = 1'b1; repeat (8) @(posedge clk_sys); #1;

        $display("white picture, red border; the display window of one line:");
        run_case("mode 12h, IBM's table (control)",              'h12, 1'b0);
        run_case("mode 12h, blanking to the end of the line",    'h12, 1'b1);
        run_case("mode 13h, IBM's table (control)",              'h13, 1'b0);
        run_case("mode 13h, blanking to the end of the line",    'h13, 1'b1);

        if (fails == 0) $display("ALL PASS"); else $display("%0d FAILED", fails);
        if (fails != 0) $fatal(1, "tb_vga_first_dot: %0d cases failed", fails);
        $finish;
    end
    initial begin #2_000_000_000; $display("TIMEOUT"); $fatal(1, "timeout"); end
endmodule
