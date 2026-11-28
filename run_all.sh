#!/bin/bash
# Run every test: Keccak permutation, SHAKE sponge, NTT, polynomial unit, the PicoRV32 SoC and ML-DSA-44 Verify on it.
# Needs: Verilator >= 5.036, Python 3 with cocotb >= 2.0, riscv64-unknown-elf-gcc.
# Optional: VENV=/path/to/venv ./run_all.sh
set -e
cd "$(dirname "$0")"
if [ -n "${VENV:-}" ]; then source "$VENV/bin/activate"; fi

make -C keccak SIM=verilator SIM_BUILD=/tmp/mldsa_keccak TOP=keccak_f1600
make -C keccak SIM=verilator SIM_BUILD=/tmp/mldsa_shake  TOP=shake
python3 ntt/mldsa_ref.py
make -C ntt    SIM=verilator SIM_BUILD=/tmp/mldsa_ntt    TOP=ntt
make -C ntt    SIM=verilator SIM_BUILD=/tmp/mldsa_poly   TOP=poly
make -C soc/firmware
make -C soc    SIM=verilator SIM_BUILD=/tmp/mldsa_soc
make -C soc/fw_verify firmware.hex
make -C soc    SIM=verilator SIM_BUILD=/tmp/mldsa_soc_verify FW=verify
