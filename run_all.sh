#!/bin/bash
# Run every simulation test except the board one (board/sim, xsim): Keccak, SHAKE/SHA3, sampler, NTT, polynomial unit,
# the ML-KEM polynomial unit, SampleNTT and CBD samplers, the entropy source health tests, AES-256 and GHASH,
# the PicoRV32 SoC, ML-DSA-44/65/87 KeyGen, Sign and Verify, SLH-DSA-SHAKE-256s Verify, ML-KEM-512/768/1024 KeyGen,
# Encaps, Decaps and AES-256-GCM / CTR_DRBG on it, and the same firmware on the VexRiscv SoC.
# Needs: Verilator >= 5.036, Python 3 with cocotb >= 2.0 and numpy, riscv64-unknown-elf-gcc.
# Optional: VENV=/path/to/venv ./run_all.sh
set -e
cd "$(dirname "$0")"
if [ -n "${VENV:-}" ]; then source "$VENV/bin/activate"; fi

make -C keccak SIM=verilator SIM_BUILD=/tmp/mldsa_keccak TOP=keccak_f1600
make -C keccak SIM=verilator SIM_BUILD=/tmp/mldsa_shake  TOP=shake
make -C keccak SIM=verilator SIM_BUILD=/tmp/mldsa_smp    TOP=rej_sampler
python3 ntt/mldsa_ref.py
make -C ntt    SIM=verilator SIM_BUILD=/tmp/mldsa_ntt    TOP=ntt
make -C ntt    SIM=verilator SIM_BUILD=/tmp/mldsa_poly   TOP=poly
python3 kem/kem_ref.py                   # ML-KEM: Barrett check over every input, twiddle ROM
make -C kem    SIM=verilator SIM_BUILD=/tmp/mlkem_poly
make -C kem    SIM=verilator SIM_BUILD=/tmp/mlkem_smp TOP=kem_sampler
make -C kem    SIM=verilator SIM_BUILD=/tmp/mlkem_cbd TOP=kem_cbd
make -C trng   SIM=verilator SIM_BUILD=/tmp/trng_health
make -C trng   SIM=verilator SIM_BUILD=/tmp/trng TOP=trng
make -C aes    SIM=verilator SIM_BUILD=/tmp/aes_core
make -C aes    SIM=verilator SIM_BUILD=/tmp/aes_ghash TOP=ghash
make -C soc/firmware
make -C soc    SIM=verilator SIM_BUILD=/tmp/mldsa_soc
make -C soc/fw_mldsa all
for l in 44 65 87; do make -C soc SIM=verilator SIM_BUILD=/tmp/mldsa_soc_mldsa FW=mldsa L=$l; done
make -C soc/fw_slhdsa all
make -C soc    SIM=verilator SIM_BUILD=/tmp/slh_soc FW=slhdsa
make -C soc/fw_mlkem all
for k in 2 3 4; do make -C soc SIM=verilator SIM_BUILD=/tmp/mlkem_soc FW=mlkem K=$k; done
make -C soc/fw_aes all
make -C soc    SIM=verilator SIM_BUILD=/tmp/aes_soc FW=aes
# the same firmware on the VexRiscv SoC
for l in 44 65 87; do make -C soc SIM=verilator SIM_BUILD=/tmp/mldsa_soc_mldsa CPU=vex FW=mldsa L=$l; done
for k in 2 3 4; do make -C soc SIM=verilator SIM_BUILD=/tmp/mlkem_soc CPU=vex FW=mlkem K=$k; done
make -C soc    SIM=verilator SIM_BUILD=/tmp/aes_soc CPU=vex FW=aes
make -C soc    SIM=verilator SIM_BUILD=/tmp/slh_soc CPU=vex FW=slhdsa
make -C board/fw all sim                 # board firmware builds (the board test itself: board/sim/run_board_sim.ps1)
