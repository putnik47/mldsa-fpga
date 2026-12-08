# ML-KEM test firmware for the simulation SoC (128 KB RAM): KeyGen, Encaps, Decaps on NIST ACVP cases.
#   make           firmware_k2.hex, firmware_k3.hex, firmware_k4.hex (ML-KEM-512 / 768 / 1024) for the PicoRV32 SoC
#                  and firmware_vex_k2.hex ... for the VexRiscv SoC (soc_vex.sv)
#   make vectors   regenerate vectors_k*.h from the ACVP files (needs verify/get_acvp.sh first)
RV = riscv64-unknown-elf-
CFLAGS = -march=rv32im_zicsr -mabi=ilp32 -O2 -ffreestanding -nostdlib -Wall
SRC = start.S main.c mlkem.c

all: firmware_k2.hex firmware_k3.hex firmware_k4.hex firmware_vex_k2.hex firmware_vex_k3.hex firmware_vex_k4.hex

firmware_k%.hex: $(SRC) mlkem.h vectors_k%.h ../mldsa_regs.h ../shake_io.h ../trng_io.h link.ld Makefile
	$(RV)gcc $(CFLAGS) -DMLKEM_K=$* -T link.ld $(SRC) -o firmware_k$*.elf
	$(RV)objcopy -O binary firmware_k$*.elf firmware_k$*.bin
	python3 ../firmware/bin2hex.py firmware_k$*.bin $@ 32768
	$(RV)size firmware_k$*.elf

firmware_vex_k%.hex: $(SRC) mlkem.h vectors_k%.h ../mldsa_regs.h ../shake_io.h ../trng_io.h link.ld Makefile
	$(RV)gcc $(CFLAGS) -DCPU_VEX -DMLKEM_K=$* -T link.ld $(SRC) -o firmware_vex_k$*.elf
	$(RV)objcopy -O binary firmware_vex_k$*.elf firmware_vex_k$*.bin
	python3 ../firmware/bin2hex.py firmware_vex_k$*.bin $@ 32768

vectors:
	python3 gen_vectors.py

.PHONY: all vectors clean
.PRECIOUS: firmware_k%.hex firmware_vex_k%.hex
clean:
	rm -f firmware_*k*.elf firmware_*k*.bin firmware_*k*.hex
