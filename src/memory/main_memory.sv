// Main memory mux - most accesses go to SDRAM, VGA accesses go to vga module.
// nand2mario, 7/2025
module main_memory #(
    parameter ENABLE_SHARED_MAILBOX = 1'b0
) (
    input             clk,
    input             reset,
    input             soc_ph,           // 1 on clk cycles ending at a clk_soc rising edge (1'b1 if 1:1)
    input      [31:0] cpu_addr,
    input      [31:0] cpu_din,
    output reg [31:0] cpu_dout,
    output            cpu_resp_valid,   // read data available (pulse)
    output    [127:0] cpu_line_dout,
    output            cpu_line_resp_valid,
    input      [3:0]  cpu_be,           // byte enable for writes, assumed consecutive 1's
    input      [7:0]  cpu_burstcount,   // burst count for reads
    input             cpu_line_read,    // complete cache-line request
    output            cpu_ready,        // accepted this cycle
    input             cpu_valid,        // request valid
    input             cpu_write,        // 1=write, 0=read
    input             cpu_vga_io_wr,    // 1=ordered posted VGA 3C4/3C5/3CE/3CF write
    output            cpu_vga_io_ready, // accepted into posted VGA FIFO
    input      [1:0]  ram_size,         // 0/1/2/3 = 16/32/64/128MB

    // Memory interface - goes to SDRAM (valid/ready)
    output     [31:0] mem_addr,
    output     [31:0] mem_din,
    input      [31:0] mem_dout,
    input             mem_resp_valid,
    input     [127:0] mem_line_dout,
    input             mem_line_resp_valid,
    output     [3:0]  mem_be,
    output     [7:0]  mem_burstcount,
    output            mem_line_read,
    input             mem_ready,        // SDRAM accepted this request
    output            mem_valid,        // held until ready
    output            mem_write,        // 1=write, 0=read

    // VGA memory interface - goes to vga.v
    output reg [16:0] vga_address,
    input      [7:0]  vga_readdata,
    output reg [7:0]  vga_writedata,
    input      [2:0]  vga_memmode,
    output reg        vga_read,
    output reg        vga_write,
    output reg        vga_pio_write,    // ordered posted VGA 3C0-3CF I/O write (uses vga_address[3:0], vga_writedata)
    // Chain-4 dword writes go to the VGA in one cycle when it allows them.
    output reg        vga_write_dword,
    output reg [31:0] vga_writedata_dword,
    input             vga_dword_write_ok,

    input      [5:0]  vga_wr_seg,
    input      [5:0]  vga_rd_seg,
    input             vga_fb_en,
    input             vga_chain4,
    input      [3:0]  vga_map_mask,
    input      [1:0]  vga_read_plane,
    input      [1:0]  vga_write_mode,

    output reg        vga_wr_done,    // pulses 1 cycle when VGA write completes
    output            vga_wr_pending, // 1 while posted VGA/SVGA writes are queued or draining

    // DDR3 SVGA framebuffer read/write port (used when vga_fb_en; post-boot).
    // ET4000 linear address = bank(vga_wr_seg/rd_seg)*64KB + window offset.
    output reg [28:0] fb_ddram_addr,
    output reg [63:0] fb_ddram_din,
    output reg  [7:0] fb_ddram_be,
    output            fb_ddram_we,
    output            fb_ddram_rd,
    input      [63:0] fb_ddram_dout,
    input             fb_ddram_dout_ready,
    output     [7:0]  fb_ddram_burstcnt,
    input             fb_ddram_busy
);

