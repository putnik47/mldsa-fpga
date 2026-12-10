# make            -> firmware self-test (SHAKE, polynomial product), 16 KB RAM
# make FW=mldsa [L=44|65|87] -> ML-DSA-44/65/87 KeyGen, Sign and Verify on NIST ACVP cases, 256 KB RAM
# make FW=mlkem [K=2|3|4] -> ML-KEM-512/768/1024 KeyGen, Encaps, Decaps on NIST ACVP cases, 128 KB RAM
# make FW=aes     -> AES-256-GCM and CTR_DRBG on NIST cases, 128 KB RAM
# make FW=slhdsa  -> SLH-DSA-SHAKE-256s Verify on NIST cases, 256 KB RAM
# CPU=vex (with FW=mldsa, FW=mlkem, FW=aes or FW=slhdsa) -> the same on the VexRiscv SoC (soc_vex.sv) instead of PicoRV32
SIM ?= verilator
CPU ?= pico
TOPLEVEL_LANG = verilog
ACCEL_SOURCES = ../keccak/keccak_round.sv ../keccak/shake.sv ../keccak/rej_sampler.sv ../ntt/tdp_ram.sv ../ntt/poly_arith.sv ../kem/kem_poly.sv ../kem/kem_sampler.sv ../kem/kem_cbd.sv ../trng/trng_src.sv ../trng/trng_health.sv ../trng/trng.sv ../aes/aes_sbox.sv ../aes/aes_core.sv ../aes/ghash.sv accel_dma.sv mldsa_accel.sv
ifeq ($(CPU),vex)
VERILOG_SOURCES = third_party/vexriscv/VexRiscv.v $(ACCEL_SOURCES) soc_vex.sv
COCOTB_TOPLEVEL = soc_vex
FWP = firmware_vex
SIM_BUILD ?= sim_build
override SIM_BUILD := $(SIM_BUILD)_vex
else
VERILOG_SOURCES = third_party/picorv32/picorv32.v $(ACCEL_SOURCES) soc_ram.sv soc.sv
COCOTB_TOPLEVEL = soc
FWP = firmware
endif
EXTRA_ARGS += -Wno-fatal -Wno-lint -Wno-style
ifeq ($(FW),mldsa)
L ?= 44
SIM_BUILD ?= sim_build
override SIM_BUILD := $(SIM_BUILD)_dsa$(L)
COCOTB_TEST_MODULES = test_mldsa
EXTRA_ARGS += -GFIRMWARE='"fw_mldsa/$(FWP)_$(L).hex"' -GMEM_WORDS=65536
else ifeq ($(FW),mlkem)
K ?= 3
# the firmware is a Verilator parameter: a build is only reused for the same K
SIM_BUILD ?= sim_build
override SIM_BUILD := $(SIM_BUILD)_k$(K)
COCOTB_TEST_MODULES = test_mlkem
EXTRA_ARGS += -GFIRMWARE='"fw_mlkem/$(FWP)_k$(K).hex"' -GMEM_WORDS=32768
else ifeq ($(FW),slhdsa)
SIM_BUILD ?= sim_build
override SIM_BUILD := $(SIM_BUILD)_slh
COCOTB_TEST_MODULES = test_slhdsa
EXTRA_ARGS += -GFIRMWARE='"fw_slhdsa/$(FWP).hex"' -GMEM_WORDS=65536
else ifeq ($(FW),aes)
COCOTB_TEST_MODULES = test_aes
EXTRA_ARGS += -GFIRMWARE='"fw_aes/$(FWP).hex"' -GMEM_WORDS=32768
else
COCOTB_TEST_MODULES = test_soc
endif
include $(shell cocotb-config --makefiles)/Makefile.sim
