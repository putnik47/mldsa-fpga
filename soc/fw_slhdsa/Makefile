# SLH-DSA-SHAKE-256s Verify test firmware for the simulation SoC (256 KB RAM): NIST ACVP sigVer cases.
#   make           firmware.hex (PicoRV32 SoC) and firmware_vex.hex (VexRiscv SoC)
#   make vectors   regenerate vectors.h from the ACVP files (needs verify/get_acvp.sh first)
RV = riscv64-unknown-elf-
CFLAGS = -march=rv32im_zicsr -mabi=ilp32 -O2 -ffreestanding -nostdlib -Wall
SRC = start.S main.c slhdsa.c
DEPS = slhdsa.h vectors.h ../mldsa_regs.h ../shake_io.h link.ld Makefile

all: firmware.hex firmware_vex.hex

firmware.hex: $(SRC) $(DEPS)
	$(RV)gcc $(CFLAGS) -T link.ld $(SRC) -o firmware.elf
	$(RV)objcopy -O binary firmware.elf firmware.bin
	python3 ../firmware/bin2hex.py firmware.bin $@ 65536
	$(RV)size firmware.elf

firmware_vex.hex: $(SRC) $(DEPS)
	$(RV)gcc $(CFLAGS) -DCPU_VEX -T link.ld $(SRC) -o firmware_vex.elf
	$(RV)objcopy -O binary firmware_vex.elf firmware_vex.bin
	python3 ../firmware/bin2hex.py firmware_vex.bin $@ 65536
	$(RV)size firmware_vex.elf

vectors:
	python3 gen_vectors.py

.PHONY: all vectors
