`timescale 1ns / 1ns

module emu
(
	input         CLK_50M,
	input         RESET,
	inout  [48:0] HPS_BUS,

	output        CLK_VIDEO,
	output        CE_PIXEL,
	output [12:0] VIDEO_ARX,
	output [12:0] VIDEO_ARY,

	output  [7:0] VGA_R,
	output  [7:0] VGA_G,
	output  [7:0] VGA_B,
	output        VGA_HS,
	output        VGA_VS,
	output        VGA_DE,
	output        VGA_F1,
	output  [1:0] VGA_SL,
	output        VGA_SCALER,
	output        VGA_DISABLE,

	input  [11:0] HDMI_WIDTH,
	input  [11:0] HDMI_HEIGHT,
	output        HDMI_FREEZE,
	output        HDMI_BLACKOUT,
	output        HDMI_BOB_DEINT,

`ifdef MISTER_FB
	output        FB_EN,
	output  [4:0] FB_FORMAT,
	output [11:0] FB_WIDTH,
	output [11:0] FB_HEIGHT,
	output [31:0] FB_BASE,
	output [13:0] FB_STRIDE,
	input         FB_VBL,
	input         FB_LL,
	output        FB_FORCE_BLANK,
`ifdef MISTER_FB_PALETTE
	output        FB_PAL_CLK,
	output  [7:0] FB_PAL_ADDR,
	output [23:0] FB_PAL_DOUT,
	input  [23:0] FB_PAL_DIN,
	output        FB_PAL_WR,
`endif
`endif

	output        LED_USER,
	output  [1:0] LED_POWER,
	output  [1:0] LED_DISK,
	output  [1:0] BUTTONS,

	input         CLK_AUDIO,
	output [15:0] AUDIO_L,
	output [15:0] AUDIO_R,
	output        AUDIO_S,
	output  [1:0] AUDIO_MIX,

	inout   [3:0] ADC_BUS,

	output        SD_SCK,
	output        SD_MOSI,
	input         SD_MISO,
	output        SD_CS,
	input         SD_CD,

	output        DDRAM_CLK,
	input         DDRAM_BUSY,
	output  [7:0] DDRAM_BURSTCNT,
	output [28:0] DDRAM_ADDR,
	input  [63:0] DDRAM_DOUT,
	input         DDRAM_DOUT_READY,
	output        DDRAM_RD,
	output [63:0] DDRAM_DIN,
	output  [7:0] DDRAM_BE,
	output        DDRAM_WE,

	output        SDRAM_CLK,
	output        SDRAM_CKE,
	output [12:0] SDRAM_A,
	output  [1:0] SDRAM_BA,
	inout  [15:0] SDRAM_DQ,
	output        SDRAM_DQML,
	output        SDRAM_DQMH,
	output        SDRAM_nCS,
	output        SDRAM_nCAS,
	output        SDRAM_nRAS,
	output        SDRAM_nWE,

	input         UART_CTS,
	output        UART_RTS,
	input         UART_RXD,
	output        UART_TXD,
	output        UART_DTR,
	input         UART_DSR,

	input   [6:0] USER_IN,
	output  [6:0] USER_OUT,

	input         OSD_STATUS,

	input         DBG_REG_WR,
	input   [5:0] DBG_REG_WADDR,
	input  [31:0] DBG_REG_WDATA,
	input   [5:0] DBG_REG_RADDR,
	output [31:0] DBG_REG_RDATA
);

localparam CLOCK_RATE_HZ = 90_000_000;
localparam SOC_CLOCK_RATE_HZ = CLOCK_RATE_HZ / 2;
localparam VGA_CLOCK_RATE_HZ = 90_000_000;
`ifdef Z486_DISABLE_HW_DEBUG
localparam bit ENABLE_HW_DEBUG = 1'b0;
`else
localparam bit ENABLE_HW_DEBUG = 1'b0;
`endif
localparam DCACHE_SET_BITS = 8;   // dcache size: 8 = 16KB (64 sets x 4 ways x 64B, backed by 64-bit DDR3)
localparam DCACHE_LINE_WRAP = 1'b1; // the DDR3 backend wraps 64B line reads via split-burst CWF
localparam ICACHE_SET_BITS = 8;   // icache size: 8 = 16KB (128 sets x 2 ways x 64B)
localparam ENABLE_X87 = 1'b1;     // Experimental x87 sidecar build
localparam ENABLE_CMS = 1'b0;     // Save about 1K ALMs; OPL2/3 remains available.

`include "build_id.v"
localparam CONF_STR = {
	"Z486;UART115200:4000000 (Turbo 115200),MIDI;",
	"S0,IMGIMAVFD,Floppy A:;",
	"S1,IMGIMAVFD,Floppy B:;",
	"O12,Write Protect,None,A:,B:,A: & B:;",
	"-;",
	"S2,VHD,IDE 0-0;",
	"S3,VHD,IDE 0-1;",
	"-;",
	"S4,VHDISOCUECHD,IDE 1-0;",
	"S5,VHDISOCUECHD,IDE 1-1;",
	"-;",
	"P1,Audio & Video;",
	"P1-;",
	"P1OMN,Aspect ratio,Original,Full Screen,[ARC1],[ARC2];",
	"P1O4,VSync,60Hz,Variable;",
	"P1O8,16/24bit mode,BGR,RGB;",
	"P1O9,16bit format,1555,565;",
	"P1oDE,Scale,Normal,V-Integer,Narrower HV-Integer,Wider HV-Integer;",
	"P1oN,Border,No,Yes;",
	"P1-;",
	"P1oS,FM mode,OPL3,OPL2 compatibility;",
	"P1OIJ,PC Speaker Volume,1,2,3,4;",
	"P1OKL,Audio Boost,No,2x,4x;",
	"P1oBC,Stereo Mix,none,25%,50%,100%;",
	"P1oO,SB Swap L/R,Off,On;",
	"P1OP,MT32 Volume Ctl,MIDI,Line-In;",
	"-;",
	"P2,Hardware;",
	"P2o01,Boot 1st,Floppy/Hard Disk,Floppy,Hard Disk,CD-ROM;",
	"P2o23,Boot 2nd,NONE,Floppy,Hard Disk,CD-ROM;",
	"P2o45,Boot 3rd,NONE,Floppy,Hard Disk,CD-ROM;",
	"P2-;",
	"P2o6,IDE 1-0 CD Hot-Swap,Yes,No;",
	"P2o7,IDE 1-1 CD Hot-Swap,No,Yes;",
	"P2-;",
	"P2oTU,RAM Size,64MB,128MB,16MB,32MB;", // Lowercase 'o' maps T/U to status[62:61].
	"P2-;",
	"P2O[100:98],CPU Speed,Full,56 MHz,30 MHz,15 MHz,6 MHz,5 MHz,4 MHz,3 MHz;",
	"P2O[96],L1 Cache,On,Off;",
	"P2O[97],x87 FPU,On,Off (at reset);",
	"P2O[95],CPU Pipeline,Fast,Compatible;",
	"P2-;",
	"P2O[102:101],NE2000 Network,Off,300h IRQ 3,300h IRQ 9;",
	"P2-;",
  "P2OCE,Joystick Type,2 Buttons,4 Buttons,Gravis Pro,None,CH Flightst., Thrustmaster;",
	"P2oFG,Joystick Mode,2 Joysticks,2 Sticks,2 Wheels,4-axes Wheel;",
	"P2oQR,Joystick Axes,Timed,Count 8+141,Count 0+256,Count 6+256;",
	"P2oH,Joystick 1,Enabled,Disabled;",
	"P2oI,Joystick 2,Enabled,Disabled;",
	"h0P3,MT32-pi;",
	"h0P3-;",
	"h0P3O[85],Use MT32-pi,Yes,No;",
	"h0P3O[94:93],Show Info,No,Yes,LCD-On(non-FB),LCD-Auto(non-FB);",
	"h0P3-;",
	"h0P3-,Default Config:;",
	"h0P3O[86],Synth,FluidSynth,Munt;",
	"h0P3O[88:87],Munt ROM,MT-32 v1,MT-32 v2,CM-32L;",
	"h0P3O[92:89],SoundFont,0,1,2,3,4,5,6,7;",
	"h0P3-;",
	"h0P3R[84],Reset Hanging Notes;",
	"-;",
	"R0,Reset and apply HDD;",
	"I,",
	"MT32-pi: SoundFont #0,",
	"MT32-pi: SoundFont #1,",
	"MT32-pi: SoundFont #2,",
	"MT32-pi: SoundFont #3,",
	"MT32-pi: SoundFont #4,",
	"MT32-pi: SoundFont #5,",
	"MT32-pi: SoundFont #6,",
	"MT32-pi: SoundFont #7,",
	"MT32-pi: MT-32 v1,",
	"MT32-pi: MT-32 v2,",
	"MT32-pi: CM-32L,",
	"MT32-pi: Unknown mode;",
	"V,v",`BUILD_DATE
};

