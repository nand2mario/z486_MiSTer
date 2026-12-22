derive_pll_clocks
derive_clock_uncertainty

# Reset/control-release paths are intentionally asynchronous.
# Cut them so TimeQuest reports real datapaths.
set_false_path -from [get_registers {*cpu_reset_n*}]
set_false_path -from [get_registers {*reset_sync_r*}]
set_false_path -from [get_registers {*reset_soc_r*}]
set_false_path -from [get_registers {*boot_done*}]

# Hardware debugger indirect state mux (DBG_SEL -> DBG_DATA) is only sampled by
# ARM MMIO reads separated by a dummy readback (~20+ clk_sys cycles), typically
# while clk_cpu is frozen. Give it a 2-cycle multicycle window so the 32:1 tap
# mux never competes with 85 MHz single-cycle CPU datapaths.
set_multicycle_path -to [get_registers {*u_hw_debug*dbg_data_q*}] -setup 2
set_multicycle_path -to [get_registers {*u_hw_debug*dbg_data_q*}] -hold 1
