# Board firmware (riscv64-unknown-elf-gcc, RV32IM):
#   make boot.hex   secure boot ROM (ML-DSA-87 and SLH-DSA-SHAKE-256s signature check), BRAM init file of the bitstream (only after a
#                   change of the ROM or of its key, boot_key.h from host/boot_keygen.py)
#   make app.bin    ML-DSA-44 application, sent over UART by host/run_board.ps1 and host/sign.ps1
#   make app_65.bin, app_87.bin   the same for ML-DSA-65 and 87 (host scripts: -Level 65 / 87)
#   make kem.bin    ML-KEM application, sent over UART by host/kem_demo.ps1
#   make sim        app image for the simulation test bench (sim/): jump to 0x6000 at address 0, fast UART
# The applications run only when signed: host/boot_image.ps1 signs them (host/sign_image.py) on the way to the board.
RV      = riscv64-unknown-elf-
VERIFY  = ../../soc/fw_mldsa/mldsa.c
DEPS    = board.h ../../soc/mldsa_regs.h ../../soc/shake_io.h ../../soc/trng_io.h ../../soc/aes_io.h ../../soc/rng_io.h ../../soc/fw_mldsa/mldsa.h
BIN2HEX = python3 ../../soc/firmware/bin2hex.py
WORDS   = 32768

all: boot.hex app.bin app_65.bin app_87.bin kem.bin

# only Verify of ML-DSA-87 is linked (--gc-sections drops KeyGen and Sign), and Verify of SLH-DSA-SHAKE-256s
SLH = ../../soc/fw_slhdsa/slhdsa.c
boot.hex: crt0.S boot.c boot_key.h $(VERIFY) $(SLH) ../../soc/fw_slhdsa/slhdsa.h $(DEPS) link_boot.ld
	$(RV)gcc -march=rv32im_zicsr -mabi=ilp32 -Os -ffreestanding -nostdlib -Wall -DCPU_VEX -DMLDSA_LEVEL=87 \
	    -ffunction-sections -fdata-sections -Wl,--gc-sections -T link_boot.ld crt0.S boot.c $(VERIFY) $(SLH) -o boot.elf
	$(RV)objcopy -O binary -j .text -j .rodata -j .data boot.elf boot.bin
	$(RV)size boot.elf
	$(BIN2HEX) boot.bin boot.hex $(WORDS)

app.bin: crt0.S main.c $(VERIFY) $(DEPS) link_app.ld
	$(RV)gcc -march=rv32im_zicsr -mabi=ilp32 -O2 -ffreestanding -nostdlib -Wall -DCPU_VEX -T link_app.ld crt0.S main.c $(VERIFY) -o app.elf
	$(RV)objcopy -O binary app.elf app.bin
	$(RV)size app.elf

app_%.bin: crt0.S main.c $(VERIFY) $(DEPS) link_app.ld
	$(RV)gcc -march=rv32im_zicsr -mabi=ilp32 -O2 -ffreestanding -nostdlib -Wall -DCPU_VEX -DMLDSA_LEVEL=$* -T link_app.ld crt0.S main.c $(VERIFY) -o app_$*.elf
	$(RV)objcopy -O binary app_$*.elf $@
	$(RV)size app_$*.elf

# ML-KEM application (KeyGen / Encaps / Decaps over UART, host/kem_demo.ps1); K = 2, 3 or 4
K ?= 3
kem.bin: crt0.S kem_main.c ../../soc/fw_mlkem/mlkem.c ../../soc/fw_mlkem/mlkem.h board.h ../../soc/mldsa_regs.h ../../soc/shake_io.h ../../soc/trng_io.h ../../soc/aes_io.h ../../soc/rng_io.h link_app.ld Makefile
	$(RV)gcc -march=rv32im_zicsr -mabi=ilp32 -O2 -ffreestanding -nostdlib -Wall -DCPU_VEX -DMLKEM_K=$(K) -T link_app.ld crt0.S kem_main.c ../../soc/fw_mlkem/mlkem.c -o kem.elf
	$(RV)objcopy -O binary kem.elf kem.bin
	$(RV)size kem.elf

# simulation: app at 0x6000 with a fast UART, word 0 = "j 0x6000" instead of the boot ROM
sim: sim_app.hex
sim_app.hex: crt0.S main.c $(VERIFY) $(DEPS) link_app.ld Makefile
	$(RV)gcc -march=rv32im_zicsr -mabi=ilp32 -O2 -ffreestanding -nostdlib -Wall -DUART_DIVIDER=60 -DCPU_VEX -T link_app.ld crt0.S main.c $(VERIFY) -o sim_app.elf
	$(RV)objcopy -O binary sim_app.elf sim_app.bin
	python3 -c "b=open('sim_app.bin','rb').read(); open('sim_image.bin','wb').write((0x0000606f).to_bytes(4,'little') + bytes(0x6000 - 4) + b)"
	$(BIN2HEX) sim_image.bin sim_app.hex $(WORDS)

clean:
	rm -f boot.elf boot.bin boot.hex app.elf app.bin app_*.elf app_*.bin *.img kem.elf kem.bin sim_app.elf sim_app.bin sim_image.bin sim_app.hex

.PHONY: all sim clean
