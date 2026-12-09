# Vivado project for the ML-DSA board SoC on the Arty A7-35T, MIG IP generated from ip/mig.prj.
# Run from board/:  vivado -mode batch -source create_project.tcl
# Needs fw/boot.hex (make -C fw boot.hex) because the boot loader is the BRAM init file.
set proj_name "mldsa_board"
set proj_dir  "./build/$proj_name"
set part      "xc7a35ticsg324-1L"

create_project $proj_name $proj_dir -part $part -force

create_ip -name mig_7series -vendor xilinx.com -library ip -module_name mig_7series_0
set_property CONFIG.XML_INPUT_FILE [file normalize "./ip/mig.prj"] [get_ips mig_7series_0]
generate_target {instantiation_template} [get_ips mig_7series_0]
generate_target all [get_ips mig_7series_0]
set ip_root [file normalize "$proj_dir/$proj_name.gen/sources_1/ip/mig_7series_0/mig_7series_0"]

add_files -norecurse {
    ../soc/third_party/vexriscv/VexRiscv.v
    ./rtl/simpleuart.v
    ./rtl/reset_gen.v
    ./rtl/ddr3_arbiter.v
    ./rtl/ddr3_wb_bridge.v
    ../keccak/keccak_round.sv
    ../keccak/shake.sv
    ../keccak/rej_sampler.sv
    ../ntt/tdp_ram.sv
    ../ntt/poly_arith.sv
    ../kem/kem_poly.sv
    ../kem/kem_sampler.sv
    ../kem/kem_cbd.sv
    ../trng/trng_src.sv
    ../trng/trng_health.sv
    ../trng/trng.sv
    ../aes/aes_sbox.sv
    ../aes/aes_core.sv
    ../aes/ghash.sv
    ../soc/accel_dma.sv
    ../soc/mldsa_accel.sv
    ./rtl/board_core.v
    ./rtl/board_top.v
}
set_property top board_top [current_fileset]
set_property generic {FIRMWARE_FILE=boot.hex ZETA_FILE=zetas.mem KEM_ZETA_FILE=kem_zetas.mem} [current_fileset]

# $readmemh files: Vivado finds them by name when they are part of the project
add_files -norecurse ./fw/boot.hex ../ntt/zetas.mem ../kem/kem_zetas.mem
set_property file_type "Memory Initialization Files" [get_files boot.hex]
set_property file_type "Memory Initialization Files" [get_files zetas.mem]
set_property file_type "Memory Initialization Files" [get_files kem_zetas.mem]

add_files -fileset constrs_1 -norecurse ./constraints/arty_a7_35t.xdc
# fixed placement and routing of the TRNG ring oscillators (constraints/gen_trng_xdc.py)
add_files -fileset constrs_1 -norecurse ./constraints/trng_placement.xdc
# routing of the rings, captured from a routed build (constraints/capture_trng_routes.tcl)
add_files -fileset constrs_1 -norecurse ./constraints/trng_routes.xdc
set_property USED_IN_SYNTHESIS false [get_files trng_routes.xdc]
add_files -fileset constrs_1 -norecurse "$ip_root/user_design/constraints/mig_7series_0.xdc"

update_compile_order -fileset sources_1
puts "CREATE_PROJECT_OK"
