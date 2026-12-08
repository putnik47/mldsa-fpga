# make                  -> trng_health tests (SP 800-90B health tests at their cutoffs)
# make TOP=trng         -> TRNG block with the simulation model of the source
SIM ?= verilator
TOPLEVEL_LANG = verilog
TOP ?= trng_health
VERILOG_SOURCES = trng_health.sv trng_src.sv trng.sv
COCOTB_TOPLEVEL = $(TOP)
COCOTB_TEST_MODULES = test_$(TOP)
EXTRA_ARGS += -Wno-fatal
include $(shell cocotb-config --makefiles)/Makefile.sim
