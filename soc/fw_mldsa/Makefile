# ML-DSA test firmware for the simulation SoC (256 KB RAM): KeyGen, Sign and Verify on NIST ACVP cases.
#   make           firmware_44.hex, firmware_65.hex, firmware_87.hex (ML-DSA-44 / 65 / 87) for the PicoRV32 SoC
#                  and firmware_vex_44.hex ... for the VexRiscv SoC (soc_vex.sv)
#   make vectors   regenerate vectors_65.h and vectors_87.h from the ACVP files (needs verify/get_acvp.sh first)
RV = riscv64-unknown-elf-
CFLAGS = -march=rv32im_zicsr -mabi=ilp32 -O2 -ffreestanding -nostdlib -Wall
SRC = start.S main.c mldsa.c
DEPS = mldsa.h ../mldsa_regs.h ../shake_io.h ../trng_io.h link.ld Makefile

all: firmware_44.hex firmware_65.hex firmware_87.hex firmware_vex_44.hex firmware_vex_65.hex firmware_vex_87.hex

firmware_%.hex: $(SRC) vectors_%.h $(DEPS)
	$(RV)gcc $(CFLAGS) -DMLDSA_LEVEL=$* -T link.ld $(SRC) -o firmware_$*.elf
	$(RV)objcopy -O binary firmware_$*.elf firmware_$*.bin
	python3 ../firmware/bin2hex.py firmware_$*.bin $@ 65536
	$(RV)size firmware_$*.elf

firmware_vex_%.hex: $(SRC) vectors_%.h $(DEPS)
	$(RV)gcc $(CFLAGS) -DCPU_VEX -DMLDSA_LEVEL=$* -T link.ld $(SRC) -o firmware_vex_$*.elf
	$(RV)objcopy -O binary firmware_vex_$*.elf firmware_vex_$*.bin
	python3 ../firmware/bin2hex.py firmware_vex_$*.bin $@ 65536
	$(RV)size firmware_vex_$*.elf

vectors:
	python3 gen_vectors.py

.PHONY: all vectors clean
.PRECIOUS: firmware_%.hex firmware_vex_%.hex
clean:
	rm -f firmware*.elf firmware*.bin firmware*.hex
