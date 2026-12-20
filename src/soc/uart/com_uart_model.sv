// com_uart_model.sv: the simulation stand-in for com_uart.v (P2i Lab, 2026-11-30)
//
// The simulator does not read the VHDL 16550 that the board build uses (com_uart.v), so the harness
// gets this register model of a 16550 with the same ports: all its registers, both 16-byte FIFOs,
// the interrupt priorities and identification, the character timeout, the modem status deltas and
// the loopback mode. What it leaves out: the line itself. A character "leaves" CHAR_CYCLES after it
// reaches the shift register (tx stays idle) and comes back only in loopback mode; nothing arrives
// on rx. The first characters sent are printed ("[com1] tx ..."), to see what a program sends.
//
// As on a PC serial card, OUT2 gates the interrupt line (and the loopback mode holds it off).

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

	input            br_ce,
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

localparam integer CHAR_CYCLES = 256;      // a character's time on the line, at any speed
localparam integer TRACE_MAX   = 64;       // characters printed

reg  [7:0] ier, lcr, mcr, scr, dll, dlm;
reg        fifo_en;
reg  [1:0] rx_trig;

reg  [7:0] txq [0:15];
reg  [4:0] tx_n;                           // characters in the FIFO / holding register
reg  [3:0] tx_rd;                          // (the next free place is tx_rd + tx_n)
reg        tsr_busy;
reg  [7:0] tsr;
reg [15:0] tsr_cnt;

reg  [7:0] rxq [0:15];
reg  [4:0] rx_n;
reg  [3:0] rx_wr, rx_rd;
reg        oe;
reg [17:0] to_cnt;                         // character timeout: 4 characters' time
reg        to_flag;

reg        thre_irq;
reg  [3:0] msr_d;                          // DDCD, TERI, DDSR, DCTS (MSR bits 3..0)
reg  [3:0] msr_prev;
integer    n_tx;

wire       dlab  = lcr[7];
wire       loopb = mcr[4];

// modem inputs, true levels, in MSR order: [0] CTS, [1] DSR, [2] RI, [3] DCD
wire [3:0] m_now = loopb ? {mcr[3], mcr[2], mcr[0], mcr[1]} : {~dcd_n, ~ri_n, ~dsr_n, ~cts_n};

