# Out-of-context P&R for Arty A7-35T: utilization and timing
read_verilog -sv kem_sampler.sv
synth_design -top kem_sampler -part xc7a35ticsg324-1L -mode out_of_context
create_clock -name clk -period 10.0 [get_ports clk]
opt_design
place_design
route_design
file mkdir reports
report_utilization -file reports/kem_sampler_utilization.txt
report_timing_summary -file reports/kem_sampler_timing.txt
