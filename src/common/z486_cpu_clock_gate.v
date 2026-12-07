`timescale 1ns/1ps

// Glitch-free CPU clock gate for z486 hardware debugging on Cyclone V (DE10-Nano).
// Synthesis: uses Cyclone V's dedicated global clock enable block (cyclonev_clkena)
// with falling-edge enable registration so clk_cpu stays on a low-skew GCLK spine
// with zero fabric clock-enable fanout.
// Simulation: uses a matching low-phase latch ICG so ce updates on posedge clk_in
// take effect cleanly on the next rising edge without runt pulses.
module z486_cpu_clock_gate (
    input  wire clk_in,
    input  wire ce,
    output wire clk_out
);
`ifdef ALTERA_RESERVED_QIS
    cyclonev_clkena #(
        .clock_type        ("Global Clock"),
        .ena_register_mode ("falling edge"),
        .disable_mode      ("low")
    ) u_clkena (
        .inclk  (clk_in),
        .ena    (ce),
        .enaout (),
        .outclk (clk_out)
    );
`else
    /* verilator lint_off COMBDLY */
    /* verilator lint_off PROCASSINIT */
    reg ce_latched = 1'b1;
    always @(clk_in or ce) begin
        if (!clk_in)
            ce_latched <= ce;
    end
    /* verilator lint_on PROCASSINIT */
    /* verilator lint_on COMBDLY */
    assign clk_out = clk_in & ce_latched;
`endif
endmodule