reg vga_busy;
reg vga_dout_ready;
reg [31:0] vga_dout;
reg vga_accepted;
reg fb_read_high_dword;
reg fb_linear;              // FB access through the linear aperture (packed dwords)
reg shared_enabled;
reg fb_shared;
reg [7:0] shared_read_left;
wire shared_rgn = ENABLE_SHARED_MAILBOX && (cpu_addr[31:13] == 19'h67);
wire shared_unlock = cpu_write && (cpu_addr[12:0] == 13'd0) &&
                     (&cpu_be[1:0]) && (cpu_din[15:0] == 16'ha345);
// = 0x0F800000-0x0FBFFFFF: SVGA linear framebuffer, the DDR3 framebuffer
// itself (as ao486, whose CPU address 248 MB is DDR3 0x3F800000). UniVBE
// finds it there and reports the ET4000/W32 linear aperture at 248 MB; without
// it the aperture it picks (240 MB) dropped every write. Above any RAM size.
// Factor common upper-nibble zero test across RAM/VGA/LFB decodes (cuts 4-LUT Equal0->cpu_ready cascade!)
wire hi4_zero   = ~|cpu_addr[31:28];
wire lfb_rgn    = hi4_zero && (cpu_addr[27:22] == 6'h3E);
// Mirror high 256 KiB reset-vector region (0xFFFC0000..0xFFFFFFFF -> 0x00FC0000..0x00FFFFFF) strictly in parallel
// with vga_rgn/lfb_rgn/shared_rgn (since cpu_addr[31:28]==4'hF implies hi4_zero==0 -> zero WideAnd0 in series!).
wire bios_alias = &cpu_addr[31:18];
wire ram_in_rgn = bios_alias || ram_address_in_range(cpu_addr, ram_size);

// Keep the configured guest RAM size as a real decode boundary. CMOS reports
// the same limit, but the physical SDRAM module may be larger.
function automatic ram_address_in_range(input [31:0] address, input [1:0] size);
    ram_address_in_range =
        (~|address[31:28]) && (
        (size == 2'd0) ? ~|address[27:24] :
        (size == 2'd1) ? ~|address[27:25] :
        (size == 2'd2) ? ~|address[27:26] :
                         ~address[27]);
endfunction

// SDRAM path: pass through when not VGA/LFB/shared region and no VGA read/shared op owns cpu_dout
// Registered 1-FF mem_path_busy_r updated in lockstep with state/fb_shared (cuts 2 LUTs + 3.5ns off main_memory -> cpu_ready -> auth_done!)
(* preserve, altera_attribute = "-name PHYSICAL_SYNTHESIS_REGISTER_RETIMING OFF" *) reg mem_path_busy_r;
// synthesis translate_off
wire mem_path_busy_ref = (state == VGA_READ) || (state == FB_READ) || (state == FB_READ_WAIT) ||
                         (state == UNMAPPED_READ) || (state == SHARED_DROP) ||
                         ((state == FB_WRITE) && fb_shared);
// synthesis translate_on
wire mem_path_busy = mem_path_busy_r;

assign mem_addr       = {bios_alias ? 8'h00 : cpu_addr[31:24], cpu_addr[23:0]};
assign mem_din        = cpu_din;
assign mem_be         = cpu_be;
assign mem_burstcount = cpu_burstcount;
assign mem_line_read  = cpu_line_read;
assign mem_valid      = cpu_valid && !vga_rgn && !lfb_rgn && !shared_rgn && !mem_path_busy && ram_in_rgn;
assign mem_write      = cpu_write;

// 32-entry Posted VGA/SVGA Write + Mode-X I/O FIFO (fits in the exact same 3 Cyclone V 32x20 MLABs!)
localparam VF_DEPTH = 32;
localparam VF_ABITS = 5;
// Entry [59:0] = {is_vga_io(1), is_lfb(1), addr[21:0](22), be[3:0](4), data[31:0](32)}
// Use MLAB for true 0-cycle async read on Cyclone V (Quartus AUTO infers a
// 1-cycle synchronous M10K, returning stale vf_head on back-to-back Mode X pops).
(* ramstyle = "MLAB, no_rw_check" *) reg [59:0] vf_mem [0:VF_DEPTH-1];
reg [VF_ABITS-1:0] vf_rd_ptr;
reg [VF_ABITS-1:0] vf_wr_ptr;
reg [VF_ABITS:0]   vf_cnt;
wire vf_empty = (vf_cnt == 0);
wire vf_full  = (vf_cnt == VF_DEPTH);
wire [59:0] vf_head = vf_mem[vf_rd_ptr];
reg fb_wr_hold;  // 1-cycle 64-bit write-combining hold before asserting fb_ddram_we
reg vga_wr_is_io; // 1 while VGA_WRITE is draining a posted 3C4/3C5/3CE/3CF I/O write

wire vga_post_req    = cpu_valid && cpu_write && (vga_rgn || lfb_rgn) && !shared_rgn &&
                       !mem_path_busy && !vf_full;
wire vga_io_post_req = cpu_vga_io_wr && !mem_path_busy && !vf_full;
assign cpu_vga_io_ready = vga_io_post_req;
assign vga_wr_pending = !vf_empty || (state == VGA_WRITE) || vga_pio_write || ((state == FB_WRITE) && !fb_shared);

// CPU acceptance: SDRAM accepted, VGA read/shared accepted, posted VGA/SVGA write accepted, or unmapped drop
assign cpu_ready      = mem_ready | vga_accepted | vga_post_req |
                        (cpu_valid && !vga_rgn && !lfb_rgn && !shared_rgn &&
                         !ram_in_rgn && !mem_path_busy && state == IDLE && vf_empty);
assign cpu_resp_valid = mem_resp_valid | vga_dout_ready;
assign cpu_dout       = vga_dout_ready ? vga_dout : mem_dout;
assign cpu_line_dout = mem_line_dout;
assign cpu_line_resp_valid = mem_line_resp_valid;

logic [2:0] state;
localparam IDLE = 0;
localparam VGA_READ = 1;
localparam VGA_WRITE = 2;
localparam FB_WRITE = 3;
localparam FB_READ  = 4;   // issue DDR3 read
localparam FB_READ_WAIT = 5;   // await read data
localparam UNMAPPED_READ = 6;
localparam SHARED_DROP = 7;

// DDR3 framebuffer write: assert WE while in FB_WRITE (after optional 1-cycle 64-bit combine).
assign fb_ddram_we       = (state == FB_WRITE) && !fb_wr_hold;
// Avalon-MM requires a master to HOLD read asserted until the slave reports
// !waitrequest in the SAME cycle. Sampling !busy and pulsing rd one cycle
// later silently loses the request whenever DDR3 goes busy in between (refresh,
// the HPS scaler fetching this very framebuffer), and FB_READ_WAIT then waits
// forever - which stalls every later CPU access because mem_valid is gated on
// !vga_busy. Drive rd combinationally from the state, exactly like fb_ddram_we.
assign fb_ddram_rd       = (state == FB_READ);
assign fb_ddram_burstcnt = 8'd1;
// SVGA framebuffer base in DDR3 = byte 0x3F80_0000 = {4'h3,6'b111110,22'h0},
// matching FB_BASE = {4'h3,6'b111110,vga_start_addr,2'b00} in z486_mister.sv.
// Chain-4 exposes packed bytes. In planar mode each aperture byte addresses a
// four-pixel group; the request byte enable selects the aligned dword lane.
function automatic [31:0] framebuffer_byte_address(input [5:0] bank);
    framebuffer_byte_address = 32'h3F80_0000 |
        (vga_chain4 ? {10'b0, bank, cpu_addr[15:0]} :
         {8'b0, bank, cpu_addr[15:2],
          cpu_be[0] ? 2'd0 : cpu_be[1] ? 2'd1 : cpu_be[2] ? 2'd2 : 2'd3, 2'b00});
endfunction

reg   [1:0] vga_mask;
reg   [1:0] vga_cmp;
reg   [2:0] vga_be;
reg   [7:0] vga_bcnt;
reg   [31:0] vga_data;       // SVGA planar read latches (for Write Mode 1)
reg   [23:0] vga_wr_rem;     // remaining bytes for multi-byte VGA_WRITE
reg   [1:0] vga_bank;

// = 0xA0000-0xBFFFF (VGA: exact region depends on VGA_MODE)
wire vga_rgn = hi4_zero && (cpu_addr[27:17] == 11'h5) && ((cpu_addr[16:15] & vga_mask) == vga_cmp);

function automatic [28:0] packed_fb_ddram_addr(
    input        is_lfb_f,
    input [21:0] addr22_f,
    input  [5:0] wr_seg_f
);
    if (is_lfb_f)
        packed_fb_ddram_addr = (32'h3F80_0000 | {10'b0, addr22_f}) >> 3;
    else
        packed_fb_ddram_addr = (32'h3F80_0000 | {10'b0, wr_seg_f, addr22_f[15:0]}) >> 3;
endfunction

function automatic [63:0] merge64(
    input [63:0] old_d,
    input [63:0] new_d,
    input  [7:0] new_be
);
    integer bi;
    for (bi = 0; bi < 8; bi = bi + 1)
        merge64[8*bi +: 8] = new_be[bi] ? new_d[8*bi +: 8] : old_d[8*bi +: 8];
endfunction

// Single shared posted-write launch mux (avoids 6x task inlining + 2nd FIFO read port)
// Legacy VGA_WRITE talks to vga.v on clk_soc, so it launches and advances only on soc_ph.
// SVGA FB_WRITE talks to DDR3 on clk_cpu and runs at full clk rate.
wire can_launch_wr = (state == IDLE) ||
                     ((state == FB_WRITE) && !fb_wr_hold && !fb_ddram_busy && !fb_shared) ||
                     ((state == VGA_WRITE) && soc_ph && (vga_be == 3'd0));
wire        launch_from_vf_raw = can_launch_wr && !vf_empty;
wire        launch_direct_raw  = 1'b0;
wire [59:0] launch_entry       = vf_head;
wire        launch_is_vga_io   = launch_entry[59];
wire        launch_is_lfb      = launch_entry[58];
wire [21:0] launch_addr22      = launch_entry[57:36];
wire  [3:0] launch_be4         = launch_entry[35:32];
wire [31:0] launch_data32      = launch_entry[31:0];
wire        launch_is_fb       = !launch_is_vga_io && (launch_is_lfb || vga_fb_en);
wire        launch_phase_ok    = launch_is_fb || soc_ph;
wire        launch_from_vf     = launch_from_vf_raw && launch_phase_ok;
wire        launch_direct      = launch_direct_raw  && launch_phase_ok;
(* keep, maxfan = 16 *) wire launch_valid       = launch_from_vf || launch_direct;
(* keep, maxfan = 16 *) wire launch_fb_lo       = (launch_from_vf || launch_direct) && launch_is_fb;
(* keep, maxfan = 16 *) wire launch_fb_hi       = (launch_from_vf || launch_direct) && launch_is_fb;

always @(posedge clk) begin
    if (reset) begin
        shared_enabled <= 0;
        fb_shared <= 0;
        shared_read_left <= 0;
        state <= IDLE;
        mem_path_busy_r <= 1'b0;
        vga_busy <= 0;
        vga_dout_ready <= 0;
        vga_dout <= 0;
        vga_accepted <= 0;
        vga_read <= 0;
        vga_write <= 0;
        vga_pio_write <= 0;
        vga_wr_is_io <= 0;
        vga_write_dword <= 0;
        vga_wr_done <= 0;
        vga_be <= 0;
        vga_wr_rem <= 0;
        fb_ddram_be <= 0;
        fb_read_high_dword <= 0;
        fb_linear <= 0;
        fb_wr_hold <= 0;
        vf_rd_ptr <= 0;
        vf_wr_ptr <= 0;
        vf_cnt <= 0;
    end else begin
        reg vf_push_now;
        reg vf_pop_now;
        vf_push_now = 1'b0;
        vf_pop_now  = 1'b0;

        if (soc_ph) begin
            vga_read <= 0;
            vga_write <= 0;
            vga_pio_write <= 0;
            vga_write_dword <= 0;
        end
        vga_dout_ready <= 0;
        vga_wr_done <= 0;
        vga_accepted <= 0;

        if (launch_valid) begin
            reg [28:0] a0;
            reg  [7:0] b0;
            reg [63:0] d0;
            reg  [1:0] blane;
            reg        hi_dw;
            if ((state == FB_WRITE) || (state == VGA_WRITE))
                vga_wr_done <= 1'b1;
            vf_pop_now = launch_from_vf;
            fb_shared <= 1'b0;
            mem_path_busy_r <= 1'b0;
            vga_busy  <= 1'b1;
            if (launch_fb_lo) begin
                state <= FB_WRITE;
                vga_wr_is_io <= 1'b0;
                fb_linear <= launch_is_lfb;
                if (launch_is_lfb || vga_chain4) begin
                    a0 = packed_fb_ddram_addr(launch_is_lfb, launch_addr22, vga_wr_seg);
                    b0 = launch_addr22[2] ? {launch_be4, 4'b0} : {4'b0, launch_be4};
                    d0 = launch_addr22[2] ? {launch_data32, 32'b0} : {32'b0, launch_data32};
                    fb_ddram_addr <= a0;
                    fb_ddram_be   <= b0;
                    fb_ddram_din[31:0] <= d0[31:0];
                    // Hold 1 cycle to combine with next queued packed write if another write is waiting
                    fb_wr_hold    <= (launch_from_vf && (vf_cnt >= 6'd2)) ||
                                     (launch_from_vf && vga_post_req);
                end else begin
                    blane = launch_be4[0] ? 2'd0 : launch_be4[1] ? 2'd1 : launch_be4[2] ? 2'd2 : 2'd3;
                    hi_dw = launch_be4[1] | launch_be4[3];
                    fb_ddram_addr <= (32'h3F80_0000 | {8'b0, vga_wr_seg, launch_addr22[15:2], blane, 2'b00}) >> 3;
                    fb_ddram_be   <= hi_dw ? {vga_map_mask, 4'b0} : {4'b0, vga_map_mask};
                    fb_wr_hold    <= 1'b0;
                    begin
                        logic [7:0]  pbyte;
                        logic [31:0] pdw;
                        pbyte = launch_be4[0] ? launch_data32[7:0]   :
                                launch_be4[1] ? launch_data32[15:8]  :
                                launch_be4[2] ? launch_data32[23:16] : launch_data32[31:24];
                        pdw   = (vga_write_mode == 2'd1) ? vga_data : {4{pbyte}};
                        fb_ddram_din[31:0] <= hi_dw ? 32'b0 : pdw;
                    end
                end
            end else begin
                state <= VGA_WRITE;
                vga_wr_is_io <= launch_is_vga_io;
                fb_linear <= 1'b0;
                fb_wr_hold <= 1'b0;
                vga_address[16:2] <= launch_addr22[16:2];
                if (!launch_is_vga_io && vga_dword_write_ok && (launch_be4 == 4'hF)) begin
                    vga_address[1:0]    <= 2'd0;
                    vga_write_dword     <= 1'b1;
                    vga_writedata_dword <= launch_data32;
                    vga_be              <= 3'd0;
                    vga_wr_rem          <= 24'd0;
                end else if (launch_be4[0]) begin
                    vga_address[1:0] <= 2'd0;
                    vga_writedata    <= launch_data32[7:0];
                    vga_be           <= launch_be4[3:1];
                    vga_wr_rem       <= launch_data32[31:8];
                    vga_write        <= !launch_is_vga_io;
                    vga_pio_write    <=  launch_is_vga_io;
                end else if (launch_be4[1]) begin
                    vga_address[1:0] <= 2'd1;
                    vga_writedata    <= launch_data32[15:8];
                    vga_be           <= {1'b0, launch_be4[3:2]};
                    vga_wr_rem       <= {8'd0, launch_data32[31:16]};
                    vga_write        <= !launch_is_vga_io;
                    vga_pio_write    <=  launch_is_vga_io;
                end else if (launch_be4[2]) begin
                    vga_address[1:0] <= 2'd2;
                    vga_writedata    <= launch_data32[23:16];
                    vga_be           <= {2'b0, launch_be4[3]};
                    vga_wr_rem       <= {16'd0, launch_data32[31:24]};
                    vga_write        <= !launch_is_vga_io;
                    vga_pio_write    <=  launch_is_vga_io;
                end else begin
                    vga_address[1:0] <= 2'd3;
                    vga_writedata    <= launch_data32[31:24];
                    vga_be           <= 3'd0;
                    vga_wr_rem       <= 24'd0;
                    vga_write        <= !launch_is_vga_io && launch_be4[3];
                    vga_pio_write    <=  launch_is_vga_io && launch_be4[3];
                end
            end
            if (launch_fb_hi) begin
                if (launch_is_lfb || vga_chain4) begin
                    fb_ddram_din[63:32] <= launch_addr22[2] ? launch_data32 : 32'b0;
                end else begin
                    logic        hi_dw_h;
                    logic  [7:0] pbyte_h;
                    logic [31:0] pdw_h;
                    hi_dw_h = launch_be4[1] | launch_be4[3];
                    pbyte_h = launch_be4[0] ? launch_data32[7:0]   :
                              launch_be4[1] ? launch_data32[15:8]  :
                              launch_be4[2] ? launch_data32[23:16] : launch_data32[31:24];
                    pdw_h   = (vga_write_mode == 2'd1) ? vga_data : {4{pbyte_h}};
                    fb_ddram_din[63:32] <= hi_dw_h ? pdw_h : 32'b0;
                end
            end
        end else case (state)
            IDLE: if (vf_empty) begin
                fb_shared <= 0;
                if (cpu_valid && shared_rgn) begin
                    vga_accepted <= 1;
                    vga_busy <= 1;
                    fb_linear <= 1; // Mailbox bytes are packed, never VGA planes.
                    if (!shared_enabled && !shared_unlock) begin
                        // Keep the reserved UMA hole read-only until the stock
                        // driver's activation write, as on ao486.
                        mem_path_busy_r <= 1'b1;
                        if (cpu_write) state <= SHARED_DROP;
                        else begin
                            vga_bcnt <= (cpu_burstcount == 8'd0) ? 8'd1 : cpu_burstcount;
                            state <= UNMAPPED_READ;
                        end
                    end else begin
                        shared_enabled <= 1;
                        fb_shared <= 1;
                        mem_path_busy_r <= 1'b1;
                        fb_ddram_addr <= (32'h3000_0000 | cpu_addr) >> 3;
                        if (cpu_write) begin
                            state <= FB_WRITE;
                            fb_ddram_be <= cpu_addr[2] ? {cpu_be, 4'd0} : {4'd0, cpu_be};
                            fb_ddram_din <= cpu_addr[2] ? {cpu_din, 32'd0} : {32'd0, cpu_din};
                        end else begin
                            state <= FB_READ;
                            fb_read_high_dword <= cpu_addr[2];
                            shared_read_left <= cpu_burstcount == 0 ? 8'd1 : cpu_burstcount;
                        end
                    end
                end else if (cpu_valid && !cpu_write && !vga_rgn && !lfb_rgn &&
                    !ram_in_rgn) begin
                    vga_busy <= 1;
                    mem_path_busy_r <= 1'b1;
                    vga_bcnt <= (cpu_burstcount == 8'd0) ? 8'd1 : cpu_burstcount;
                    state <= UNMAPPED_READ;
                end else if (cpu_valid && (vga_rgn || lfb_rgn) && !cpu_write &&
                             cpu_burstcount > 8'd1) begin
                    vga_accepted <= 1;
                    vga_busy <= 1;
                    mem_path_busy_r <= 1'b1;
                    vga_bcnt <= cpu_burstcount;
                    state <= UNMAPPED_READ;
                end else if (cpu_valid && lfb_rgn && !cpu_write) begin
                    vga_accepted <= 1;
                    vga_busy <= 1;
                    mem_path_busy_r <= 1'b1;
                    fb_linear <= 1;
                    fb_ddram_addr <= (32'h3F80_0000 | {10'b0, cpu_addr[21:0]}) >> 3;
                    state <= FB_READ;
                    fb_read_high_dword <= cpu_addr[2];
                end else if (cpu_valid && vga_rgn && !cpu_write && (vga_fb_en || soc_ph)) begin
                    vga_accepted <= 1;
                    vga_busy <= 1;
                    mem_path_busy_r <= 1'b1;
                    fb_linear <= 0;
                    if (vga_fb_en) begin
                        // SVGA: read back from the DDR3 framebuffer (banked by vga_rd_seg)
                        state <= FB_READ;
                        if (vga_chain4) begin
                            fb_ddram_addr <= framebuffer_byte_address(vga_rd_seg) >> 3;
                            fb_read_high_dword <= cpu_addr[2];
                        end else begin
                            fb_ddram_addr <= framebuffer_byte_address(vga_rd_seg) >> 3;
                            fb_read_high_dword <= cpu_be[1] | cpu_be[3];
                        end
                    end else begin
                        vga_address[16:2] <= cpu_addr[16:2];
                        vga_dout <= 32'd0;
                        if (cpu_be[0]) begin
                            vga_address[1:0] <= 2'd0;
                            vga_be <= cpu_be[3:1];
                        end else if (cpu_be[1]) begin
                            vga_address[1:0] <= 2'd1;
                            vga_be <= {1'b0, cpu_be[3:2]};
                        end else if (cpu_be[2]) begin
                            vga_address[1:0] <= 2'd2;
                            vga_be <= {2'b0, cpu_be[3]};
                        end else begin
                            vga_address[1:0] <= 2'd3;
                            vga_be <= 3'd0;
                        end
                        state <= VGA_READ;
                        vga_read <= 1;
                    end
                end
            end
            FB_WRITE:
                if (fb_wr_hold) begin
                    fb_wr_hold <= 1'b0;
                    if (!vf_empty && !vf_head[59] && (vf_head[58] || (vga_fb_en && vga_chain4))) begin
                        reg [28:0] a1;
                        reg  [7:0] b1;
                        reg [63:0] d1;
                        a1 = packed_fb_ddram_addr(vf_head[58], vf_head[57:36], vga_wr_seg);
                        if (a1 == fb_ddram_addr) begin
                            b1 = vf_head[38] ? {vf_head[35:32], 4'b0} : {4'b0, vf_head[35:32]};
                            d1 = vf_head[38] ? {vf_head[31:0], 32'b0} : {32'b0, vf_head[31:0]};
                            fb_ddram_be  <= fb_ddram_be | b1;
                            fb_ddram_din <= merge64(fb_ddram_din, d1, b1);
                            vf_pop_now = 1'b1;
                        end
                    end
                end else if (!fb_ddram_busy) begin   // DDR3 accepted the write
                    vga_wr_done <= 1;
                    state <= IDLE;
                    mem_path_busy_r <= 1'b0;
                    vga_busy <= 0;
                end
            FB_READ:
                // fb_ddram_rd is held for the whole of this state; DDR3 has
                // accepted the read in the first cycle it reports !busy.
                if (!fb_ddram_busy) state <= FB_READ_WAIT;
            FB_READ_WAIT:
                if (fb_ddram_dout_ready) begin
                    if (!vga_chain4 && !fb_linear) begin
                        // VGA reads load all four plane latches and return the
                        // selected plane. Replication makes the selected byte
                        // available in whichever CPU byte lane requested it.
                        vga_data <= fb_read_high_dword ?
                                      fb_ddram_dout[63:32] : fb_ddram_dout[31:0];
                        case (vga_read_plane)
                            2'd0: vga_dout <= {4{fb_read_high_dword ?
                                                  fb_ddram_dout[39:32] : fb_ddram_dout[7:0]}};
                            2'd1: vga_dout <= {4{fb_read_high_dword ?
                                                  fb_ddram_dout[47:40] : fb_ddram_dout[15:8]}};
                            2'd2: vga_dout <= {4{fb_read_high_dword ?
                                                  fb_ddram_dout[55:48] : fb_ddram_dout[23:16]}};
                            2'd3: vga_dout <= {4{fb_read_high_dword ?
                                                  fb_ddram_dout[63:56] : fb_ddram_dout[31:24]}};
                        endcase
                    end else begin
                        // CPU dword = high/low half of the 64-bit DDR3 word it addressed
                        vga_dout <= fb_read_high_dword ?
                                      fb_ddram_dout[63:32] : fb_ddram_dout[31:0];
                    end
                    vga_dout_ready <= 1;
                    if (fb_shared && shared_read_left > 1) begin
                        // I-cache line reads still need every dword response,
                        // even though the shared line is never installed.
                        shared_read_left <= shared_read_left - 1'b1;
                        fb_ddram_addr <= fb_ddram_addr + {28'd0, fb_read_high_dword};
                        fb_read_high_dword <= !fb_read_high_dword;
                        state <= FB_READ;
                    end else begin
                        state <= IDLE;
                        mem_path_busy_r <= 1'b0;
                        vga_busy <= 0;
                    end
                end
            UNMAPPED_READ: begin
                vga_dout <= 32'hFFFF_FFFF;
                vga_dout_ready <= 1;
                if (vga_bcnt <= 1) begin
                    vga_bcnt <= 0;
                    state <= IDLE;
                    mem_path_busy_r <= 1'b0;
                    vga_busy <= 0;
                end else begin
                    vga_bcnt <= vga_bcnt - 1'd1;
                end
            end
            SHARED_DROP: begin
                state <= IDLE;
                mem_path_busy_r <= 1'b0;
                vga_busy <= 0;
            end
            VGA_READ:
                if (soc_ph && !vga_read) begin
                    case (vga_address[1:0])
                        2'd0: vga_dout[7:0]   <= vga_readdata;
                        2'd1: vga_dout[15:8]  <= vga_readdata;
                        2'd2: vga_dout[23:16] <= vga_readdata;
                        2'd3: vga_dout[31:24] <= vga_readdata;
                    endcase
                    if (vga_be == 3'd0) begin
                        vga_dout_ready <= 1;
                        state <= IDLE;
                        mem_path_busy_r <= 1'b0;
                        vga_busy <= 0;
                    end else begin
                        vga_address[1:0] <= vga_address[1:0] + 2'd1;
                        vga_read <= vga_be[0];
                        vga_be <= {1'b0, vga_be[2:1]};
                    end
                end
            VGA_WRITE: begin
                // Zero-bubble back-to-back byte stepping into synchronous M10K vga_plane_ram (on clk_soc)!
                if (soc_ph) begin
                    if (vga_be != 3'd0) begin
                        vga_write        <= !vga_wr_is_io && vga_be[0];
                        vga_pio_write    <=  vga_wr_is_io && vga_be[0];
                        vga_be           <= {1'b0, vga_be[2:1]};
                        vga_address[1:0] <= vga_address[1:0] + 2'd1;
                        vga_writedata    <= vga_wr_rem[7:0];
                        vga_wr_rem       <= {8'h00, vga_wr_rem[23:8]};
                    end else begin
                        vga_wr_done <= 1;
                        vga_wr_is_io <= 1'b0;
                        state <= IDLE;
                        mem_path_busy_r <= 1'b0;
                        vga_busy <= 0;
                    end
                end
            end
            default: ;
        endcase
        // synthesis translate_off
        if (mem_path_busy_r !== mem_path_busy_ref)
            $fatal(1, "main_memory: mem_path_busy_r=%b != ref=%b state=%0d fb_shared=%b",
                   mem_path_busy_r, mem_path_busy_ref, state, fb_shared);
        // synthesis translate_on

        if ((vga_post_req || vga_io_post_req) && !launch_direct) begin
            vf_mem[vf_wr_ptr] <= {vga_io_post_req, lfb_rgn && !vga_io_post_req, cpu_addr[21:0], cpu_be, cpu_din};
            vf_wr_ptr         <= vf_wr_ptr + VF_ABITS'(1);
            vf_push_now       = 1'b1;
        end
        if (vf_pop_now) begin
            vf_rd_ptr <= vf_rd_ptr + VF_ABITS'(1);
        end
        vf_cnt <= vf_cnt + (vf_push_now ? (VF_ABITS+1)'(1) : (VF_ABITS+1)'(0)) - (vf_pop_now ? (VF_ABITS+1)'(1) : (VF_ABITS+1)'(0));
    end
end

always @(posedge clk) begin
	case (vga_memmode)
		3'b100:		// 128K
			begin
				vga_mask <= 2'b00;
				vga_cmp  <= 2'b00;
			end

		3'b101:		// lower 64K
			begin
				vga_mask <= 2'b10;
				vga_cmp  <= 2'b00;
			end

		3'b110:		// 3rd 32K
			begin
				vga_mask <= 2'b11;
				vga_cmp  <= 2'b10;
			end

		3'b111:		// top 32K
			begin
				vga_mask <= 2'b11;
				vga_cmp  <= 2'b11;
			end

		default :	// disable VGA RAM
			begin
				vga_mask <= 2'b00;
				vga_cmp  <= 2'b11;
			end
	endcase
end

endmodule
