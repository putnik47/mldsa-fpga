# Out-of-context P&R of the VexRiscv simulation SoC (soc_vex.sv) with 64 KB RAM for Arty A7-35T
read_verilog third_party/vexriscv/VexRiscv.v
read_verilog -sv ../keccak/keccak_round.sv ../keccak/shake.sv ../keccak/rej_sampler.sv ../ntt/tdp_ram.sv ../ntt/poly_arith.sv ../kem/kem_poly.sv ../kem/kem_sampler.sv mldsa_accel.sv soc_vex.sv
synth_design -top soc_vex -generic MEM_WORDS=16384 -part xc7a35ticsg324-1L -mode out_of_context
create_clock -name clk -period 10.0 [get_ports clk]
opt_design
place_design
route_design
file mkdir reports_vex
report_utilization -hierarchical -file reports_vex/utilization_hier.txt
report_utilization -file reports_vex/utilization.txt
report_timing_summary -file reports_vex/timing.txt
