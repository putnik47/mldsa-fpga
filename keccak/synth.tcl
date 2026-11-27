# Out-of-context synthesis for Arty A7-35T: utilization and timing estimate
read_verilog -sv keccak_round.sv keccak_f1600.sv
synth_design -top keccak_f1600 -part xc7a35ticsg324-1L -mode out_of_context
create_clock -name clk -period 10.0 [get_ports clk]
opt_design
place_design
route_design
file mkdir reports
report_utilization -file reports/utilization.txt
report_timing_summary -file reports/timing.txt
