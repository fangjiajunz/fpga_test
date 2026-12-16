# Cyclone IV E EP4CE10F17C8, top.v, PLL c0 = 100 MHz, c1 = 100 MHz / -75 deg.
# Keep sys_clk and both PLL outputs related. Do not hide all 50/100 MHz paths.
create_clock -name sys_clk -period 20.000 [get_ports {sys_clk}]
derive_pll_clocks

# The clock is forwarded directly from PLL c1. Include its actual output routing
# in both directions. Phase is inherited from c1, not applied a second time.
set pll_c1 [get_pins {u_pll_100m|altpll_component|auto_generated|pll1|clk[1]}]
create_generated_clock -name sdram_ck_pin -source $pll_c1 -divide_by 1 [get_ports {sdram_clk}]
derive_clock_uncertainty

# Winbond W9825G6KH-6, Rev A05, section 9.5, CL=3, ns.
# Replace estimates with board-specific flight times when trace data is available.
# Write skew = worst DQ/address/control to CK mismatch (either direction).
# Read flight = outbound CK plus returning DQ, excluding FPGA pin delays.
set wr_skew 0.250
set rd_flight_min 0.000
set rd_flight_max 1.000

set dq [get_ports {sdram_data[*]}]
set sdr_out [get_ports {sdram_addr[*] sdram_ba[*] sdram_cs_n sdram_ras_n sdram_cas_n sdram_we_n sdram_cke sdram_dqm[*] sdram_data[*]}]
# Address, commands, CKE, DQM and write data: tSU=1.5, tH=0.8.
set_output_delay -clock sdram_ck_pin -max [expr {1.500 + $wr_skew}] $sdr_out
set_output_delay -clock sdram_ck_pin -min [expr {-0.800 - $wr_skew}] $sdr_out

# Read data: tAC(max)=5.0, tOH(min)=3.0. Data changes every cycle.
set_input_delay -clock sdram_ck_pin -max [expr {5.000 + $rd_flight_max}] $dq
set_input_delay -clock sdram_ck_pin -min [expr {3.000 + $rd_flight_min}] $dq
# c1 leads c0 by 2.083 ns. The next c0 edge samples the PREVIOUS word.
# With READ at c0 cycle 0, CL3 launches word 0 after T2 (27.917 ns); PHY captures
# at 40 ns, rd_ack transfers that registered word at 50 ns. Check setup
# at +12.083 ns and hold at +2.083 ns; this is not a CL3 timing waiver.
set_multicycle_path -setup -end 2 -from $dq -to [get_clocks {u_pll_100m|altpll_component|auto_generated|pll1|clk[0]}]
# Keep the default hold multiplier (0). A hold multiplier of 1 here would
# incorrectly check -7.917 ns and skip the next word in this continuous stream.

# Asynchronous inputs: only cut the pad to the receiving synchronizer.
set_false_path -from [get_ports {uart_rxd}] -to [get_registers {*|u_uart_rx|rx_sync_d0}]
set_false_path -from [get_ports {key[0]}] -to [get_registers {*|u_ax_debounce_0|btn_sync_d0}]
# External reset only feeds the asynchronous reset of these synchronizers.
# Keep recovery/removal checks from their outputs to downstream logic.
set_false_path -from [get_ports {sys_rst_n}] -to [get_registers {u_rst_sync_*|sync_reg[*] u_pll_100m|altpll_component|auto_generated|pll_lock_sync}]
# No external synchronous capture clock for LEDs or asynchronous UART TX.
set_false_path -to [get_ports {led[*] uart_txd}]
