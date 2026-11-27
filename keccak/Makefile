# make            -> Keccak permutation tests
# make TOP=shake  -> SHAKE sponge tests
SIM ?= verilator
TOPLEVEL_LANG = verilog
TOP ?= keccak_f1600
VERILOG_SOURCES = keccak_round.sv keccak_f1600.sv shake.sv
COCOTB_TOPLEVEL = $(TOP)
COCOTB_TEST_MODULES = $(if $(filter shake,$(TOP)),test_shake,test_keccak)
EXTRA_ARGS += -Wno-fatal
include $(shell cocotb-config --makefiles)/Makefile.sim
