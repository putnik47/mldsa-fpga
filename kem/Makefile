# make                  -> kem_poly tests: NTT, INTT, BaseCaseMultiply, polynomial product, ML-KEM-768 key generation
# make TOP=kem_sampler  -> SampleNTT sampler tests
# make TOP=kem_cbd      -> SamplePolyCBD sampler tests
SIM ?= verilator
TOPLEVEL_LANG = verilog
TOP ?= kem_poly
VERILOG_SOURCES = ../ntt/tdp_ram.sv kem_poly.sv kem_sampler.sv kem_cbd.sv
COCOTB_TOPLEVEL = $(TOP)
COCOTB_TEST_MODULES = test_$(TOP)
EXTRA_ARGS += -Wno-fatal
include $(shell cocotb-config --makefiles)/Makefile.sim
