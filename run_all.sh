#!/bin/bash
# Run every simulation test except the board one (board/sim, xsim): Keccak, SHAKE/SHA3, sampler, NTT, polynomial unit,
# the ML-KEM polynomial unit and SampleNTT sampler,
# the PicoRV32 SoC and ML-DSA-44 KeyGen, Sign and Verify on it.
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
make -C soc/firmware
make -C soc    SIM=verilator SIM_BUILD=/tmp/mldsa_soc
make -C soc/fw_mldsa firmware.hex
make -C soc    SIM=verilator SIM_BUILD=/tmp/mldsa_soc_mldsa FW=mldsa
make -C board/fw all sim                 # board firmware builds (the board test itself: board/sim/run_board_sim.ps1)
