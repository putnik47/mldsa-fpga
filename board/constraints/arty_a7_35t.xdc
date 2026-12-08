## Arty A7-35T, ML-DSA board SoC (board_top.v). Pins from the Digilent Arty-A7-35-Master.xdc,
## clocking constraints as in github.com/putnik47/arty35t-picorv32 (without the Ethernet part).

## 100 MHz board clock
set_property -dict { PACKAGE_PIN E3    IOSTANDARD LVCMOS33 } [get_ports { CLK100MHZ }];
create_clock -add -name sys_clk_pin -period 10.00 -waveform {0 5} [get_ports { CLK100MHZ }];

## Reset button, used only for the DDR3 clocking MMCM
set_property -dict { PACKAGE_PIN C2    IOSTANDARD LVCMOS33 } [get_ports { ck_rst }];

## LEDs LD4-LD7
set_property -dict { PACKAGE_PIN H5    IOSTANDARD LVCMOS33 } [get_ports { led[0] }];
set_property -dict { PACKAGE_PIN J5    IOSTANDARD LVCMOS33 } [get_ports { led[1] }];
set_property -dict { PACKAGE_PIN T9    IOSTANDARD LVCMOS33 } [get_ports { led[2] }];
set_property -dict { PACKAGE_PIN T10   IOSTANDARD LVCMOS33 } [get_ports { led[3] }];

## USB-UART (same micro-USB as JTAG)
set_property -dict { PACKAGE_PIN D10   IOSTANDARD LVCMOS33 } [get_ports { uart_rxd_out }];
set_property -dict { PACKAGE_PIN A9    IOSTANDARD LVCMOS33 } [get_ports { uart_txd_in }];

## DDR3 clocking: sys_clk_i / clk_ref_i come from u_ddr3_mmcm in board_top.v ("System Clock: No Buffer")
create_generated_clock -name clk_ddr_fb  -source [get_pins u_ddr3_mmcm/CLKIN1] -multiply_by 1 -divide_by 1 [get_pins u_ddr3_bufg_fb/O]
create_generated_clock -name clk_ddr_sys -source [get_pins u_ddr3_mmcm/CLKIN1] -multiply_by 10 -divide_by 6 [get_pins u_ddr3_bufg_sys/O]
create_generated_clock -name clk_ddr_ref -source [get_pins u_ddr3_mmcm/CLKIN1] -multiply_by 10 -divide_by 5 [get_pins u_ddr3_bufg_ref/O]

## CDC: ddr3_adapter and ddr3_dma cross between CLK100MHZ and ui_clk with toggle + 2FF synchronisers,
## so the whole clock tree derived from sys_clk_i is asynchronous to the CPU clock.
set_clock_groups -asynchronous \
    -group [get_clocks -include_generated_clocks sys_clk_pin] \
    -group [get_clocks -include_generated_clocks clk_ddr_sys];

## TRNG ring oscillators (trng/trng_src.sv): the loops are intended. Their output is asynchronous and
## goes through a two-flop synchroniser, so no timing path into it.
set_property ALLOW_COMBINATORIAL_LOOPS TRUE [get_nets -hierarchical -filter {NAME =~ *u_trng/u_src/g_ro*}]
set_false_path -to [get_pins -hierarchical -filter {NAME =~ *u_trng/u_src/s1_reg/D}]