wire       thre  = (tx_n == 5'd0);
wire       temt  = thre && !tsr_busy;
wire       dr    = (rx_n != 5'd0);
wire [4:0] trig  = (rx_trig == 2'd0) ? 5'd1 : (rx_trig == 2'd1) ? 5'd4 : (rx_trig == 2'd2) ? 5'd8 : 5'd14;
wire       i_ls  = ier[2] && oe;
wire       i_rda = ier[0] && (fifo_en ? (rx_n >= trig) : dr);
wire       i_to  = ier[0] && fifo_en && to_flag;
wire       i_thr = ier[1] && thre_irq;
wire       i_ms  = ier[3] && (msr_d != 4'd0);
wire       i_any = i_ls || i_rda || i_to || i_thr || i_ms;
wire [2:0] i_id  = i_ls ? 3'b011 : i_rda ? 3'b010 : i_to ? 3'b110 : i_thr ? 3'b001 : 3'b000;
wire [7:0] iir   = {fifo_en, fifo_en, 2'b00, i_any ? i_id : 3'b000, ~i_any};
wire [7:0] lsr   = {1'b0, temt, thre, 3'b000, oe, dr};
wire [7:0] msr   = {m_now[3], m_now[2], m_now[1], m_now[0], msr_d[3], msr_d[2], msr_d[1], msr_d[0]};

assign tx    = 1'b1;
assign rts_n = ~mcr[1] | loopb;
assign dtr_n = ~mcr[0] | loopb;
assign irq   = i_any && mcr[3] && !loopb;

wire rd_now = read && cs;
wire wr_now = write && cs;

always @(posedge clk) begin
	if (rd_now) begin
		case (address)
			3'd0: readdata <= dlab ? dll : (dr ? rxq[rx_rd] : 8'h00);
			3'd1: readdata <= dlab ? dlm : {4'h0, ier[3:0]};
			3'd2: readdata <= iir;
			3'd3: readdata <= lcr;
			3'd4: readdata <= {3'b000, mcr[4:0]};
			3'd5: readdata <= lsr;
			3'd6: readdata <= msr;
			default: readdata <= scr;
		endcase
	end
end

always @(posedge clk) begin
	if (reset) begin
		ier <= 8'd0; lcr <= 8'd0; mcr <= 8'd0; scr <= 8'd0; dll <= 8'd0; dlm <= 8'd0;
		fifo_en <= 1'b0; rx_trig <= 2'd0;
		tx_n <= 5'd0; tx_rd <= 4'd0; tsr_busy <= 1'b0; tsr <= 8'd0; tsr_cnt <= 16'd0;
		rx_n <= 5'd0; rx_wr <= 4'd0; rx_rd <= 4'd0; oe <= 1'b0; to_cnt <= 18'd0; to_flag <= 1'b0;
		thre_irq <= 1'b0; msr_d <= 4'd0; msr_prev <= m_now;
		n_tx <= 0;
	end else begin
		logic [4:0] txn, rxn;
		logic [3:0] txr, rxw, rxr;
		logic       rx_push, rx_pop;
		txn = tx_n; rxn = rx_n; txr = tx_rd; rxw = rx_wr; rxr = rx_rd;
		rx_push = 1'b0; rx_pop = 1'b0;

		// modem status deltas
		msr_prev <= m_now;
		msr_d <= msr_d | {m_now[3] ^ msr_prev[3], msr_prev[2] & ~m_now[2],
		                  m_now[1] ^ msr_prev[1], m_now[0] ^ msr_prev[0]};

		// the shift register: the next character, then its time on the line
		if (tsr_busy) begin
			if (tsr_cnt == 16'd1) begin
				tsr_busy <= 1'b0;
				if (n_tx < TRACE_MAX)
					$display("[com1] tx %02x%s", tsr, loopb ? " (loopback)" : "");
				n_tx <= n_tx + 1;
				if (loopb) rx_push = 1'b1;
			end
			tsr_cnt <= tsr_cnt - 16'd1;
		end else if (txn != 5'd0) begin
			tsr      <= txq[txr];
			tsr_busy <= 1'b1;
			tsr_cnt  <= CHAR_CYCLES[15:0];
			txr      = txr + 4'd1;
			txn      = txn - 5'd1;
			if (txn == 5'd0) thre_irq <= 1'b1;      // the FIFO / holding register just emptied
		end

		// reads with side effects
		if (rd_now) begin
			case (address)
				3'd0: if (!dlab && rxn != 5'd0) rx_pop = 1'b1;
				3'd2: if (i_any && i_id == 3'b001) thre_irq <= 1'b0;
				3'd5: oe <= 1'b0;
				3'd6: msr_d <= 4'd0;
				default: ;
			endcase
		end

		// writes
		if (wr_now) begin
			case (address)
				3'd0: if (dlab) dll <= writedata;
				      else begin
				          if (!fifo_en) begin txq[txr] <= writedata; txn = 5'd1; end   // the holding register
				          else if (txn != 5'd16) begin txq[txr + txn[3:0]] <= writedata; txn = txn + 5'd1; end
				          thre_irq <= 1'b0;
				      end
				3'd1: if (dlab) dlm <= writedata;
				      else begin
				          if (writedata[1] && !ier[1] && txn == 5'd0) thre_irq <= 1'b1;  // enabled while empty
				          ier <= {4'h0, writedata[3:0]};
				      end
				3'd2: begin
				          if (writedata[0] != fifo_en || writedata[1]) begin rxn = 5'd0; rxr = 4'd0; rxw = 4'd0; to_flag <= 1'b0; end
				          if (writedata[0] != fifo_en || writedata[2]) begin txn = 5'd0; txr = 4'd0; end
				          fifo_en <= writedata[0];
				          rx_trig <= writedata[7:6];
				      end
				3'd3: lcr <= writedata;
				3'd4: mcr <= {3'b000, writedata[4:0]};
				3'd7: scr <= writedata;
				default: ;
			endcase
		end

		// the receive FIFO: a character read, a character back from the loopback
		if (rx_pop) begin
			rxr = rxr + 4'd1;
			rxn = rxn - 5'd1;
			to_flag <= 1'b0;
		end
		if (rx_push) begin
			if (rxn == (fifo_en ? 5'd16 : 5'd1)) begin
				oe <= 1'b1;
				if (!fifo_en) rxq[rxr] <= tsr;                     // the 16450 overwrites
			end else begin
				rxq[rxw] <= tsr;
				rxw = rxw + 4'd1;
				rxn = rxn + 5'd1;
			end
			to_flag <= 1'b0;
		end
		// the character timeout: data waiting and nothing read or received for 4 characters
		if (rx_push || rx_pop || rxn == 5'd0 || !fifo_en)
			to_cnt <= 18'd4 * CHAR_CYCLES;
		else if (to_cnt != 18'd0) begin
			to_cnt <= to_cnt - 18'd1;
			if (to_cnt == 18'd1) to_flag <= 1'b1;
		end

		tx_n <= txn; tx_rd <= txr;
		rx_n <= rxn; rx_wr <= rxw; rx_rd <= rxr;
	end
end

endmodule
