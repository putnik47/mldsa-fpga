SIM ?= verilator
TOPLEVEL_LANG = verilog
VERILOG_SOURCES = third_party/picorv32/picorv32.v ../keccak/keccak_round.sv ../keccak/shake.sv ../ntt/tdp_ram.sv ../ntt/poly_arith.sv soc_ram.sv soc.sv
COCOTB_TOPLEVEL = soc
COCOTB_TEST_MODULES = test_soc
EXTRA_ARGS += -Wno-fatal -Wno-lint -Wno-style
include $(shell cocotb-config --makefiles)/Makefile.sim
