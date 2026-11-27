RV = riscv64-unknown-elf-
CFLAGS = -march=rv32im_zicsr -mabi=ilp32 -Os -ffreestanding -nostdlib -Wall

firmware.hex: start.S main.c vectors.h link.ld
	$(RV)gcc $(CFLAGS) -T link.ld start.S main.c -o firmware.elf
	$(RV)objcopy -O binary firmware.elf firmware.bin
	python3 bin2hex.py firmware.bin firmware.hex 4096
	$(RV)size firmware.elf

vectors.h: gen_vectors.py ../../ntt/mldsa_ref.py
	python3 gen_vectors.py

clean:
	rm -f firmware.elf firmware.bin firmware.hex vectors.h
