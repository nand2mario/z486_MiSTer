// IO Bus Adapter: z486 IO bus to byte-sequential peripheral IO bus
//
// z486 IO cycles can be 1-4 bytes (indicated by be[3:0]).
// ao486 peripherals are 8-bit (except the IDE data ports 0x1F0/0x170, 32-bit).
// This FSM iterates through active byte enables, issues sequential peripheral
// reads/writes, assembles/distributes data, then asserts ready.
//
// Peripheral read data has 1-cycle registered latency: after asserting io_read,
// the peripheral registers io_readdata on the NEXT edge (via NBA), which means
// the adapter can read the updated io_readdata on the edge AFTER that.
// Sequence: ISSUE (assert io_read) → WAIT (peripheral registers data) → CAPTURE
//
`timescale 1ns/1ns

module iobus_adapter #(
    parameter integer CLOCK_RATE_HZ = 50_000_000,
    parameter bit     SPLIT_SOC_CLK = 1'b0,
    // 8 MHz ISA: six BCLKs for an 8-bit transfer, plus six BCLKs
    // of command recovery (a conservative, programmable chipset timing).
    parameter integer OPL_ISA_BCLKS = 12
) (
    input              clk,
    input              reset_n,

    // z486 IO bus interface (directly from CPU)
    input      [31:2]  cpu_addr,
    input       [3:0]  cpu_be,
    input      [31:0]  cpu_din,    // data from CPU (for writes)
    output reg [31:0]  cpu_dout,   // data to CPU (for reads)
    input              cpu_io_rd,
    input              cpu_io_wr,
    output reg         cpu_io_ready,

    // Peripheral IO bus (directly drives all peripherals; muxed externally)
    output reg [15:0]  io_address,
    output reg  [15:0] io_address_next,   // value io_address loads at the next edge
    output reg         io_address_load,   // io_address loads io_address_next
    output reg         io_read,
    output reg         io_write,
    output reg  [7:0]  io_writedata,
    input       [7:0]  io_readdata,

    // IDE 32-bit interface (directly drives IDE module)
    output reg  [3:0]  ide_address,
    output reg         ide_read,
    output reg         ide_write,
    output reg [31:0]  ide_writedata,
    input      [31:0]  ide_readdata,
    output reg         ide_32,
    input              ide_hold,          // fast-read data port: word not yet from the HPS

    // VGA/SVGA posted write FIFO active indicator (orders VGA I/O 0x3B0-0x3DF after writes)
    input              vga_wr_pending,
    output wire        iobus_busy,

    // (direct_handled removed - all ports go through byte FSM for simplicity)
    input       [7:0]  direct_readdata,   // unused, kept for port compatibility
    input              direct_handled     // unused, kept for port compatibility
);

// FSM: normally, each byte read takes 3 cycles (ISSUE → WAIT → CAPTURE),
// with extra WAIT cycles for OPL ISA timing. The address remains stable
// and the read data is captured only after the wait has elapsed.
// writes take an ISSUE cycle followed by a low-strobe gap.  The gap keeps
// adjacent bytes as distinct peripheral transactions; some devices detect
// writes by edge rather than by sampling every cycle that io_write is high.
// Inactive bytes are skipped.
//
// States encode byte index (0-3) and phase:
//   ISSUE: assert io_read/io_write with address and data
//   WAIT:  peripheral registers the response (io_read deasserted by default)
//   CAP:   capture io_readdata into read_accum

localparam S_IDLE     = 5'd0;
localparam S_ISSUE0   = 5'd1;
localparam S_WAIT0    = 5'd2;
localparam S_CAP0     = 5'd3;
localparam S_ISSUE1   = 5'd4;
localparam S_WAIT1    = 5'd5;
localparam S_CAP1     = 5'd6;
localparam S_ISSUE2   = 5'd7;
localparam S_WAIT2    = 5'd8;
localparam S_CAP2     = 5'd9;
localparam S_ISSUE3   = 5'd10;
localparam S_WAIT3    = 5'd11;
localparam S_CAP3     = 5'd12;
localparam S_DONE     = 5'd13;
localparam S_IDE32    = 5'd14;
localparam S_IDE32W   = 5'd15;

reg [4:0] state;
reg [31:0] byte_addr;    // base byte address
reg [3:0]  active_be;    // byte enables to process
reg        is_read;      // 1=read, 0=write
reg [31:0] write_data;   // captured write data
reg [31:0] read_accum;   // accumulated read data
reg        cap_done;     // read byte already latched (before trailing ISA recovery wait)
// Extend only the OPL/SB FM port cycles, not the peripheral strobe.
// Round up to whole system clocks; two cycles are already spent in the FSM.
localparam integer OPL_CYCLE_CLKS = (CLOCK_RATE_HZ * OPL_ISA_BCLKS + 7_999_999) / 8_000_000;
localparam integer OPL_EXTRA_CLKS = (OPL_CYCLE_CLKS > 2) ? OPL_CYCLE_CLKS - 2 : 0;
localparam integer OPL_WAIT_BITS = (OPL_EXTRA_CLKS > 0) ? $clog2(OPL_EXTRA_CLKS + 1) : 1;
reg [OPL_WAIT_BITS-1:0] opl_wait;

// Match 8-bit ISA ports that software times with tight CPU polling loops:
//   0x388-0x38B: AdLib / OPL3
//   0x220-0x22F: Sound Blaster (OPL/CMS/Mixer/DSP reset, read, write-status, IRQ ack)
//   0x201:       PC Gameport / Joystick (prevents ~10x polling overflow in Timed mode)
function automatic is_isa_paced_port(input [15:0] port_addr);
    begin
        is_isa_paced_port = (port_addr[15:2] == (16'h0388 >> 2)) ||
                            (port_addr[15:4] == (16'h0220 >> 4)) ||
                            (port_addr       ==  16'h0201);
    end
endfunction

// Guard against re-triggering on the single cycle after cpu_io_ready in 1:1
// clock mode. In 2:1 SPLIT_SOC_CLK mode, io_bus_ready fires on the !soc_ph
// half-cycle strictly BEFORE the next clk_soc edge, so any request asserted on
// the next clk_soc edge is already a new transaction (setting was_active there
// would deadlock back-to-back I/O instructions).
reg        was_active;
assign     iobus_busy = (state != S_IDLE);

// Combinational: port address
wire [15:0] base_port = {cpu_addr, 2'b00};

// IDE data port detection: primary 0x1F0 or secondary 0x170 (CD-ROM/ATAPI),
// only when byte lane 0 is active. The secondary data port must take the wide
// (16/32-bit) IDE path too, otherwise INSW/OUTSW on 0x170 would fall into the
// byte FSM and read 0x170 then 0x171 (data low + error reg) -> garbage.
wire ide_data_port = ((base_port == 16'h01F0) || (base_port == 16'h0170)) && cpu_be[0];

// VGA/ET4000 I/O registers (0x3B0-0x3DF) must wait until posted VGA/SVGA writes drain.
wire vga_io_port = (base_port[15:4] == 12'h03B) ||
                   (base_port[15:4] == 12'h03C) ||
                   (base_port[15:4] == 12'h03D);
wire vga_io_hold = vga_io_port && vga_wr_pending;

// The next peripheral address, exposed so the system can register its device
// selects on the same edge that loads io_address.
always @(*) begin
    io_address_load = 1'b0;
    io_address_next = io_address;
    case (state)
        S_IDLE:   if (!was_active && !vga_io_hold && (cpu_io_rd || cpu_io_wr)) begin
                      io_address_load = 1'b1; io_address_next = base_port;
                  end
        S_ISSUE0: if (active_be[0]) begin io_address_load = 1'b1; io_address_next = byte_addr[15:0]; end
        S_ISSUE1: if (active_be[1]) begin io_address_load = 1'b1; io_address_next = byte_addr[15:0] + 16'd1; end
        S_ISSUE2: if (active_be[2]) begin io_address_load = 1'b1; io_address_next = byte_addr[15:0] + 16'd2; end
        S_ISSUE3: if (active_be[3]) begin io_address_load = 1'b1; io_address_next = byte_addr[15:0] + 16'd3; end
        default: ;
    endcase
end

always @(posedge clk) if (io_address_load) io_address <= io_address_next;

always @(posedge clk) begin
    if (!reset_n) begin
        state <= S_IDLE;
        cpu_io_ready <= 1'b0;
        io_read <= 1'b0;
        io_write <= 1'b0;
        ide_read <= 1'b0;
        ide_write <= 1'b0;
        was_active <= 1'b0;
        opl_wait <= 0;
        cap_done <= 1'b0;
    end else begin
        // Deassert strobes by default
        io_read <= 1'b0;
        io_write <= 1'b0;
        ide_read <= 1'b0;
        ide_write <= 1'b0;
        cpu_io_ready <= 1'b0;

        case (state)
            S_IDLE: begin
                if (was_active && (cpu_io_rd || cpu_io_wr))
                    was_active <= !SPLIT_SOC_CLK;
                else if (was_active)
                    was_active <= 1'b0;
                else if ((cpu_io_rd || cpu_io_wr) && !vga_io_hold) begin
                    byte_addr <= {16'h0, base_port};
                    active_be <= cpu_be;
                    is_read <= cpu_io_rd;
                    write_data <= cpu_din;
                    read_accum <= 32'hFFFFFFFF;

                    if (ide_data_port) begin
                        ide_address <= 4'd0;
                        ide_32 <= (cpu_be == 4'b1111);
                        if (cpu_io_rd)
                            ide_read <= 1'b1;
                        else begin
                            ide_write <= 1'b1;
                            ide_writedata <= cpu_din;
                        end
                        state <= S_IDE32;
                    end else if (cpu_be[0]) begin
                        state <= S_ISSUE0;
                    end else if (cpu_be[1]) begin
                        state <= S_ISSUE1;
                    end else if (cpu_be[2]) begin
                        state <= S_ISSUE2;
                    end else if (cpu_be[3]) begin
                        state <= S_ISSUE3;
                    end else begin
                        state <= S_DONE;
                    end
                end
            end

            // ================================================================
            // Byte 0
            // ================================================================
            S_ISSUE0: begin
                if (active_be[0]) begin
                    opl_wait <= is_isa_paced_port(byte_addr[15:0]) ? OPL_EXTRA_CLKS[OPL_WAIT_BITS-1:0] : {OPL_WAIT_BITS{1'b0}};
                    cap_done <= 1'b0;
                    if (is_read)
                        io_read <= 1'b1;
                    else begin
                        io_write <= 1'b1;
                        io_writedata <= write_data[7:0];
                    end
                    state <= S_WAIT0;
                end else if (active_be[1]) begin
                    state <= S_ISSUE1;
                end else if (active_be[2]) begin
                    state <= S_ISSUE2;
                end else if (active_be[3]) begin
                    state <= S_ISSUE3;
                end else begin
                    state <= S_DONE;
                end
            end

            S_WAIT0: begin
                if (is_read) begin
                    // Capture peripheral io_readdata immediately on the cycle after io_read
                    // before counting down any ISA recovery wait (prevents losing destructive
                    // reads such as SB16 DSP 0x22A where sound.v shifts the FIFO after 1 cycle).
                    state <= S_CAP0;
                end else if (opl_wait != 0) begin
                    opl_wait <= opl_wait - 1'b1;
                end else if (active_be[1]) begin
                    state <= S_ISSUE1;
                end else if (active_be[2]) begin
                    state <= S_ISSUE2;
                end else if (active_be[3]) begin
                    state <= S_ISSUE3;
                end else begin
                    cpu_dout <= read_accum;
                    cpu_io_ready <= 1'b1;
                    was_active <= !SPLIT_SOC_CLK;
                    state <= S_IDLE;
                end
            end

            S_CAP0: begin
                if (!cap_done) begin
                    read_accum[7:0] <= io_readdata;
                    cap_done <= 1'b1;
                end
                if (opl_wait != 0) begin
                    opl_wait <= opl_wait - 1'b1;
                end else if (active_be[1]) begin
                    state <= S_ISSUE1;
                end else if (active_be[2]) begin
                    state <= S_ISSUE2;
                end else if (active_be[3]) begin
                    state <= S_ISSUE3;
                end else begin
                    cpu_dout <= {read_accum[31:8], cap_done ? read_accum[7:0] : io_readdata};
                    cpu_io_ready <= 1'b1;
                    was_active <= !SPLIT_SOC_CLK;
                    state <= S_IDLE;
                end
            end

            // ================================================================
            // Byte 1
            // ================================================================
            S_ISSUE1: begin
                if (active_be[1]) begin
                    opl_wait <= is_isa_paced_port(byte_addr[15:0] + 16'd1) ? OPL_EXTRA_CLKS[OPL_WAIT_BITS-1:0] : {OPL_WAIT_BITS{1'b0}};
                    cap_done <= 1'b0;
                    if (is_read)
                        io_read <= 1'b1;
                    else begin
                        io_write <= 1'b1;
                        io_writedata <= write_data[15:8];
                    end
                    state <= S_WAIT1;
                end else if (active_be[2]) begin
                    state <= S_ISSUE2;
                end else if (active_be[3]) begin
                    state <= S_ISSUE3;
                end else begin
                    state <= S_DONE;
                end
            end

            S_WAIT1: begin
                if (is_read) begin
                    state <= S_CAP1;
                end else if (opl_wait != 0) begin
                    opl_wait <= opl_wait - 1'b1;
                end else if (active_be[2]) begin
                    state <= S_ISSUE2;
                end else if (active_be[3]) begin
                    state <= S_ISSUE3;
                end else begin
                    cpu_dout <= read_accum;
                    cpu_io_ready <= 1'b1;
                    was_active <= !SPLIT_SOC_CLK;
                    state <= S_IDLE;
                end
            end

            S_CAP1: begin
                if (!cap_done) begin
                    read_accum[15:8] <= io_readdata;
                    cap_done <= 1'b1;
                end
                if (opl_wait != 0) begin
                    opl_wait <= opl_wait - 1'b1;
                end else if (active_be[2]) begin
                    state <= S_ISSUE2;
                end else if (active_be[3]) begin
                    state <= S_ISSUE3;
                end else begin
                    cpu_dout <= {read_accum[31:16], cap_done ? read_accum[15:8] : io_readdata, read_accum[7:0]};
                    cpu_io_ready <= 1'b1;
                    was_active <= !SPLIT_SOC_CLK;
                    state <= S_IDLE;
                end
            end

            // ================================================================
            // Byte 2
            // ================================================================
            S_ISSUE2: begin
                if (active_be[2]) begin
                    opl_wait <= is_isa_paced_port(byte_addr[15:0] + 16'd2) ? OPL_EXTRA_CLKS[OPL_WAIT_BITS-1:0] : {OPL_WAIT_BITS{1'b0}};
                    cap_done <= 1'b0;
                    if (is_read)
                        io_read <= 1'b1;
                    else begin
                        io_write <= 1'b1;
                        io_writedata <= write_data[23:16];
                    end
                    state <= S_WAIT2;
                end else if (active_be[3]) begin
                    state <= S_ISSUE3;
                end else begin
                    state <= S_DONE;
                end
            end

            S_WAIT2: begin
                if (is_read) begin
                    state <= S_CAP2;
                end else if (opl_wait != 0) begin
                    opl_wait <= opl_wait - 1'b1;
                end else if (active_be[3]) begin
                    state <= S_ISSUE3;
                end else begin
                    cpu_dout <= read_accum;
                    cpu_io_ready <= 1'b1;
                    was_active <= !SPLIT_SOC_CLK;
                    state <= S_IDLE;
                end
            end

            S_CAP2: begin
                if (!cap_done) begin
                    read_accum[23:16] <= io_readdata;
                    cap_done <= 1'b1;
                end
                if (opl_wait != 0) begin
                    opl_wait <= opl_wait - 1'b1;
                end else if (active_be[3]) begin
                    state <= S_ISSUE3;
                end else begin
                    cpu_dout <= {read_accum[31:24], cap_done ? read_accum[23:16] : io_readdata, read_accum[15:0]};
                    cpu_io_ready <= 1'b1;
                    was_active <= !SPLIT_SOC_CLK;
                    state <= S_IDLE;
                end
            end

            // ================================================================
            // Byte 3
            // ================================================================
            S_ISSUE3: begin
                if (active_be[3]) begin
                    opl_wait <= is_isa_paced_port(byte_addr[15:0] + 16'd3) ? OPL_EXTRA_CLKS[OPL_WAIT_BITS-1:0] : {OPL_WAIT_BITS{1'b0}};
                    cap_done <= 1'b0;
                    if (is_read)
                        io_read <= 1'b1;
                    else begin
                        io_write <= 1'b1;
                        io_writedata <= write_data[31:24];
                    end
                    state <= S_WAIT3;
                end else begin
                    state <= S_DONE;
                end
            end

            S_WAIT3: begin
                if (is_read) begin
                    state <= S_CAP3;
                end else if (opl_wait != 0) begin
                    opl_wait <= opl_wait - 1'b1;
                end else begin
                    cpu_dout <= read_accum;
                    cpu_io_ready <= 1'b1;
                    was_active <= !SPLIT_SOC_CLK;
                    state <= S_IDLE;
                end
            end

            S_CAP3: begin
                if (!cap_done) begin
                    read_accum[31:24] <= io_readdata;
                    cap_done <= 1'b1;
                end
                if (opl_wait != 0) begin
                    opl_wait <= opl_wait - 1'b1;
                end else begin
                    cpu_dout <= {cap_done ? read_accum[31:24] : io_readdata, read_accum[23:0]};
                    cpu_io_ready <= 1'b1;
                    was_active <= !SPLIT_SOC_CLK;
                    state <= S_IDLE;
                end
            end

            // ================================================================
            // Done: return result to CPU
            // ================================================================
            S_DONE: begin
                cpu_dout <= read_accum;
                cpu_io_ready <= 1'b1;
                was_active <= !SPLIT_SOC_CLK;
                state <= S_IDLE;
            end

            // ================================================================
            // IDE 32-bit: wait for registered readdata
            // ide_read asserted at S_IDLE. IDE registers readdata at edge+1.
            // At edge+2 (S_IDE32W), ide_readdata has the valid value.
            // ================================================================
            // A fast-mode data read that gets ahead of the HPS holds here until
            // the IDE block has registered the word (ide_hold drops).
            S_IDE32:    if (!ide_hold) state <= S_IDE32W;
            S_IDE32W: begin
                if (is_read)
                    cpu_dout <= ide_readdata;
                cpu_io_ready <= 1'b1;
                was_active <= !SPLIT_SOC_CLK;
                state <= S_IDLE;
            end
        endcase
    end
end

endmodule
