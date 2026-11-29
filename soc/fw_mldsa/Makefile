# ML-DSA-44 test firmware for the simulation SoC (128 KB RAM): KeyGen, Sign and Verify on NIST ACVP cases.
#   make           firmware.hex (vectors.h is committed, so no download is needed)
#   make vectors   regenerate vectors.h from the ACVP files (needs verify/get_acvp.sh first)
RV = riscv64-unknown-elf-
CFLAGS = -march=rv32im_zicsr -mabi=ilp32 -O2 -ffreestanding -nostdlib -Wall

firmware.hex: start.S main.c mldsa44.c mldsa44.h ../mldsa_regs.h vectors.h link.ld Makefile
	$(RV)gcc $(CFLAGS) -T link.ld start.S main.c mldsa44.c -o firmware.elf
	$(RV)objcopy -O binary firmware.elf firmware.bin
	python3 ../firmware/bin2hex.py firmware.bin firmware.hex 32768
	$(RV)size firmware.elf

vectors:
	python3 gen_vectors.py

.PHONY: vectors clean
clean:
	rm -f firmware.elf firmware.bin firmware.hex
