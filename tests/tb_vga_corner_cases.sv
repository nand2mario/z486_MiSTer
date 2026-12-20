`timescale 1ns/1ps
// Three register-level behaviours of the VGA block, each against the IBM VGA definition:
//
//  1. The CRTC index register reads back at 3B4h (monochrome addressing) as it does at 3D4h.
//  2. Write mode 3 passes the set/reset value through the logical function (AND, OR, XOR), as
//     write modes 0 and 2 do.
//  3. Character Map Select with both fields on the same block other than 0 shows that block
//     (INT 10h AX=1103h BL=05h selects block 1 for both sets).
//
// tests/programs/vga3.asm shows the same three cases on a running machine, a real one included.
module tb_vga_corner_cases;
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
    task automatic inpd(input [11:0] port, output [7:0] d);
        io_b_cs = (port[11:4] == 8'h3B); io_c_cs = (port[11:4] == 8'h3C); io_d_cs = (port[11:4] == 8'h3D);
        io_address = port[3:0]; io_read = 1'b1;
        @(posedge clk_sys); #1; d = io_readdata;              // registered at the first clock of the read strobe
        io_read = 1'b0; io_b_cs = 0; io_c_cs = 0; io_d_cs = 0;
        @(posedge clk_sys); #1; @(posedge clk_sys); #1;
    endtask
    task automatic gc(input [7:0] idx, input [7:0] d);  outp(12'h3CE, idx); outp(12'h3CF, d); endtask
    task automatic sq(input [7:0] idx, input [7:0] d);  outp(12'h3C4, idx); outp(12'h3C5, d); endtask
    task automatic mwrite(input [16:0] adr, input [7:0] d);
        mem_address = adr; mem_writedata = d; mem_write = 1'b1;
        @(posedge clk_sys); #1; mem_write = 1'b0; repeat (4) @(posedge clk_sys); #1;
    endtask
    task automatic mread(input [16:0] adr);
        mem_address = adr; mem_read = 1'b1;
        @(posedge clk_sys); #1; mem_read = 1'b0; repeat (6) @(posedge clk_sys); #1;
    endtask
    function automatic [7:0] plane(input integer p, input integer adr);
        case (p)
            0: plane = dut.plane_ram_0.default_ram.ram.mem[adr];
            1: plane = dut.plane_ram_1.default_ram.ram.mem[adr];
            2: plane = dut.plane_ram_2.default_ram.ram.mem[adr];
            default: plane = dut.plane_ram_3.default_ram.ram.mem[adr];
        endcase
    endfunction

    // IBM's register set of text mode 3: misc, sequencer 1..4, CRTC 0..18h, graphics 0..8, attribute 10h..14h
    reg [7:0] crtc [0:24]; reg [7:0] seqr [1:4]; reg [7:0] gfx [0:8]; reg [7:0] atc [16:20];
    reg [199:0] crtc_v;
    task automatic set_mode3;
        integer i;
        {seqr[1],seqr[2],seqr[3],seqr[4]} = 32'h00_03_00_02;
        crtc_v = 200'h5F_4F_50_82_55_81_BF_1F_00_4F_0D_0E_00_00_00_00_9C_8E_8F_28_1F_96_B9_A3_FF;
        {gfx[0],gfx[1],gfx[2],gfx[3],gfx[4],gfx[5],gfx[6],gfx[7],gfx[8]} = 72'h00_00_00_00_00_10_0E_00_FF;
        {atc[16],atc[17],atc[18],atc[19],atc[20]} = 40'h0C_00_0F_08_00;
        for (i = 0; i < 25; i = i + 1) crtc[i] = crtc_v[(24 - i) * 8 +: 8];
        outp(12'h3C2, 8'h67);
        outp(12'h3C4, 8'h00); outp(12'h3C5, 8'h01);
        for (i = 1; i <= 4; i = i + 1) begin outp(12'h3C4, i[7:0]); outp(12'h3C5, seqr[i]); end
        outp(12'h3C4, 8'h00); outp(12'h3C5, 8'h03);
        outp(12'h3D4, 8'h11); outp(12'h3D5, 8'h00);              // unprotect CRTC 0..7
        for (i = 0; i < 25; i = i + 1) begin outp(12'h3D4, i[7:0]); outp(12'h3D5, crtc[i]); end
        for (i = 0; i < 9; i = i + 1) begin outp(12'h3CE, i[7:0]); outp(12'h3CF, gfx[i]); end
        begin reg [7:0] dummy; inpd(12'h3DA, dummy); end         // attribute flip-flop to "index"
        for (i = 0; i < 16; i = i + 1) begin outp(12'h3C0, i[7:0]); outp(12'h3C0, i < 8 ? i[7:0] : (8'h10 + i[7:0] - 8'd8)); end
        for (i = 16; i <= 20; i = i + 1) begin outp(12'h3C0, i[7:0]); outp(12'h3C0, atc[i]); end
        outp(12'h3C0, 8'h20);                                    // palette address source on
    endtask

    integer fails = 0;
    task automatic verdict(input [8*60:1] what, input ok);
        begin $display("  %0s: %0s", what, ok ? "PASS" : "FAIL"); if (!ok) fails = fails + 1; end
    endtask

    // a line well inside the picture: two vertical syncs, then 120 picture lines
    task automatic to_picture;
        @(vga_vert_sync); @(vga_vert_sync);
        repeat (120) @(posedge vga_blank_n);
    endtask

    reg [7:0] v;
    reg [7:0] fill [0:3];
    reg [7:0] exp_ [0:3];
    integer f, p, ok;

    initial begin : main
        fill[0] = 8'hAA; fill[1] = 8'hCC; fill[2] = 8'hF0; fill[3] = 8'h0F;
        repeat (8) @(posedge clk_sys); rst_n = 1'b1; repeat (8) @(posedge clk_sys); #1;

        // ---- 1. the CRTC index register reads back at 3B4h as it does at 3D4h
        $display("1. CRTC index read-back");
        outp(12'h3C2, 8'h63); outp(12'h3D4, 8'h0C); inpd(12'h3D4, v);
        verdict("colour addressing, 3D4h (control)", v[4:0] == 5'h0C);
        outp(12'h3C2, 8'h62); outp(12'h3B4, 8'h0A); inpd(12'h3B4, v);
        $display("    3B4h reads %02x after writing 0A", v);
        verdict("mono addressing, 3B4h", v[4:0] == 5'h0A);
        outp(12'h3C2, 8'h63);

        // ---- 2. write mode 3 applies the logical function
        $display("2. write mode 3 with the logical functions (set/reset 5, CPU data 3C, bit mask FF)");
        sq(8'h00, 8'h03); sq(8'h04, 8'h06); gc(8'h06, 8'h05);
        for (f = 0; f < 4; f = f + 1) begin
            gc(8'h05, 8'h00); gc(8'h03, 8'h00); gc(8'h01, 8'h00); gc(8'h08, 8'hFF);
            for (p = 0; p < 4; p = p + 1) begin sq(8'h02, 8'h01 << p); mwrite(17'h00000, fill[p]); end
            sq(8'h02, 8'h0F); gc(8'h00, 8'h05); gc(8'h05, 8'h03); gc(8'h03, f[1:0] << 3);
            mread(17'h00000); mwrite(17'h00000, 8'h3C);
            ok = 1;
            for (p = 0; p < 4; p = p + 1) begin
                reg [7:0] s, l, m;
                s = (5 >> p) & 1 ? 8'hFF : 8'h00; l = fill[p]; m = 8'h3C;
                case (f) 0: exp_[p] = (s & m) | (l & ~m); 1: exp_[p] = (s | ~m) & l; 2: exp_[p] = (s & m) | l; default: exp_[p] = (s & m) ^ l; endcase
                if (plane(p, 0) !== exp_[p]) ok = 0;
            end
            $display("    function %0d: planes %02x %02x %02x %02x, expected %02x %02x %02x %02x", f,
                     plane(0,0), plane(1,0), plane(2,0), plane(3,0), exp_[0], exp_[1], exp_[2], exp_[3]);
            verdict(f == 0 ? "replace (control)" : f == 1 ? "AND" : f == 2 ? "OR" : "XOR", ok);
        end
        gc(8'h05, 8'h00); gc(8'h03, 8'h00); gc(8'h00, 8'h00);

        // ---- 3. character map select: both fields on the same block show that block
        $display("3. character map select (text mode 3 running)");
        set_mode3();
        sq(8'h03, 8'h05);                                     // INT 10h AX=1103h BL=05h: block 1 for both sets
        to_picture();
        $display("    A = B = block 1: latched fields %0d %0d, map shown %0d", dut.memory_char_map_a, dut.memory_char_map_b, dut.memory_txt_font_sel);
        verdict("block 1 selected for both sets", dut.memory_txt_font_sel == 3'd1);
        sq(8'h03, 8'h00);
        to_picture();
        verdict("block 0 for both sets (control)", dut.memory_txt_font_sel == 3'd0);

        if (fails == 0) $display("ALL PASS"); else $display("%0d FAILED", fails);
        if (fails != 0) $fatal(1, "tb_vga_corner_cases: %0d checks failed", fails);
        $finish;
    end
    initial begin #2_000_000_000; $display("TIMEOUT"); $fatal(1, "timeout"); end
endmodule
