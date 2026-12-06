# make  -> kem_poly tests: NTT, INTT, BaseCaseMultiply, polynomial product, ML-KEM-768 key generation
SIM ?= verilator
TOPLEVEL_LANG = verilog
VERILOG_SOURCES = ../ntt/tdp_ram.sv kem_poly.sv
COCOTB_TOPLEVEL = kem_poly
COCOTB_TEST_MODULES = test_kem_poly
EXTRA_ARGS += -Wno-fatal
include $(shell cocotb-config --makefiles)/Makefile.sim
