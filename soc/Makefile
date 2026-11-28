# make            -> firmware self-test (SHAKE, polynomial product), 16 KB RAM
# make FW=verify  -> ML-DSA-44 Verify on NIST ACVP cases, 64 KB RAM
SIM ?= verilator
TOPLEVEL_LANG = verilog
VERILOG_SOURCES = third_party/picorv32/picorv32.v ../keccak/keccak_round.sv ../keccak/shake.sv ../keccak/rej_sampler.sv ../ntt/tdp_ram.sv ../ntt/poly_arith.sv soc_ram.sv mldsa_accel.sv soc.sv
COCOTB_TOPLEVEL = soc
EXTRA_ARGS += -Wno-fatal -Wno-lint -Wno-style
ifeq ($(FW),verify)
COCOTB_TEST_MODULES = test_verify
EXTRA_ARGS += -GFIRMWARE='"fw_verify/firmware.hex"' -GMEM_WORDS=16384
else
COCOTB_TEST_MODULES = test_soc
endif
include $(shell cocotb-config --makefiles)/Makefile.sim
