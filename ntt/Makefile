# make            -> NTT only (step 3)
# make TOP=poly   -> NTT, INTT, PWM (step 3b)
SIM ?= verilator
TOPLEVEL_LANG = verilog
TOP ?= ntt
VERILOG_SOURCES = tdp_ram.sv ntt.sv poly_arith.sv
COCOTB_TOPLEVEL = $(if $(filter poly,$(TOP)),poly_arith,ntt)
COCOTB_TEST_MODULES = $(if $(filter poly,$(TOP)),test_poly,test_ntt)
EXTRA_ARGS += -Wno-fatal
include $(shell cocotb-config --makefiles)/Makefile.sim
