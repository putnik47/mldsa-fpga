# Synthesis, implementation and bitstream; reports go to board/reports/.
# Run from board/:  vivado -mode batch -source build_bitstream.tcl
open_project ./build/mldsa_board/mldsa_board.xpr
# the TRNG ring oscillators (trng/trng_src.sv) are combinational loops on purpose; the board constraints
# allow them. Synthesis reports each one as a critical warning, so that message is an info here.
set_msg_config -id {Synth 8-295} -new_severity {INFO}
reset_run synth_1
launch_runs synth_1 -jobs 4
wait_on_run synth_1
if {[get_property PROGRESS [get_runs synth_1]] != "100%"} { error "Synthesis failed" }

launch_runs impl_1 -to_step write_bitstream -jobs 4
wait_on_run impl_1
if {[get_property PROGRESS [get_runs impl_1]] != "100%"} { error "Implementation/bitstream failed" }

open_run impl_1
file mkdir reports
report_utilization -file reports/utilization.txt
report_utilization -hierarchical -hierarchical_depth 3 -file reports/utilization_hier.txt
report_timing_summary -file reports/timing.txt
file copy -force [get_property DIRECTORY [get_runs impl_1]]/board_top.bit ./build/board_top.bit
puts "BUILD_OK: build/board_top.bit"
