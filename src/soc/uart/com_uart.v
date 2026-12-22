// com_uart.v: a PC serial port (16550, COM1) for z486 (P2i Lab, 2026-11-30)
//
// From ao486's rtl/soc/uart/uart.v (Copyright (C) 2020 Alexey Melnikov), with the same 16550: the
// OpenCores gh_uart_16550 by H LeFevre and George Huber, which ao486 links to the MiSTer's serial
// line for PPP (internet), a terminal or a modem. Two changes:
//  - the 16550's reference clock (1.8432 MHz on a PC serial card) is an enable of clk (br_ce),
//    so the port needs no clock of its own: BR_clk is clk (gh_baud_rate_gen counts on BR_CE);
//  - OUT2 gates the interrupt line, as on a PC serial card (the 16550's INTR reaches IRQ 4 only
//    while the program sets OUT2 in the modem control register).
// The simulation uses com_uart_model.sv instead (Verilator does not read VHDL).

module com_uart
(
	input            clk,
	input            reset,

	input      [2:0] address,
	input            write,
	input      [7:0] writedata,
	input            read,
	output reg [7:0] readdata,
	input            cs,

	input            br_ce,          // the 16550's reference clock, as an enable of clk
	input            rx,
	output           tx,
	input            cts_n,
	input            dcd_n,
	input            dsr_n,
	input            ri_n,
	output           rts_n,
	output           dtr_n,

	output           irq
);

wire [7:0] data;
wire       intr;
wire       out2_n;

gh_uart_16550 uart_16550
(
	.clk(clk),
	.BR_clk(clk),
	.BR_CE(br_ce),
	.rst(reset),
	.CS(cs & (read | write)),
	.WR(write),
	.ADD(address),
	.D(writedata),
	.RD(data),

	.sRX(rx),
	.CTSn(cts_n),
	.DSRn(dsr_n),
	.RIn(ri_n),
	.DCDn(dcd_n),

	.sTX(tx),
	.DTRn(dtr_n),
	.RTSn(rts_n),
	.OUT2n(out2_n),
	.IRQ(intr)
);

assign irq = intr & ~out2_n;

always @(posedge clk) if(read & cs) readdata <= data;

endmodule