wire        clk_sys;
wire        clk_sdram;
wire        clk_soc;
wire        clk_vga;
wire        pll_locked;
wire        reset_async = RESET | ~pll_locked;
wire        core_soft_reset_req;
wire        reset_req = buttons[1] | status[0];
reg  [2:0]  reset_sync_r = 3'b111;
reg  [2:0]  reset_soc_r = 3'b111;

wire [127:0] status;
wire  [2:0] cpu_speed_osd = status[100:98]; // Keep status[9:8] aligned with ao486 video flags.
wire  [1:0] buttons;
wire [10:0] ps2_key;
wire [24:0] ps2_mouse;
wire [15:0] ps2_mouse_ext;
wire        ps2_kbd_clk_out;
wire        ps2_kbd_data_out;
wire        ps2_kbd_clk_in;
wire        ps2_kbd_data_in;
wire        ps2_mouse_clk_out;
wire        ps2_mouse_data_out;
wire        ps2_mouse_clk_in;
wire        ps2_mouse_data_in;

wire        core_ce_pixel;
wire  [7:0] core_r;
wire  [7:0] core_g;
wire  [7:0] core_b;
wire        core_hs;
wire        core_vs;
wire        core_de;
wire        video_f60;
// SVGA framebuffer descriptor from vga.v (via system) -> MiSTer HPS framebuffer
wire [19:0] vga_start_addr;
wire  [8:0] vga_width;
wire [10:0] vga_height;
wire  [8:0] vga_stride;
wire  [3:0] vga_flags;
wire        vga_off;
wire  [7:0] vga_pal_a;
wire [17:0] vga_pal_d;
wire        vga_pal_we;
wire  [7:0] clean_r;
wire  [7:0] clean_g;
wire  [7:0] clean_b;
wire        clean_hs;
wire        clean_vs;
wire        clean_de;
wire  [7:0] gamma_r;
wire  [7:0] gamma_g;
wire  [7:0] gamma_b;
wire        gamma_hs;
wire        gamma_vs;
wire        gamma_de;
wire [15:0] core_audio_l;
wire [15:0] core_audio_r;
wire        core_active;
wire        core_bios_loaded;
wire        core_first_instruction;
wire  [7:0] core_dbg_uart_byte;
wire        core_dbg_uart_we;
wire  [8:0] sample_cms_l;
wire  [8:0] sample_cms_r;
wire [15:0] sample_sb_l;
wire [15:0] sample_sb_r;
wire [15:0] sample_opl_l;
wire [15:0] sample_opl_r;
wire        speaker_out;
wire        speaker_out_audio;
wire        sbp;
wire  [4:0] vol_master_l;
wire  [4:0] vol_master_r;
wire  [4:0] vol_voice_l;
wire  [4:0] vol_voice_r;
wire  [4:0] vol_cd_l;
wire  [4:0] vol_cd_r;
wire  [4:0] vol_midi_l;
wire  [4:0] vol_midi_r;
wire  [4:0] vol_line_l;
wire  [4:0] vol_line_r;
wire  [1:0] vol_spk;
wire  [4:0] vol_en;
reg  [16:0] spk_out;
reg  [18:0] mix_tmp_l;
reg  [18:0] mix_tmp_r;
wire [15:0] mix_dry_l;
wire [15:0] mix_dry_r;
reg   [8:0] dc_div = 0;
reg         dc_ce = 0;         // CLK_AUDIO / 512 = 48 kHz
reg  [15:0] core_audio_l_r;
reg  [15:0] core_audio_r_r;
wire        dummy_sd_clk;
wire        dummy_sd_cmd;
wire  [3:0] dummy_sd_dat;
wire  [8:0] unused_mouse_host_cmd;
wire [35:0] ext_bus;
wire [21:0] gamma_bus;
wire [12:0] arx;
wire [12:0] ary;
wire        mt32_available;
wire        mt32_newmode;
wire [15:0] status_menumask = {14'd0, mt32_newmode, mt32_available};
wire [127:0] status_in = 128'd0;
wire        status_set = 1'b0;
wire        info_req;
wire [7:0]  info;
wire [2:0]  ps2_kbd_led_status = 3'b000;
wire [2:0]  ps2_kbd_led_use = 3'b000;
wire        video_rotated = 1'b0;
wire        new_vmode = status[4];
wire [31:0] joystick_0;
wire [31:0] joystick_1;
wire [31:0] joystick_2;
wire [31:0] joystick_3;
wire [31:0] joystick_4;
wire [31:0] joystick_5;
wire [15:0] joystick_l_analog_0;
wire [15:0] joystick_l_analog_1;
wire [15:0] joystick_l_analog_2;
wire [15:0] joystick_l_analog_3;
wire [15:0] joystick_l_analog_4;
wire [15:0] joystick_l_analog_5;
wire [15:0] joystick_r_analog_0;
wire [15:0] joystick_r_analog_1;
wire [15:0] joystick_r_analog_2;
wire [15:0] joystick_r_analog_3;
wire [15:0] joystick_r_analog_4;
wire [15:0] joystick_r_analog_5;
wire [7:0]  paddle_0;
wire [7:0]  paddle_1;
wire [7:0]  paddle_2;
wire [7:0]  paddle_3;
wire [7:0]  paddle_4;
wire [7:0]  paddle_5;
wire [8:0]  spinner_0;
wire [8:0]  spinner_1;
wire [8:0]  spinner_2;
wire [8:0]  spinner_3;
wire [8:0]  spinner_4;
wire [8:0]  spinner_5;

// PC gameport joystick mapping, based on ao486.
reg  [1:0]  joystick_dis;
wire [13:0] joystick_dig_1;
wire [13:0] joystick_dig_2;
wire [15:0] joystick_ana_1;
wire [15:0] joystick_ana_2;
wire [2:0]  joystick_mode;
wire [1:0]  joystick_timed;

reg  [7:0]  ja_1x;
reg  [7:0]  ja_1y;
reg  [7:0]  ja_2x;
reg  [7:0]  ja_2y;
reg  [13:0] dig_mask;

always @(*) begin
    ja_1x = joystick_l_analog_0[7:0];
    ja_1y = joystick_l_analog_0[15:8];
    ja_2x = joystick_l_analog_1[7:0];
    ja_2y = joystick_l_analog_1[15:8];

    dig_mask = 14'h3FFF;
    joystick_dis = status[50:49];

    case (status[48:47])
        2'd1: begin
            // 2 Sticks: use player 1 right stick as joystick 2 axes.
            ja_2x = joystick_r_analog_0[7:0];
            ja_2y = joystick_r_analog_0[15:8];
            joystick_dis[1] = status[49];
        end

        2'd2: begin
            // 2 Wheels: combine left/right pedal axes and mask digital directions.
            ja_1y = 8'd0;
            if (joystick_l_analog_0[15]) ja_1y = joystick_l_analog_0[15:8];
            if (joystick_r_analog_0[15]) ja_1y = ja_1y - joystick_r_analog_0[15:8];

            ja_2y = 8'd0;
            if (joystick_l_analog_1[15]) ja_2y = joystick_l_analog_1[15:8];
            if (joystick_r_analog_1[15]) ja_2y = ja_2y - joystick_r_analog_1[15:8];

            dig_mask[3:0] = 4'd0;
        end

        2'd3: begin
            // 4-axes Wheel: use right stick for extra axes and mask digital directions.
            ja_1y = joystick_l_analog_0[15] ? {joystick_l_analog_0[14:8] + 7'd63, 1'b0} : 8'd127;
            ja_2y = joystick_r_analog_0[15] ? {joystick_r_analog_0[14:8] + 7'd63, 1'b0} : 8'd127;
            ja_2x = joystick_r_analog_0[7]  ? {joystick_r_analog_0[6:0]  + 7'd63, 1'b0} : 8'd127;

            dig_mask[3:0] = 4'd0;
            joystick_dis[1] = status[49];
        end

        default: begin
            // 2 Joysticks.
        end
    endcase
end

assign joystick_dig_1  = joystick_0[13:0] & dig_mask;
assign joystick_dig_2  = status[47] ? 14'd0 : (joystick_1[13:0] & dig_mask);
assign joystick_ana_1  = {ja_1y, ja_1x};
assign joystick_ana_2  = {ja_2y, ja_2x};
assign joystick_mode   = status[14:12];
assign joystick_timed  = status[59:58];

wire        forced_scandoubler;
wire        direct_video;
wire        ioctl_download;
wire [15:0] ioctl_index;
wire        ioctl_wr;
wire [26:0] ioctl_addr;
wire [15:0] ioctl_dout;
wire        ioctl_wait;
wire        ioctl_upload;
wire        ioctl_rd;
wire [31:0] ioctl_file_ext;
wire [15:0] sdram_sz;
// Guest RAM resides in DE10-Nano HPS DDR3 (128 MiB window 0x2800_0000..0x2FFF_FFFF),
// so all 16/32/64/128 MB OSD sizes are always available with no SDRAM daughterboard.
wire [1:0] detected_ram_size = 2'd3;
// RAM Size lists 64MB first so a cleared status (no saved config) gives
// 64MB; the option index is the 0-3 = 16/32/64/128MB size code plus 2.
wire [1:0] selected_ram_size = status[62:61] + 2'd2;
wire [1:0] configured_ram_size = selected_ram_size > detected_ram_size
                               ? detected_ram_size : selected_ram_size;
wire [64:0] rtc;
wire [32:0] timestamp;
wire [7:0]  uart_mode;
wire [31:0] uart_speed;
// Main_MiSTer modes: 1 = PPP/Modem, 2 = Console, 3+ = MIDI/MidiLink.
wire        com3_mode = (uart_mode == 8'd1) || (uart_mode == 8'd2);
wire        debug_uart_tx;
wire        debug_uart_busy;
wire        mpu_uart_tx;
wire        com3_tx;
wire        com3_rts_n;
wire        com3_dtr_n;
reg   [7:0] debug_uart_data;
reg         debug_uart_wr;
reg   [7:0] debug_uart_fifo [0:255];
reg   [7:0] debug_uart_fifo_wr;
reg   [7:0] debug_uart_fifo_rd;
reg   [8:0] debug_uart_fifo_count;
reg         debug_uart_enqueue;
reg         debug_uart_dequeue;
reg         debug_uart_banner_active;
reg   [4:0] debug_uart_banner_index;
reg         debug_uart_reset_d;
wire [15:0] mgmt_din;
wire [15:0] mgmt_dout;
wire [15:0] mgmt_addr;
wire        mgmt_rd;
wire        mgmt_wr;
wire  [7:0] mgmt_req;
wire  [7:0] core_mgmt_req;

function [7:0] debug_banner_char;
	input [4:0] index;
	begin
		case(index)
			5'd0:  debug_banner_char = "Z";
			5'd1:  debug_banner_char = "3";
			5'd2:  debug_banner_char = "8";
			5'd3:  debug_banner_char = "6";
			5'd4:  debug_banner_char = " ";
			5'd5:  debug_banner_char = "s";
			5'd6:  debug_banner_char = "t";
			5'd7:  debug_banner_char = "a";
			5'd8:  debug_banner_char = "r";
			5'd9:  debug_banner_char = "t";
			5'd10: debug_banner_char = 8'h0D;
			default: debug_banner_char = 8'h0A;
		endcase
	end
endfunction

assign gamma_bus = 'z;
pll pll
(
	.refclk   (CLK_50M),
	.rst      (1'b0),
	.outclk_0 (clk_sys),
	.outclk_1 (clk_sdram),
	.outclk_2 (clk_soc),
	.outclk_3 (clk_vga),
	.locked   (pll_locked)
);

always @(posedge clk_sys or posedge reset_async) begin
	if (reset_async)
		reset_sync_r <= 3'b111;
	else if (reset_req)
		reset_sync_r <= 3'b111;
	else
		reset_sync_r <= {reset_sync_r[1:0], 1'b0};
end

always @(posedge clk_soc or posedge reset_async) begin
	if (reset_async)
		reset_soc_r <= 3'b111;
	else if (reset_req)
		reset_soc_r <= 3'b111;
	else
		reset_soc_r <= {reset_soc_r[1:0], 1'b0};
end

hps_io #(
	.CONF_STR(CONF_STR),
	.CONF_STR_BRAM(0),
	.PS2DIV(1000),
	.PS2WE(1),
	.WIDE(1)
) hps_io
(
	.clk_sys           (clk_soc),
	.HPS_BUS           (HPS_BUS),
	.joystick_0        (joystick_0),
	.joystick_1        (joystick_1),
	.joystick_2        (joystick_2),
	.joystick_3        (joystick_3),
	.joystick_4        (joystick_4),
	.joystick_5        (joystick_5),
	.joystick_l_analog_0(joystick_l_analog_0),
	.joystick_l_analog_1(joystick_l_analog_1),
	.joystick_l_analog_2(joystick_l_analog_2),
	.joystick_l_analog_3(joystick_l_analog_3),
	.joystick_l_analog_4(joystick_l_analog_4),
	.joystick_l_analog_5(joystick_l_analog_5),
	.joystick_r_analog_0(joystick_r_analog_0),
	.joystick_r_analog_1(joystick_r_analog_1),
	.joystick_r_analog_2(joystick_r_analog_2),
	.joystick_r_analog_3(joystick_r_analog_3),
	.joystick_r_analog_4(joystick_r_analog_4),
	.joystick_r_analog_5(joystick_r_analog_5),
	.joystick_0_rumble (16'd0),
	.joystick_1_rumble (16'd0),
	.joystick_2_rumble (16'd0),
	.joystick_3_rumble (16'd0),
	.joystick_4_rumble (16'd0),
	.joystick_5_rumble (16'd0),
	.paddle_0          (paddle_0),
	.paddle_1          (paddle_1),
	.paddle_2          (paddle_2),
	.paddle_3          (paddle_3),
	.paddle_4          (paddle_4),
	.paddle_5          (paddle_5),
	.spinner_0         (spinner_0),
	.spinner_1         (spinner_1),
	.spinner_2         (spinner_2),
	.spinner_3         (spinner_3),
	.spinner_4         (spinner_4),
	.spinner_5         (spinner_5),
	.status            (status),
	.buttons           (buttons),
	.ps2_key           (ps2_key),
	.ps2_kbd_clk_out   (ps2_kbd_clk_out),
	.ps2_kbd_data_out  (ps2_kbd_data_out),
	.ps2_kbd_clk_in    (ps2_kbd_clk_in),
	.ps2_kbd_data_in   (ps2_kbd_data_in),
	.ps2_kbd_led_status(ps2_kbd_led_status),
	.ps2_kbd_led_use   (ps2_kbd_led_use),
	.ps2_mouse_clk_out (ps2_mouse_clk_out),
	.ps2_mouse_data_out(ps2_mouse_data_out),
	.ps2_mouse_clk_in  (ps2_mouse_clk_in),
	.ps2_mouse_data_in (ps2_mouse_data_in),
	.ps2_mouse         (ps2_mouse),
	.ps2_mouse_ext     (ps2_mouse_ext),
	.forced_scandoubler(forced_scandoubler),
	.direct_video      (direct_video),
	.video_rotated     (video_rotated),
	.new_vmode         (new_vmode),
	.gamma_bus         (gamma_bus),
	.status_in         (status_in),
	.status_set        (status_set),
	.status_menumask   (status_menumask),
	.info_req          (info_req),
	.info              (info),
	.ioctl_download    (ioctl_download),
	.ioctl_index       (ioctl_index),
	.ioctl_wr          (ioctl_wr),
	.ioctl_addr        (ioctl_addr),
	.ioctl_dout        (ioctl_dout),
	.ioctl_upload      (ioctl_upload),
	.ioctl_upload_req  (1'b0),
	.ioctl_upload_index(8'd0),
	.ioctl_din         (16'd0),
	.ioctl_rd          (ioctl_rd),
	.ioctl_file_ext    (ioctl_file_ext),
	.ioctl_wait        (ioctl_wait),
	.sdram_sz          (sdram_sz),
	.RTC               (rtc),
	.TIMESTAMP         (timestamp),
	.uart_mode         (uart_mode),
	.uart_speed        (uart_speed),
	.EXT_BUS           (ext_bus)
);

hps_ext hps_ext
(
    .clk_sys           (clk_soc),
    .EXT_BUS           (ext_bus),

    .ext_din           (mgmt_din),
    .ext_dout          (mgmt_dout),
    .ext_addr          (mgmt_addr),
    .ext_rd            (mgmt_rd),
    .ext_wr            (mgmt_wr),

    .cdda_req          (cdda_req),
    .cdda_wr           (cdda_wr),
    .cdda_dout         (cdda_dout),

    .ext_midi          (),
    .ext_req           (mgmt_req),
    .ext_hotswap       (status[39:38])
);

wire guest_mem_busy;
wire [31:0] guest_mem0_addr;
wire [31:0] guest_mem0_din;
wire [31:0] guest_mem0_dout;
wire        guest_mem0_resp_valid;
wire [127:0] guest_mem0_line_dout;
wire        guest_mem0_line_resp_valid;
wire  [3:0] guest_mem0_be;
wire  [7:0] guest_mem0_burstcount;
wire        guest_mem0_line_read;
wire        guest_mem0_ready;
wire        guest_mem0_valid;
wire        guest_mem0_write;
wire [31:0] guest_mem1_addr;
wire [31:0] guest_mem1_din;
wire [31:0] guest_mem1_dout;
wire        guest_mem1_resp_valid;
wire  [3:0] guest_mem1_be;
wire  [7:0] guest_mem1_burstcount;
wire        guest_mem1_ready;
wire        guest_mem1_valid;
wire        guest_mem1_write;

wire        core_mem0_valid;
wire        core_mem0_ready;
wire        core_mem1_valid;
wire        core_mem1_ready;
wire        core_ddram_rd;
wire        core_ddram_we;
wire  [7:0] core_ddram_burstcnt;
wire        core_ddram_busy;
wire [28:0] core_ddram_addr;
wire [63:0] core_ddram_dout;
wire        core_ddram_dout_ready;
wire [63:0] core_ddram_din;
wire  [7:0] core_ddram_be;
wire        fb_ddram_rd;
wire        fb_ddram_we;
wire        fb_ddram_busy;

wire        dbg_mem2_valid;
wire        dbg_mem2_ready;
wire [31:0] dbg_mem2_addr;
wire [31:0] dbg_mem2_dout;
wire        dbg_mem2_resp_valid;

wire        clk_cpu_ce;
wire        clk_cpu;
wire        dbg_frozen;
wire  [2:0] core_boot_stage;
wire  [7:0] core_post_code;
wire [15:0] core_cpu_cs;
wire [31:0] core_cpu_eip;
wire  [4:0] hw_dbg_sel;
wire [31:0] hw_dbg_data;
wire        hw_dbg_issue_valid;
wire [31:0] hw_dbg_issue_eip;
wire [15:0] hw_dbg_issue_cs;
wire [11:0] hw_dbg_uip;
wire        hw_dbg_event_valid;
wire  [7:0] hw_dbg_event_vector;
wire        hw_dbg_exc_valid;
wire  [7:0] hw_dbg_exc_vector;
wire        hw_dbg_halted;
wire        hw_dbg_triple_fault;
wire        hw_dbg_fetch_valid;
wire [31:0] hw_dbg_fetch_eip;

wire        dbg_run = !reset_sync_r[2] && !status[0] && !ioctl_download &&
                      core_bios_loaded && !core_soft_reset_req;

generate
if (ENABLE_HW_DEBUG) begin : gen_cpu_clk_gate
	z486_cpu_clock_gate u_cpu_clk_gate (
		.clk_in (clk_sys),
		.ce     (clk_cpu_ce),
		.clk_out(clk_cpu)
	);
end else begin : gen_cpu_clk_direct
	assign clk_cpu = clk_sys;
end
endgenerate

z486_hw_debug #(
	.ENABLE_HW_DEBUG(ENABLE_HW_DEBUG),
	.TRACE_LOG2_DEPTH(9),
	.CLOCK_RATE_HZ(CLOCK_RATE_HZ)
) u_hw_debug (
	.clk                 (clk_sys),
	.reset               (reset_sync_r[2]),
	.run                 (dbg_run),
	.guest_ram_size_code (configured_ram_size),
	.boot_stage          (core_boot_stage),
	.bios_loaded         (core_bios_loaded),
	.first_instruction   (core_first_instruction),
	.post_code           (core_post_code),
	.mgmt_active         (mgmt_rd | mgmt_wr),
	.core_mgmt_req       (core_mgmt_req),
	.bus_mgmt_req        (mgmt_req),
	.reg_wr              (DBG_REG_WR),
	.reg_waddr           (DBG_REG_WADDR),
	.reg_wdata           (DBG_REG_WDATA),
	.reg_raddr           (DBG_REG_RADDR),
	.reg_rdata           (DBG_REG_RDATA),
	.clk_cpu_ce          (clk_cpu_ce),
	.dbg_frozen          (dbg_frozen),
	.bus_sdram_busy      (guest_mem_busy),
	.core_mem0_valid     (core_mem0_valid),
	.core_mem0_ready     (core_mem0_ready),
	.core_mem0_write     (guest_mem0_write),
	.core_mem0_burstcount(guest_mem0_burstcount),
	.bus_mem0_valid      (guest_mem0_valid),
	.bus_mem0_ready      (guest_mem0_ready),
	.bus_mem0_resp_valid (guest_mem0_resp_valid),
	.bus_mem0_line_resp_valid(guest_mem0_line_resp_valid),
	.core_mem1_valid     (core_mem1_valid),
	.core_mem1_ready     (core_mem1_ready),
	.core_mem1_write     (guest_mem1_write),
	.core_mem1_burstcount(guest_mem1_burstcount),
	.bus_mem1_valid      (guest_mem1_valid),
	.bus_mem1_ready      (guest_mem1_ready),
	.bus_mem1_resp_valid (guest_mem1_resp_valid),
	.dbg_mem2_valid      (dbg_mem2_valid),
	.dbg_mem2_ready      (dbg_mem2_ready),
	.dbg_mem2_addr       (dbg_mem2_addr),
	.dbg_mem2_dout       (dbg_mem2_dout),
	.dbg_mem2_resp_valid (dbg_mem2_resp_valid),
	.core_ddram_rd       (core_ddram_rd),
	.core_ddram_we       (core_ddram_we),
	.core_ddram_burstcnt (core_ddram_burstcnt),
	.core_ddram_busy     (core_ddram_busy),
	.bus_ddram_rd        (fb_ddram_rd),
	.bus_ddram_we        (fb_ddram_we),
	.bus_ddram_busy      (fb_ddram_busy),
	.bus_ddram_dout_ready(core_ddram_dout_ready),
	.cpu_dbg_sel         (hw_dbg_sel),
	.cpu_dbg_data        (hw_dbg_data),
	.cpu_cs              (core_cpu_cs),
	.cpu_eip             (core_cpu_eip),
	.cpu_issue_valid     (hw_dbg_issue_valid),
	.cpu_issue_eip       (hw_dbg_issue_eip),
	.cpu_issue_cs        (hw_dbg_issue_cs),
	.cpu_uip             (hw_dbg_uip),
	.cpu_event_valid     (hw_dbg_event_valid),
	.cpu_event_vector    (hw_dbg_event_vector),
	.cpu_exc_valid       (hw_dbg_exc_valid),
	.cpu_exc_vector      (hw_dbg_exc_vector),
	.cpu_halted          (hw_dbg_halted),
	.cpu_triple_fault    (hw_dbg_triple_fault),
	.cpu_fetch_valid     (hw_dbg_fetch_valid),
	.cpu_fetch_eip       (hw_dbg_fetch_eip)
);

ddr3_guest_backend #(
	.GUEST_WIN_PREFIX(5'b00101) // 0x2800_0000..0x2FFF_FFFF (128 MiB)
) de10_guest_memory (
	.clk(clk_sys),
	.reset(reset_sync_r[2]),
	.busy(guest_mem_busy),
	.mem0_valid(guest_mem0_valid),
	.mem0_ready(guest_mem0_ready),
	.mem0_write(guest_mem0_write),
	.mem0_addr(guest_mem0_addr),
	.mem0_din(guest_mem0_din),
	.mem0_dout(guest_mem0_dout),
	.mem0_resp_valid(guest_mem0_resp_valid),
	.mem0_line_dout(guest_mem0_line_dout),
	.mem0_line_resp_valid(guest_mem0_line_resp_valid),
	.mem0_be(guest_mem0_be),
	.mem0_burstcount(guest_mem0_burstcount),
	.mem0_wrap(guest_mem0_line_read),
	.mem1_valid(guest_mem1_valid),
	.mem1_ready(guest_mem1_ready),
	.mem1_write(guest_mem1_write),
	.mem1_addr(guest_mem1_addr),
	.mem1_din(guest_mem1_din),
	.mem1_dout(guest_mem1_dout),
	.mem1_resp_valid(guest_mem1_resp_valid),
	.mem1_be(guest_mem1_be),
	.mem1_burstcount(guest_mem1_burstcount),
	.mem2_valid(dbg_mem2_valid),
	.mem2_ready(dbg_mem2_ready),
	.mem2_addr(dbg_mem2_addr),
	.mem2_dout(dbg_mem2_dout),
	.mem2_resp_valid(dbg_mem2_resp_valid),
	.fb_ddram_addr(core_ddram_addr),
	.fb_ddram_burstcnt(core_ddram_burstcnt),
	.fb_ddram_busy(fb_ddram_busy),
	.fb_ddram_dout(core_ddram_dout),
	.fb_ddram_dout_ready(core_ddram_dout_ready),
	.fb_ddram_rd(fb_ddram_rd),
	.fb_ddram_din(core_ddram_din),
	.fb_ddram_be(core_ddram_be),
	.fb_ddram_we(fb_ddram_we),
	.ddram_busy(DDRAM_BUSY),
	.ddram_burstcnt(DDRAM_BURSTCNT),
	.ddram_addr(DDRAM_ADDR),
	.ddram_dout(DDRAM_DOUT),
	.ddram_dout_ready(DDRAM_DOUT_READY),
	.ddram_rd(DDRAM_RD),
	.ddram_din(DDRAM_DIN),
	.ddram_be(DDRAM_BE),
	.ddram_we(DDRAM_WE)
);

// External SDRAM pins are unused (guest RAM is on 64-bit HPS DDR3).
assign SDRAM_CKE  = 1'b0;
assign SDRAM_A    = 13'd0;
assign SDRAM_BA   = 2'd0;
assign SDRAM_DQ   = 16'hZZZZ;
assign SDRAM_DQML = 1'b1;
assign SDRAM_DQMH = 1'b1;
assign SDRAM_nCS  = 1'b1;
assign SDRAM_nCAS = 1'b1;
assign SDRAM_nRAS = 1'b1;
assign SDRAM_nWE  = 1'b1;

// Stage quasi-static OSD control settings into clk_sys so hps_io (clk_soc)
// never drives CPU/memory control cones across the 2:1 clock boundary.
reg [13:0] osd_cfg_sys_r;
always @(posedge clk_sys) begin
	osd_cfg_sys_r <= {status[100:98], status[97], status[96], status[95], configured_ram_size, status[37:32]};
end

system #(
	.SYS_FREQ(CLOCK_RATE_HZ),
	.SPLIT_SOC_CLK(1'b1),
	.DCACHE_SET_BITS(DCACHE_SET_BITS),
	.DCACHE_LINE_WRAP(DCACHE_LINE_WRAP),
	.ICACHE_SET_BITS(ICACHE_SET_BITS),
	.ENABLE_X87(ENABLE_X87),
	.ENABLE_CMS(ENABLE_CMS),
	.ENABLE_SHARED_MAILBOX(1'b1),
	// DE10-Nano deliberately remains the PC-only build.
	.ENABLE_VOODOO(1'b0),
	.ENABLE_HW_DEBUG(ENABLE_HW_DEBUG)
) core (
	.clk_sys             (clk_cpu),
	.clk_soc             (clk_soc),
	.clk_vga             (clk_vga),
	.reset               (reset_sync_r[2]),
	.hps_apply_reset     (status[0]),
	.software_reset      (core_soft_reset_req),
	.clock_rate          (CLOCK_RATE_HZ),
	.clock_rate_vga      (VGA_CLOCK_RATE_HZ),

	.fdd_request         (core_mgmt_req[7:6]),
	.ide0_request        (core_mgmt_req[2:0]),
	.ide1_request        (core_mgmt_req[5:3]),
	.floppy_wp           (status[2:1]),
	.joystick_dis        (joystick_dis),
	.joystick_dig_1      (joystick_dig_1),
	.joystick_dig_2      (joystick_dig_2),
	.joystick_ana_1      (joystick_ana_1),
	.joystick_ana_2      (joystick_ana_2),
	.joystick_mode       (joystick_mode),
	.joystick_timed      (joystick_timed),

	.mgmt_address        (mgmt_addr),
	.mgmt_read           (mgmt_rd),
	.mgmt_readdata       (mgmt_din),
	.mgmt_write          (mgmt_wr),
	.mgmt_writedata      (mgmt_dout),

	.ext_mem_busy        (guest_mem_busy),
	.ext_mem0_addr       (guest_mem0_addr),
	.ext_mem0_din        (guest_mem0_din),
	.ext_mem0_dout       (guest_mem0_dout),
	.ext_mem0_resp_valid (guest_mem0_resp_valid),
	.ext_mem0_line_dout  (guest_mem0_line_dout),
	.ext_mem0_line_resp_valid(guest_mem0_line_resp_valid),
	.ext_mem0_be         (guest_mem0_be),
	.ext_mem0_burstcount (guest_mem0_burstcount),
	.ext_mem0_line_read  (guest_mem0_line_read),
	.ext_mem0_ready      (core_mem0_ready),
	.ext_mem0_valid      (core_mem0_valid),
	.ext_mem0_write      (guest_mem0_write),
	.ext_mem1_addr       (guest_mem1_addr),
	.ext_mem1_din        (guest_mem1_din),
	.ext_mem1_dout       (guest_mem1_dout),
	.ext_mem1_resp_valid (guest_mem1_resp_valid),
	.ext_mem1_be         (guest_mem1_be),
	.ext_mem1_burstcount (guest_mem1_burstcount),
	.ext_mem1_ready      (core_mem1_ready),
	.ext_mem1_valid      (core_mem1_valid),
	.ext_mem1_write      (guest_mem1_write),

	.ddram_busy          (core_ddram_busy),
	.ddram_burstcnt      (core_ddram_burstcnt),
	.ddram_addr          (core_ddram_addr),
	.ddram_dout          (core_ddram_dout),
	.ddram_dout_ready    (core_ddram_dout_ready),
	.ddram_rd            (core_ddram_rd),
	.ddram_din           (core_ddram_din),
	.ddram_be            (core_ddram_be),
	.ddram_we            (core_ddram_we),

	.sd_clk              (dummy_sd_clk),
	.sd_cmd              (dummy_sd_cmd),
	.sd_dat              (dummy_sd_dat),

	.ioctl_download      (ioctl_download),
	.ioctl_index         (ioctl_index),
	.ioctl_wr            (ioctl_wr),
	.ioctl_addr          (ioctl_addr),
	.ioctl_dout          (ioctl_dout),
	.ioctl_wait          (ioctl_wait),
	.img_mounted         (1'b0),
	.img_readonly        (1'b0),
	.img_size            (64'd0),
	.img_lba             (),
	.img_blk_cnt         (),
	.img_rd              (),
	.img_wr              (),
	.img_ack             (1'b0),
	.img_buff_addr       (),
	.img_buff_din        (16'd0),
	.img_buff_dout       (),
	.img_buff_wr         (),

	.ps2_mouseclk_in     (ps2_mouse_clk_out),
	.ps2_mousedat_in     (ps2_mouse_data_out),
	.ps2_mouseclk_out    (ps2_mouse_clk_in),
	.ps2_mousedat_out    (ps2_mouse_data_in),
	.ps2_kbclk_in        (ps2_kbd_clk_out),
	.ps2_kbdat_in        (ps2_kbd_data_out),
	.ps2_kbclk_out       (ps2_kbd_clk_in),
	.ps2_kbdat_out       (ps2_kbd_data_in),
	.mouse_data          (8'd0),
	.mouse_data_valid    (1'b0),
	.mouse_host_cmd      (unused_mouse_host_cmd),
	.mouse_host_cmd_clear(1'b0),
	.zsst_host_req_valid (),
	.zsst_host_req_ready (1'b0),
	.zsst_host_address   (),
	.zsst_host_writedata (),
	.zsst_host_byteenable(),
	.zsst_host_write     (),
	.zsst_host_rsp_valid (1'b0),
	.zsst_host_rsp_ready (),
	.zsst_host_readdata  (32'd0),
	.zsst_host_error     (1'b0),
	.zsst_memory_enable  (),
	.zsst_init_enable    (),

	.dbg_uart_byte       (core_dbg_uart_byte),
	.dbg_uart_we         (core_dbg_uart_we),
   .mpu_uart_tx         (mpu_uart_tx),
	.uart_speed          (uart_speed),
	.com3_rx             (~com3_mode | UART_RXD),
	.com3_tx             (com3_tx),
	.com3_cts_n          (~com3_mode | UART_CTS),
	.com3_dsr_n          (~com3_mode | UART_DSR),
	.com3_dcd_n          (~com3_mode | UART_DSR),
	.com3_ri_n           (1'b1),
	.com3_rts_n          (com3_rts_n),
	.com3_dtr_n          (com3_dtr_n),
	.ne2000_mode         (status[102:101]),
	.dbg_sd_avm_address  (),
	.dbg_sd_avm_writedata(),
	.dbg_sd_avm_write    (),
	.dbg_sd_avm_wait     (),
	.dbg_sd_avm_accept   (),
	.dbg_mm_addr         (),
	.dbg_mm_din          (),
	.dbg_mm_dout         (),
	.dbg_mm_valid        (),
	.dbg_mm_write        (),
	.dbg_mm_ready        (),
	.dbg_mm_resp_valid   (),
	.dbg_mem_address     (),
	.dbg_mem_din         (),
	.dbg_mem_dout        (),
	.dbg_mem_valid       (),
	.dbg_mem_we          (),
	.dbg_mem_ready       (),
	.dbg_mem_resp_valid  (),
	.dbg_avm_address     (),
	.dbg_avm_readdata    (),
	.dbg_avm_ready       (),
	.dbg_avm_resp_valid  (),
	.dbg_cpu_din_z       (),

	.bootcfg             (osd_cfg_sys_r[5:0]),
	.ram_size            (osd_cfg_sys_r[7:6]),
	.uma_ram             (1'b0),
	.cpu_speed_osd       (osd_cfg_sys_r[13:11]),
	.fast_off            (osd_cfg_sys_r[8]),
	.cache_off           (osd_cfg_sys_r[9]),
	.x87_off             (osd_cfg_sys_r[10]),
	.syscfg              (),

	.video_ce            (core_ce_pixel),
	.video_blank_n       (core_de),
	.video_hsync         (core_hs),
	.video_vsync         (core_vs),
	.video_r             (core_r),
	.video_g             (core_g),
	.video_b             (core_b),
	.video_f60           (video_f60),
	.video_border        (status[55]),   // OSD "Border" (oN), aligned with ao486 (avoids 0MHz oJM preset bit 54)
	.video_scanline_req  (1'b0),
	.video_scanline_ready(),
	.video_scanline_frame_start(1'b0),
	.video_scanline_y    (11'd0),
	.video_scanline_width(),
	.video_scanline_height(),
	.video_native_frames(),
	.video_scanline_done (),

	// SVGA framebuffer descriptor (vga.v) -> MiSTer HPS framebuffer (below)
	.video_start_addr    (vga_start_addr),
	.video_width         (vga_width),
	.video_height        (vga_height),
	.video_stride        (vga_stride),
	.video_flags         (vga_flags),
	.video_off           (vga_off),
	.video_pal_a         (vga_pal_a),
	.video_pal_d         (vga_pal_d),
	.video_pal_we        (vga_pal_we),

	.clk_audio           (CLK_AUDIO),
	.sample_cms_l        (sample_cms_l),
	.sample_cms_r        (sample_cms_r),
	.sample_sb_l         (sample_sb_l),
	.sample_sb_r         (sample_sb_r),
	.sample_opl_l        (sample_opl_l),
	.sample_opl_r        (sample_opl_r),
	.sound_fm_mode       (~status[60]),
	.sound_cms_en        (1'b0),
	.speaker_out         (speaker_out),
	.sbp                 (sbp),
	.vol_master_l        (vol_master_l),
	.vol_master_r        (vol_master_r),
	.vol_voice_l         (vol_voice_l),
	.vol_voice_r         (vol_voice_r),
	.vol_cd_l            (vol_cd_l),
	.vol_cd_r            (vol_cd_r),
	.vol_midi_l          (vol_midi_l),
	.vol_midi_r          (vol_midi_r),
	.vol_line_l          (vol_line_l),
	.vol_line_r          (vol_line_r),
	.vol_spk             (vol_spk),
	.vol_en              (vol_en),

	.debug_boot_stage    (core_boot_stage),
	.debug_sd_error      (),
	.debug_bios_loaded   (core_bios_loaded),
	.debug_vga_bios_sig_bad(),
	.debug_vga_bios_sig_checked(),
	.debug_first_instruction(core_first_instruction),
	.debug_post_code     (core_post_code),
	.debug_post_write    (),

	.cpu_pe              (),
	.cpu_vm              (),
	.cpu_cs              (core_cpu_cs),
	.cpu_eip             (core_cpu_eip),
	.cpu_cs_base         (),

	.hw_dbg_sel          (hw_dbg_sel),
	.hw_dbg_data         (hw_dbg_data),
	.hw_dbg_issue_valid  (hw_dbg_issue_valid),
	.hw_dbg_issue_eip    (hw_dbg_issue_eip),
	.hw_dbg_issue_cs     (hw_dbg_issue_cs),
	.hw_dbg_uip          (hw_dbg_uip),
	.hw_dbg_event_valid  (hw_dbg_event_valid),
	.hw_dbg_event_vector (hw_dbg_event_vector),
	.hw_dbg_exc_valid    (hw_dbg_exc_valid),
	.hw_dbg_exc_vector   (hw_dbg_exc_vector),
	.hw_dbg_halted       (hw_dbg_halted),
	.hw_dbg_triple_fault (hw_dbg_triple_fault),
	.hw_dbg_fetch_valid  (hw_dbg_fetch_valid),
	.hw_dbg_fetch_eip    (hw_dbg_fetch_eip)
	);

synchronizer speaker_out_sync (
	.clk(CLK_AUDIO),
	.in(speaker_out),
	.out(speaker_out_audio)
);

always @(posedge CLK_AUDIO) begin
	reg [16:0] spk;
	spk <= {2'b00, {3'b000, speaker_out_audio} << status[19:18], 11'd0};
	spk_out <= spk >> ~vol_spk;
end

// CD-DA (Redbook CD audio): the HPS streams audio sectors via hps_ext when
// cdda_req is asserted; cdda buffers them and resamples to 44.1 kHz. Real CD
// volume (vol_cd) is applied in sb_volume below, so the module's own VOLUME is
// left at full scale (matches ao486).
wire        cdda_req;
wire        cdda_wr;
wire [31:0] cdda_dout;
wire [15:0] cdda_l;
wire [15:0] cdda_r;

cdda #(24576000) cdda_inst
(
	.CLK       (clk_soc),
	.CDDA_REQ  (cdda_req),
	.CDDA_WR   (cdda_wr),
	.CDDA_DATA (cdda_dout),
	.VOLUME_L  (4'b1111),
	.VOLUME_R  (4'b1111),
	.CLK_AUDIO (CLK_AUDIO),
	.AUDIO_L   (cdda_l),
	.AUDIO_R   (cdda_r)
);

wire [15:0] master_l;
wire [15:0] master_r;
wire [15:0] sb_l;
wire [15:0] sb_r;
wire [15:0] opl_l;
wire [15:0] opl_r;
wire [15:0] cd_l;
wire [15:0] cd_r;
wire [15:0] mt32_l;
wire [15:0] mt32_r;
wire        sb_volume_valid;
wire [15:0] mix_cmp_l;
wire [15:0] mix_cmp_r;
wire [15:0] mix_pre_l = status[21:20] ? mix_cmp_l : mix_dry_l;
wire [15:0] mix_pre_r = status[21:20] ? mix_cmp_r : mix_dry_r;
wire  [4:0] vol_mt32_l = ~status[25] ? vol_midi_l : vol_en[4] ? vol_line_l : 5'd0;
wire  [4:0] vol_mt32_r = ~status[25] ? vol_midi_r : vol_en[3] ? vol_line_r : 5'd0;

acompr acompr_l(CLK_AUDIO, status[21], mix_dry_l, mix_cmp_l);
acompr acompr_r(CLK_AUDIO, status[21], mix_dry_r, mix_cmp_r);

sb_volume #(.NUM_CH(10), .SAMPLE_WIDTH(16)) sb_volume_inst (
	.clk(CLK_AUDIO),
	.sbp(sbp),
	.volumes_in({vol_master_l, vol_master_r,
	             vol_voice_l,  vol_voice_r,
	             vol_midi_l,   vol_midi_r,
	             vol_cd_l,     vol_cd_r,
	             vol_mt32_l,   vol_mt32_r}),
	.samples_in({mix_pre_l,    mix_pre_r,
	             sample_sb_l,  sample_sb_r,
	             sample_opl_l, sample_opl_r,
	             cdda_l,       cdda_r,
	             mt32_i2s_l,   mt32_i2s_r}),
	.samples_out({master_l, master_r,
	              sb_l,     sb_r,
	              opl_l,    opl_r,
	              cd_l,     cd_r,
	              mt32_l,   mt32_r}),
	.valid(sb_volume_valid)
);

wire [15:0] sb_l_swap = status[56] ? sb_r : sb_l;
wire [15:0] sb_r_swap = status[56] ? sb_l : sb_r;

always @(posedge CLK_AUDIO) begin
	if (sb_volume_valid) begin
		core_audio_l_r <= master_l;
		core_audio_r_r <= master_r;

		// 19 bits: the sum of all sources cannot wrap
		mix_tmp_l <= {2'b00, spk_out}
		           + {5'b00000, sample_cms_l, sample_cms_l[8:4]}
		           + {{3{sb_l_swap[15]}}, sb_l_swap}
		           + {{3{opl_l[15]}}, opl_l}
		           + (vol_en[2] ? {{3{cd_l[15]}}, cd_l} : 19'd0)
		           + (mt32_mute ? 19'd0 : {{3{mt32_l[15]}}, mt32_l});
		mix_tmp_r <= {2'b00, spk_out}
		           + {5'b00000, sample_cms_r, sample_cms_r[8:4]}
		           + {{3{sb_r_swap[15]}}, sb_r_swap}
		           + {{3{opl_r[15]}}, opl_r}
		           + (vol_en[1] ? {{3{cd_r[15]}}, cd_r} : 19'd0)
		           + (mt32_mute ? 19'd0 : {{3{mt32_r[15]}}, mt32_r});
	end

	dc_div <= dc_div + 1'd1;
	dc_ce  <= &dc_div;
end

mix_dc_block dcb_l(CLK_AUDIO, dc_ce, mix_tmp_l, mix_dry_l);
mix_dc_block dcb_r(CLK_AUDIO, dc_ce, mix_tmp_r, mix_dry_r);

assign core_audio_l = core_audio_l_r;
assign core_audio_r = core_audio_r_r;

always @(*) begin
	debug_uart_enqueue = 1'b0;
	debug_uart_dequeue = 1'b0;

	if (debug_uart_banner_active && debug_uart_fifo_count != 9'd256)
		debug_uart_enqueue = 1'b1;
	else if (core_dbg_uart_we && clk_cpu_ce && debug_uart_fifo_count != 9'd256)
		debug_uart_enqueue = 1'b1;

	if (!debug_uart_busy && !debug_uart_wr && debug_uart_fifo_count != 9'd0)
		debug_uart_dequeue = 1'b1;
end

always @(posedge clk_soc) begin
	if (reset_soc_r[2]) begin
		debug_uart_data <= 8'd0;
		debug_uart_wr <= 1'b0;
		debug_uart_fifo_wr <= 8'd0;
		debug_uart_fifo_rd <= 8'd0;
		debug_uart_fifo_count <= 9'd0;
		debug_uart_banner_active <= 1'b0;
		debug_uart_banner_index <= 5'd0;
		debug_uart_reset_d <= 1'b1;
	end else begin
		debug_uart_wr <= 1'b0;
		debug_uart_reset_d <= 1'b0;

		if (debug_uart_reset_d) begin
			debug_uart_banner_active <= 1'b1;
			debug_uart_banner_index <= 5'd0;
		end

		if (debug_uart_dequeue) begin
			debug_uart_data <= debug_uart_fifo[debug_uart_fifo_rd];
			debug_uart_fifo_rd <= debug_uart_fifo_rd + 8'd1;
			debug_uart_wr <= 1'b1;
		end

		if (debug_uart_enqueue) begin
			debug_uart_fifo[debug_uart_fifo_wr] <= debug_uart_banner_active ? debug_banner_char(debug_uart_banner_index) : core_dbg_uart_byte;
			debug_uart_fifo_wr <= debug_uart_fifo_wr + 8'd1;
			if (debug_uart_banner_active) begin
				if (debug_uart_banner_index == 5'd11)
					debug_uart_banner_active <= 1'b0;
				debug_uart_banner_index <= debug_uart_banner_index + 5'd1;
			end
		end

		case ({debug_uart_enqueue, debug_uart_dequeue})
			2'b10: debug_uart_fifo_count <= debug_uart_fifo_count + 9'd1;
			2'b01: debug_uart_fifo_count <= debug_uart_fifo_count - 9'd1;
			default: debug_uart_fifo_count <= debug_uart_fifo_count;
		endcase
	end
end

uart_tx_V2 debug_uart_tx_i
(
	.clk                (clk_soc),
	.din                (debug_uart_data),
	.wr_en              (debug_uart_wr),
	.tx_busy            (debug_uart_busy),
	.tx_p               (debug_uart_tx)
);
defparam debug_uart_tx_i.clk_freq = SOC_CLOCK_RATE_HZ;
defparam debug_uart_tx_i.uart_freq = 115200;

// ao486 runs the raw VGA stream through the MiSTer helper blocks before handing
// it to sys_top. Do the same here instead of feeding raw sync/DE directly.
// clk_vga is an independent dedicated PLL clock (90 MHz), so never gate CE_PIXEL
// with clk_cpu_ce (clk_sys domain).
wire core_ce_pixel_gated = core_ce_pixel;

video_cleaner video_cleaner
(
	.clk_vid            (clk_vga),
	.ce_pix             (core_ce_pixel_gated),

	.R                  (core_r),
	.G                  (core_g),
	.B                  (core_b),

	.HSync              (core_hs),
	.VSync              (core_vs),
	.DE_in              (core_de),

	.VGA_R              (clean_r),
	.VGA_G              (clean_g),
	.VGA_B              (clean_b),
	.VGA_VS             (clean_vs),
	.VGA_HS             (clean_hs),
	.DE_out             (clean_de)
);

gamma_fast gamma
(
	.clk_vid            (clk_vga),
	.ce_pix             (core_ce_pixel_gated),

	.gamma_bus          (gamma_bus),

	.HSync              (clean_hs),
	.VSync              (clean_vs),
	.DE                 (clean_de),
	.RGB_in             ({clean_r, clean_g, clean_b}),

	.HSync_out          (gamma_hs),
	.VSync_out          (gamma_vs),
	.DE_out             (gamma_de),
	.RGB_out            ({gamma_r, gamma_g, gamma_b})
);

reg  [2:0] ar;
reg [11:0] arx_i;
reg [11:0] ary_i;
always @(posedge clk_vga) begin
	ar    <= status[23:22];
	arx_i <= (!ar) ? 12'd4 : (ar - 1'd1);
	ary_i <= (!ar) ? 12'd3 : 12'd0;
end

video_freak video_freak
(
	.CLK_VIDEO          (clk_vga),
	.CE_PIXEL           (core_ce_pixel_gated),
	.VGA_VS             (gamma_vs),
	.HDMI_WIDTH         (HDMI_WIDTH),
	.HDMI_HEIGHT        (HDMI_HEIGHT),
	.VGA_DE             (),
	.VIDEO_ARX          (arx),
	.VIDEO_ARY          (ary),
	.VGA_DE_IN          (gamma_de),
	.ARX                (arx_i),
	.ARY                (ary_i),
	.CROP_SIZE          (12'd0),
	.CROP_OFF           (5'd0),
	.SCALE              ({1'b0, status[46:45]})
);

assign CLK_VIDEO     = clk_vga;
assign CE_PIXEL      = core_ce_pixel_gated;
assign VIDEO_ARX     = arx;
assign VIDEO_ARY     = ary;
assign VGA_R         = mt32_lcd ? {{2{mt32_lcd_pix}}, gamma_r[7:2]} : gamma_r;
assign VGA_G         = mt32_lcd ? {{2{mt32_lcd_pix}}, gamma_g[7:2]} : gamma_g;
assign VGA_B         = mt32_lcd ? {{2{mt32_lcd_pix}}, gamma_b[7:2]} : gamma_b;
assign VGA_HS        = gamma_hs;
assign VGA_VS        = gamma_vs;
assign VGA_DE        = gamma_de;
assign VGA_F1        = 1'b0;
assign VGA_SL        = 2'b00;
assign VGA_SCALER    = 1'b1;
assign VGA_DISABLE   = 1'b0;
assign HDMI_FREEZE   = 1'b0;
assign HDMI_BLACKOUT = 1'b0;
assign HDMI_BOB_DEINT = 1'b0;
`ifdef MISTER_FB
// SVGA framebuffer: ET4000 linear hi-depth modes (8/16/24/32bpp, incl. mode 0x101
// 640x480x256) set vga_flags[1:0]!=0 with PELWIDTH(=vga_flags[2])=0, so fb_en=1 and
// pixels are read from DDR3 by the HPS scaler. Mapping mirrors ao486.sv. The CPU's
// DDR3 framebuffer WRITE path (the 0xA0000 banked window) is step 1; until then the
// descriptor is wired but the FB region is unwritten.
reg         fb_en;
reg  [31:0] fb_base;
reg  [11:0] fb_width;
reg  [11:0] fb_height;
reg  [13:0] fb_stride;
reg   [4:0] fb_fmt;
reg         fb_off;
reg         fb_force_60;
assign video_f60 = ~status[4] | fb_force_60;
always @(posedge clk_vga) begin
	fb_force_60 <= fb_en || (fb_width > 12'd760);
	fb_en       <= ~vga_flags[2] && |vga_flags[1:0];
	fb_base     <= {4'h3, 6'b111110, vga_start_addr, 2'b00};
	fb_width    <= (vga_flags[1:0] == 2'd3) ? 12'd640 : vga_flags[2] ? {vga_width, 2'b00} : {vga_width, 3'b000};
	fb_stride   <= {vga_stride, 3'b000};
	fb_height   <= vga_flags[3] ? {2'b0, vga_height[10:1]} : {1'b0, vga_height};   // undo vertical doublescan
	fb_fmt[2:0] <= (vga_flags[1:0] == 2'd3) ? 3'b101 : (vga_flags[1:0] == 2'd2) ? 3'b100 : 3'b011; // 011=8bpp 100=16bpp 101=24bpp
	fb_fmt[4:3] <= {~status[8], ~status[9]}; // Match ao486's O8/O9 BGR/RGB and 1555/565 status bits.
	fb_off      <= vga_off;
end
assign FB_EN          = fb_en;
assign FB_FORMAT      = fb_fmt;
assign FB_WIDTH       = fb_width;
assign FB_HEIGHT      = fb_height;
assign FB_BASE        = fb_base;
assign FB_STRIDE      = fb_stride;
assign FB_FORCE_BLANK = fb_off;
`ifdef MISTER_FB_PALETTE
assign FB_PAL_CLK    = clk_soc;
assign FB_PAL_ADDR   = vga_pal_a;
assign FB_PAL_DOUT   = {vga_pal_d[17:12], vga_pal_d[17:16], vga_pal_d[11:6], vga_pal_d[11:10], vga_pal_d[5:0], vga_pal_d[5:4]};
assign FB_PAL_WR     = vga_pal_we;
`endif
`else
assign video_f60 = ~status[4];
`endif

assign LED_USER      = pll_locked;
assign LED_POWER     = {1'b1, core_bios_loaded};
assign LED_DISK      = {1'b1, core_first_instruction};
assign BUTTONS       = {core_soft_reset_req, 1'b0};

assign AUDIO_L       = core_audio_l;
assign AUDIO_R       = core_audio_r;
assign AUDIO_S       = 1'b1;
assign AUDIO_MIX     = status[44:43];

assign ADC_BUS       = 4'bzzzz;

assign SD_SCK        = 1'bz;
assign SD_MOSI       = 1'bz;
assign SD_CS         = 1'bz;

assign DDRAM_CLK     = clk_sys;
assign SDRAM_CLK     = 1'b0;

wire uart_midi_mode = (uart_mode >= 8'd3);

assign UART_RTS      = com3_mode & com3_rts_n;
assign UART_TXD      = com3_mode ? com3_tx : uart_midi_mode ? mpu_uart_tx : debug_uart_tx;
assign UART_DTR      = com3_mode & com3_dtr_n;

wire        mt32_reset    = status[84] | reset_sync_r[2] | core_soft_reset_req;
wire        mt32_disable  = status[85];
wire        mt32_mode_req = ~status[86];
wire  [1:0] mt32_rom_req  = status[88:87];
wire  [7:0] mt32_sf_req   = {4'd0, status[92:89]};
wire  [1:0] mt32_info     = status[94:93];
wire [15:0] mt32_i2s_r;
wire [15:0] mt32_i2s_l;
wire  [7:0] mt32_mode;
wire  [7:0] mt32_rom;
wire  [7:0] mt32_sf;
wire        mt32_lcd_en;
wire        mt32_lcd_pix;
wire        mt32_lcd_update;
wire        mt32_mute = mt32_available & mt32_disable;

mt32pi mt32pi_inst
(
	.CLK_AUDIO       (CLK_AUDIO),
	.CLK_VIDEO       (clk_vga),
	.CE_PIXEL        (core_ce_pixel_gated),
	.VGA_VS          (gamma_vs),
	.VGA_DE          (gamma_de),
	.USER_IN         (USER_IN),
	.USER_OUT        (USER_OUT),
	.reset           (mt32_reset),
	.midi_tx         (mpu_uart_tx | mt32_mute),
	.midi_rx         (),
	.mt32_i2s_r      (mt32_i2s_r),
	.mt32_i2s_l      (mt32_i2s_l),
	.mt32_available  (mt32_available),
	.mt32_mode_req   (mt32_mode_req),
	.mt32_rom_req    (mt32_rom_req),
	.mt32_sf_req     (mt32_sf_req),
	.mt32_mode       (mt32_mode),
	.mt32_rom        (mt32_rom),
	.mt32_sf         (mt32_sf),
	.mt32_newmode    (mt32_newmode),
	.mt32_lcd_en     (mt32_lcd_en),
	.mt32_lcd_pix    (mt32_lcd_pix),
	.mt32_lcd_update (mt32_lcd_update)
);

reg       mt32_newmode_d = 1'b0;
reg       mt32_info_req = 1'b0;
reg [3:0] mt32_info_disp = 4'd0;
always @(posedge clk_soc) begin
	mt32_newmode_d <= mt32_newmode;
	mt32_info_req <= (mt32_newmode_d ^ mt32_newmode) && (mt32_info == 2'd1);

	mt32_info_disp <= (mt32_mode == 8'hA2) ? (4'd1 + mt32_sf[2:0]) :
	                  (mt32_mode == 8'hA1 && mt32_rom == 0) ? 4'd9 :
	                  (mt32_mode == 8'hA1 && mt32_rom == 1) ? 4'd10 :
	                  (mt32_mode == 8'hA1 && mt32_rom == 2) ? 4'd11 : 4'd12;

	if (mt32_reset) begin
		mt32_newmode_d <= mt32_newmode;
		mt32_info_req <= 1'b0;
	end
end
assign info_req = mt32_info_req;
assign info = {4'd0, mt32_info_disp};

reg [31:0] mt32_lcd_timeout = 32'd0;
reg        mt32_lcd_update_d = 1'b0;
reg        mt32_lcd_on = 1'b0;
always @(posedge clk_soc) begin
	mt32_lcd_update_d <= mt32_lcd_update;

	if (mt32_reset) begin
		mt32_lcd_timeout <= 32'd0;
		mt32_lcd_update_d <= mt32_lcd_update;
		mt32_lcd_on <= 1'b0;
	end
	else begin
		if (mt32_lcd_timeout != 0) mt32_lcd_timeout <= mt32_lcd_timeout - 1'd1;

		if (mt32_info == 2'd2) mt32_lcd_on <= 1'b1;
		else if (mt32_info != 2'd3) mt32_lcd_on <= 1'b0;
		else begin
			if (mt32_lcd_timeout == 0) mt32_lcd_on <= 1'b0;
			if (mt32_lcd_update_d ^ mt32_lcd_update) begin
				mt32_lcd_on <= 1'b1;
				mt32_lcd_timeout <= SOC_CLOCK_RATE_HZ * 2;
			end
		end
	end
end

wire mt32_lcd = mt32_lcd_on & mt32_lcd_en;

endmodule

// Removes a constant offset from the mix, like the coupling capacitors of a real sound card, and saturates to 16 bits.
// A Sound Blaster DSP holds its last sample: Monkey Island leaves it at full scale. Inaudible by itself, but it takes
// the headroom on one side and lifts everything above the knee of Audio Boost, which then attenuates.
// First-order high-pass; with a 48 kHz ce the corner is at 48000 / (2 pi 2^11) = 3.7 Hz.
module mix_dc_block
(
	input             clk,
	input             ce,
	input      [18:0] inp,
	output reg [15:0] out
);

reg  [29:0] acc = 0;                                             // the offset, 19.11 bits
wire [19:0] ac  = {inp[18], inp} - {acc[29], acc[29:11]};        // the mix without it

always @(posedge clk) begin
	if(ce) acc <= acc + {{10{ac[19]}}, ac};
	out <= (&ac[19:15] | ~|ac[19:15]) ? ac[15:0] : {ac[19], {15{~ac[19]}}};
end

endmodule

module acompr
(
	input             clk,
	input             mode,
	input      [15:0] inp,
	output reg [15:0] out
);

localparam [3:0] comp_f1 = 4;
localparam [3:0] comp_a1 = 2;
localparam       comp_x1 = ((32767 * (comp_f1 - 1)) / ((comp_f1 * comp_a1) - 1)) + 1;
localparam       comp_b1 = comp_x1 * comp_a1;

localparam [3:0] comp_f2 = 8;
localparam [3:0] comp_a2 = 4;
localparam       comp_x2 = ((32767 * (comp_f2 - 1)) / ((comp_f2 * comp_a2) - 1)) + 1;
localparam       comp_b2 = comp_x2 * comp_a2;

always @(posedge clk) begin
	reg [15:0] v, v1, v2, v3;
	reg vs, vs1, vs3;

	v   <= inp[15] ? -inp : inp;
	vs  <= inp[15];

	v1  <= (v < comp_x1[15:0]) ? (v * comp_a1) : (((v - comp_x1[15:0])/comp_f1) + comp_b1[15:0]);
	v2  <= (v < comp_x2[15:0]) ? (v * comp_a2) : (((v - comp_x2[15:0])/comp_f2) + comp_b2[15:0]);
	vs1 <= vs;

	// The curve reaches 32768..32771 at the top of the range: saturate, or the sign flips
	v3  <= (mode ? v2[15] : v1[15]) ? 16'h7FFF : mode ? v2 : v1;
	vs3 <= vs1;

	out <= vs3 ? -v3 : v3;
end

endmodule
