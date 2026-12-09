# make               -> aes_core tests (FIPS 197, NIST ACVP AES-256 ECB if downloaded, random vs verify/aes.py)
# make TOP=ghash     -> GHASH multiplier tests
SIM ?= verilator
TOPLEVEL_LANG = verilog
TOP ?= aes_core
VERILOG_SOURCES = aes_sbox.sv aes_core.sv ghash.sv
COCOTB_TOPLEVEL = $(TOP)
COCOTB_TEST_MODULES = test_$(TOP)
EXTRA_ARGS += -Wno-fatal
include $(shell cocotb-config --makefiles)/Makefile.sim
