# make            -> firmware self-test (SHAKE, polynomial product), 16 KB RAM
# make FW=mldsa   -> ML-DSA-44 KeyGen, Sign and Verify on NIST ACVP cases, 128 KB RAM
SIM ?= verilator
TOPLEVEL_LANG = verilog
VERILOG_SOURCES = third_party/picorv32/picorv32.v ../keccak/keccak_round.sv ../keccak/shake.sv ../keccak/rej_sampler.sv ../ntt/tdp_ram.sv ../ntt/poly_arith.sv soc_ram.sv mldsa_accel.sv soc.sv
COCOTB_TOPLEVEL = soc
EXTRA_ARGS += -Wno-fatal -Wno-lint -Wno-style
ifeq ($(FW),mldsa)
COCOTB_TEST_MODULES = test_mldsa
EXTRA_ARGS += -GFIRMWARE='"fw_mldsa/firmware.hex"' -GMEM_WORDS=32768
else
COCOTB_TEST_MODULES = test_soc
endif
include $(shell cocotb-config --makefiles)/Makefile.sim
