RV = riscv64-unknown-elf-
CFLAGS = -march=rv32im_zicsr -mabi=ilp32 -O2 -ffreestanding -nostdlib -Wall

firmware.hex: start.S main.c mldsa_verify.c mldsa_verify.h ../mldsa_regs.h vectors.h link.ld
	$(RV)gcc $(CFLAGS) -T link.ld start.S main.c mldsa_verify.c -o firmware.elf
	$(RV)objcopy -O binary firmware.elf firmware.bin
	python3 ../firmware/bin2hex.py firmware.bin firmware.hex 16384
	$(RV)size firmware.elf

vectors:             # regenerate vectors.h (needs verify/get_acvp.sh first)
	python3 gen_vectors.py

.PHONY: vectors clean
clean:
	rm -f firmware.elf firmware.bin firmware.hex
