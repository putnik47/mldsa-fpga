# Board firmware (riscv64-unknown-elf-gcc, RV32IM):
#   make boot.hex   boot loader, BRAM init file of the bitstream (only after a boot loader change)
#   make app.bin    ML-DSA Verify application, sent over UART by host/run_board.ps1
#   make sim        app image for the simulation test bench (sim/): jump to 0x100 at address 0, fast UART
RV      = riscv64-unknown-elf-
VERIFY  = ../../soc/fw_verify/mldsa_verify.c
DEPS    = board.h ../../soc/mldsa_regs.h ../../soc/fw_verify/mldsa_verify.h
BIN2HEX = python3 ../../soc/firmware/bin2hex.py
WORDS   = 16384

all: boot.hex app.bin

boot.hex: crt0.S boot.c board.h link_boot.ld
	$(RV)gcc -march=rv32i -mabi=ilp32 -Os -ffreestanding -nostdlib -Wall -Wno-array-bounds -T link_boot.ld crt0.S boot.c -o boot.elf
	$(RV)objcopy -O binary boot.elf boot.bin
	@test $$(stat -c %s boot.bin) -le 256 || (echo "boot loader is larger than 256 bytes"; exit 1)
	$(BIN2HEX) boot.bin boot.hex $(WORDS)

app.bin: crt0.S main.c $(VERIFY) $(DEPS) link_app.ld
	$(RV)gcc -march=rv32im_zicsr -mabi=ilp32 -O2 -ffreestanding -nostdlib -Wall -T link_app.ld crt0.S main.c $(VERIFY) -o app.elf
	$(RV)objcopy -O binary app.elf app.bin
	$(RV)size app.elf

# simulation: app at 0x100 with a fast UART, word 0 = "j 0x100" instead of the boot loader
sim: sim_app.hex
sim_app.hex: crt0.S main.c $(VERIFY) $(DEPS) link_app.ld Makefile
	$(RV)gcc -march=rv32im_zicsr -mabi=ilp32 -O2 -ffreestanding -nostdlib -Wall -DUART_DIVIDER=60 -T link_app.ld crt0.S main.c $(VERIFY) -o sim_app.elf
	$(RV)objcopy -O binary sim_app.elf sim_app.bin
	python3 -c "b=open('sim_app.bin','rb').read(); open('sim_image.bin','wb').write((0x1000006f).to_bytes(4,'little') + bytes(252) + b)"
	$(BIN2HEX) sim_image.bin sim_app.hex $(WORDS)

clean:
	rm -f boot.elf boot.bin boot.hex app.elf app.bin sim_app.elf sim_app.bin sim_image.bin sim_app.hex

.PHONY: all sim clean
