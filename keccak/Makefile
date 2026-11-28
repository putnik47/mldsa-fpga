# make            -> Keccak permutation tests
# make TOP=shake  -> SHAKE sponge tests
# make TOP=rej_sampler -> RejNTTPoly sampler tests
SIM ?= verilator
TOPLEVEL_LANG = verilog
TOP ?= keccak_f1600
VERILOG_SOURCES = keccak_round.sv keccak_f1600.sv shake.sv rej_sampler.sv
COCOTB_TOPLEVEL = $(TOP)
COCOTB_TEST_MODULES = $(if $(filter shake,$(TOP)),test_shake,$(if $(filter rej_sampler,$(TOP)),test_sampler,test_keccak))
EXTRA_ARGS += -Wno-fatal
include $(shell cocotb-config --makefiles)/Makefile.sim
