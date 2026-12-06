# ML-DSA building blocks on FPGA

Hardware building blocks for ML-DSA (FIPS 204, formerly CRYSTALS-Dilithium), the NIST post-quantum
signature standard, written in SystemVerilog and verified with cocotb against Python reference models.
Target board: Digilent Arty A7-35T (Xilinx Artix-7 XC7A35T).

Status: **ML-DSA-44 KeyGen, Sign and Verify run on the Arty A7-35T board.** Verify passes all 30 NIST
ACVP sigVer vectors (about 15 ms per valid signature at 100 MHz). A document signed on the board
(`board/host/demo/`) verifies in OpenSSL 3.5, and the board signature is byte for byte the deterministic
signature OpenSSL makes from the same key seed. In simulation, KeyGen and Sign match the NIST keyGen and
sigGen vectors byte for byte. The arithmetic, hashing and sampling cores, the RISC-V SoC that drives them
and the board SoC with DDR3 are verified against Python reference models and NIST vectors.

```
                 +-----------------------------------------------+
                 |  soc.sv                                       |
 firmware.hex -> |  PicoRV32 (RV32IM) --- bus ---+-- RAM 16/64 KB|
                 |                               +-- console     |
                 |                               +-- poly_arith  |  NTT / INTT / pointwise multiply
                 |                               +-- shake       |  SHAKE128/256, SHA3-256/512
                 |                               +-- rej_sampler |  SHAKE128 -> coefficients of A
                 +-----------------------------------------------+
```

The three accelerators sit behind one bus slave, `soc/mldsa_accel.sv`, at 0x0400_0000. The same module is
used in the simulation SoC above and in the board SoC (`board/`), which adds a UART boot loader and DDR3:

```
 PicoRV32 --+-- BRAM 64 KB (boot loader + application)
  RV32IM    +-- UART 115200 -------------------- laptop: host/run_board.ps1
            +-- mldsa_accel (poly, shake, rej_sampler)
            +-- ddr3_adapter + 4 KB cache --+
            +-- ddr3_dma (traffic test) ----+-- ddr3_arbiter -- MIG -- DDR3L 256 MB
```

## Blocks

| Block | File | What it does |
|---|---|---|
| Keccak round | `keccak/keccak_round.sv` | One combinational Keccak-f[1600] round (theta, rho, pi, chi, iota) |
| Keccak-f[1600] | `keccak/keccak_f1600.sv` | Full permutation, one round per clock, 24 cycles |
| SHAKE / SHA3 | `keccak/shake.sv` | SHAKE128 / SHAKE256 and SHA3-256 / SHA3-512 (for ML-KEM) sponge with 64-bit valid/ready input and output streams, lane-shifting rate |
| NTT | `ntt/ntt.sv` | Forward NTT, n = 256, q = 8380417, one Cooley-Tukey butterfly |
| Polynomial unit | `ntt/poly_arith.sv` | NTT, inverse NTT (Gentleman-Sande, scaled by 256^-1) and pointwise multiply sharing one multiplier |
| Sampler | `keccak/rej_sampler.sv` | RejNTTPoly (FIPS 204 Algorithm 30): cuts the SHAKE128 stream into 3-byte groups, keeps z < q and writes 256 coefficients straight into the polynomial unit memory |
| Accelerator slave | `soc/mldsa_accel.sv` | The three accelerators and their registers as one PicoRV32 bus slave; register map in the file header and in `soc/mldsa_regs.h` |
| SoC | `soc/soc.sv`, `soc/soc_ram.sv` | Simulation SoC: PicoRV32, RAM in block RAM, console, `mldsa_accel` |
| Board SoC | `board/rtl/` | Arty A7-35T: PicoRV32, 64 KB BRAM, UART boot loader, DDR3 through MIG with an arbiter and a CPU cache, `mldsa_accel` |
| Firmware | `soc/firmware/` | C code that drives the accelerators and checks the results itself |
| ML-DSA firmware | `soc/fw_mldsa/` | ML-DSA-44 KeyGen, Sign and Verify (FIPS 204 Algorithms 6, 7, 8) in C on the accelerators (`mldsa44.c`, shared by the simulation and the board) |
| Board firmware | `board/fw/` | Boot loader; application with three UART commands: KeyGen from a seed, sign a file, verify the NIST cases (files go to DDR3) |
| Python model | `verify/mldsa44.py` | ML-DSA-44 KeyGen, Sign and Verify written from FIPS 204, checked against NIST ACVP |

Modular reduction uses the shape of the modulus instead of a divider: q = 2^23 - 2^13 + 1, so
2^23 = 2^13 - 1 (mod q) and a product of up to 47 bits is reduced with shifts and additions in three passes.

## Verification

Every block is checked against an independent reference:

- `ntt/mldsa_ref.py`: FIPS 204 Algorithms 41 and 42 in Python. It checks itself first: a product computed
  through NTT, pointwise multiply and inverse NTT must equal the schoolbook product in Z_q[X]/(X^256 + 1),
  `intt(ntt(a)) == a`, and the RTL reduction steps must equal `a * b % q` on 200 000 pairs.
- Keccak round constants and rotation offsets in the Python model are derived from the FIPS 202 algorithms,
  not copied from the same tables as the RTL.
- SHAKE results are compared with Python `hashlib`.

| Test | Checks | Result |
|---|---|---|
| `keccak/test_keccak.py` | 21 permutations vs Python model; SHAKE128 (sponge in Python, permutation in RTL) vs hashlib | PASS |
| `keccak/test_shake.py` | SHAKE128, SHAKE256, SHA3-256 and SHA3-512 vs hashlib, 19 message lengths including 0 and every rate boundary (71-73, 135-137, 143-145, 167-169 bytes), random input gaps and output back-pressure, restart in the middle of squeezing, 40 hashes with random modes back to back | PASS |
| `ntt/test_ntt.py` | Forward NTT: zero, delta, all q-1, ramp and 10 random polynomials | PASS |
| `ntt/test_poly.py` | NTT, INTT, pointwise multiply separately; full product a*b vs schoolbook | PASS |
| `keccak/test_sampler.py` | 24 SHAKE128 seeds vs the Python ExpandA; 6 synthetic streams with about 40 % rejected groups (z = q, z = q - 1, bit 23 set), random input gaps | PASS |
| `soc/test_soc.py` | Firmware on PicoRV32: SHAKE128("abc"), SHAKE256 of 200 bytes, polynomial product; vectors generated by Python | PASS |
| `verify/acvp_check.py` | Python ML-DSA-44 model vs NIST ACVP: keyGen 25, sigGen 60 (deterministic and randomised), sigVer 30 | 0 failures |
| `verify/acvp_check_kem.py` | Python ML-KEM model (work in progress: ML-KEM is being added) vs NIST ACVP, all three parameter sets: keyGen, encapsulation, decapsulation of valid and modified ciphertexts, key checks; 240 cases | 0 failures |
| `verify/openssl_check_kem.py` | Python ML-KEM-768 model vs OpenSSL 3.5: same public key from a seed, shared secret in both directions, same implicit-rejection key for a modified ciphertext; 20 keys | 0 failures |
| `soc/test_mldsa.py` | ML-DSA firmware on PicoRV32: NIST keyGen tcId 1, 2 (pk and sk); sigGen tcId 2, 110, 182 (external with context, internal, hedged); sign + verify round trip; 7 sigVer cases (3 valid, 4 modified) | all match NIST |
| `board/sim/tb_board.v` | Whole board SoC in xsim with a behavioural MIG model: 2 NIST cases sent over the UART into DDR3, checksum read back, verified | PASS |
| Arty A7-35T board | All 30 ML-DSA-44 sigVer cases from NIST ACVP sent over the UART, log in `board/host/board_log.txt` | 30/30 as expected |
| Arty A7-35T board + OpenSSL 3.5.7 | KeyGen and Sign of `board/host/demo/document.txt` on the board; checked with the Python model and OpenSSL (`board/host/check_signature.sh`) | same key and signature as OpenSSL |

Cycle counts (not pipelined, 6 cycles per butterfly or element):

| Operation | Cycles |
|---|---|
| Keccak-f[1600] | 24 |
| NTT | 6 145 |
| Inverse NTT | 7 681 |
| Pointwise multiply | 1 537 |
| Polynomial product (NTT + PWM + INTT) | 15 363 |
| Same product run from firmware, including data transfer | 62 589 |

## ML-DSA-44 Verify on the SoC

`soc/fw_mldsa/mldsa44.c` implements FIPS 204 Algorithm 8 (and KeyGen and Sign, see below). All hashing runs in the SHAKE accelerator,
the rejection sampling of the matrix A runs in `rej_sampler`, and all NTT, inverse NTT and pointwise
products run in the polynomial unit. The CPU unpacks the key and signature, runs SampleInBall, UseHint,
w1 encoding and the additions. A is never stored: each polynomial A[i][j] is sampled into the polynomial
unit memory and multiplied right away, row by row.

Test vectors come from NIST ACVP (`verify/get_acvp.sh` downloads them). `soc/fw_mldsa/gen_vectors.py`
picks 7 sigVer, 2 keyGen and 3 sigGen cases, checks that the Python model gives the NIST result on each of them and writes
`vectors.h`; the generated file is committed, so the firmware builds without the download.

Cycles on the simulation SoC (PicoRV32 with the default multiplier and shifter, RAM with one wait state):

| | CPU sampling of A (first version) | `rej_sampler` |
|---|---|---|
| One verify, total | 3.07 M to 3.40 M | 1.67 M to 1.97 M |
| ExpandA, 16 polynomials | 1.34 M | 0.09 M |
| H(pk) and H(tr &#124;&#124; M'), depends on message length | 0.19 M to 0.52 M | same |
| A&middot;z products, including data transfer | 0.39 M | 0.27 M (A no longer copied) |
| Signature with a malformed hint (rejected while unpacking) | 8 K | 8 K |

`rej_sampler` alone needs 353 cycles per polynomial when SHAKE never stalls; the rest of the 5.6 K cycles
per polynomial in the SoC is the firmware absorbing the 34-byte seed and the permutations.
`make -C soc/fw_mldsa` with `-DHW_SAMPLER=0` builds the first version for comparison.

## KeyGen and Sign

`mldsa44.c` also has KeyGen (Algorithm 6) and Sign (Algorithm 7) on the same accelerators: SHAKE for all
hashing and for ExpandS / ExpandMask, `rej_sampler` for A, the polynomial unit for every NTT and product
(c&middot;s1, c&middot;s2 and c&middot;t0 stay in the accelerator between the product and the inverse NTT).
The CPU unpacks and packs keys and signatures, runs the bounded samplers, Decompose, MakeHint and the norm
checks of the rejection loop. The simulation test compares SHAKE256 of the generated pk, sk and signature
with the NIST values, so the full expected keys do not need to be in the firmware image.

| Simulation SoC | Cycles |
|---|---|
| KeyGen | 1.93 M |
| Sign, first attempt (tcId 110) | 3.34 M |
| each further attempt of the rejection loop | about 2 M |
| Sign, tcId 182 (13 attempts) | 26.1 M |

## Signing a file on the board

The board firmware takes three commands over the UART: `K` + 32-byte seed (KeyGen, the secret key stays
in the board BRAM, the board sends the public key), `S` + length + file (the file goes to DDR3, the board
signs it as pure ML-DSA with an empty context and sends the signature), and `T` for the NIST test below.

```
powershell -File host\sign.ps1 -File host\demo\document.txt   # program, KeyGen, sign
bash host/check_signature.sh host/demo/document.txt         # Python model and OpenSSL
powershell -File host\check_signature.ps1 -File host\demo\document.txt   # the same check without bash
```

```
KEYGEN cycles 1422100 (ExpandA 64528)
GOT 193 bytes, sum 0xb32712ba, DDR3 read back OK
SIGN attempts 9, cycles 13381905 (ExpandA 580752, H(tr||M') 25866)

OK    public key from the board = Python KeyGen(seed)
OK    Python Verify accepts the board signature
OK    board signature = Python deterministic Sign, byte for byte
OK    Python Verify rejects the document with one bit changed
--- OpenSSL 3.5.7
OK    openssl verifies the board signature with the board public key
OK    openssl key from the same seed has the same public key
OK    openssl deterministic signature = board signature, byte for byte
```

KeyGen takes 14 ms and this signature 134 ms (9 attempts). `board/host/demo/` has the document, its
signature and the public key, so anyone can check it:

```
openssl pkeyutl -verify -pubin -inkey pk.pem -rawin -in document.txt -sigfile document.txt.sig
```

This is a demo, not a security token: the key seed comes from the laptop, the key is in plain BRAM, and
there is no protection against side-channel or fault attacks.

## Running on the Arty A7-35T

`board/` holds a board SoC based on my earlier [arty35t-picorv32](https://github.com/putnik47/arty35t-picorv32)
project (CPU, BRAM, UART boot loader, DDR3 arbiter, cache and traffic DMA; the copied DDR3 files keep their
original comments in Russian), without its Ethernet MAC and with `mldsa_accel` added. The core
(`board_core.v`) is separate from the clocking and the MIG IP (`board_top.v`), so the same core runs in
xsim with a behavioural MIG model.

The 30 NIST cases (240 KB) do not fit in the BRAM, so they go to DDR3:

1. `host/make_cases.py` builds the case file from the ACVP JSON (M' for the external interface is built
   here) and checks every case with the Python model first.
2. `host/run_board.ps1` programs the FPGA, sends the application to the boot loader, then the case file.
3. The firmware stores the file in DDR3, reads it back for a checksum, copies each case to BRAM and
   verifies it, one line per case on the UART.

```
GOT 239724 bytes, sum 0xacc0cc45, DDR3 read back OK
tcId 1: rejected (expected), cycles 1851481 (ExpandA 65200, H(pk)+H(tr||M') 720859, A*z 210256)
...
tcId 116: accepted (expected), cycles 1378077 (ExpandA 65200, H(pk)+H(tr||M') 247193, A*z 210256)
valid signatures: average 1479703 cycles = 14797 us at 100 MHz
RESULT: PASS 30/30
```

Full log: `board/host/board_log.txt`. The board CPU has the fast multiplier, the barrel shifter and
zero-wait BRAM, so it is faster than the simulation SoC: 1.25 M to 1.92 M cycles per verify, 14.8 ms on
average for a valid signature. tcId 11 takes 1 306 585 cycles in the xsim run of `board_core` and on the
board, the same number to the cycle. The case file goes over the UART in 20 s.

The time now goes to hashing the public key and the message (the CPU pushes them into SHAKE byte by byte,
0.12 M to 0.79 M cycles) and to copying polynomials (0.21 M). A DMA that feeds SHAKE and the polynomial unit
from memory is the next step.

## Implementation results

Vivado 2024.2, out-of-context place and route, XC7A35T speed grade -1L, 100 MHz clock:

| Design | LUT | FF | BRAM | DSP | Worst slack |
|---|---|---|---|---|---|
| Keccak-f[1600] | 2 809 | 1 607 | 0 | 0 | 2.03 ns |
| SHAKE128/256, SHA3-256/512 | 3 331 | 1 619 | 0 | 0 | 1.97 ns |
| NTT | 289 | 114 | 1.5 | 2 | 2.25 ns |
| Polynomial unit (NTT, INTT, PWM) | 553 | 149 | 2 | 2 | 0.79 ns |
| rej_sampler (inside the SoC) | 124 | 90 | 0 | 0 | |
| Whole SoC, 16 KB RAM | 5 552 (27 %) | 3 059 | 6 | 2 | 1.62 ns |
| Whole SoC, 64 KB RAM (Verify) | 5 543 (27 %) | 3 054 | 18 (36 %) | 2 | 1.65 ns |

Arty A7-35T board SoC, full implementation with the MIG IP and the board constraints
(`board/build_bitstream.tcl`, 0 critical warnings):

| Design | LUT | FF | BRAM | DSP | Worst slack |
|---|---|---|---|---|---|
| Whole board | 11 579 (56 %) | 8 066 | 20.5 (41 %) | 6 | 1.19 ns |
| of which ML-DSA accelerators | 4 426 | 1 970 | 1 | 2 | |
| of which MIG DDR3 controller | 4 315 | 3 550 | 0 | 0 | |

### Optimisation pass

The first versions worked but the reports showed three problems. Fixing them halved the SoC, with the
same cycle counts and all tests still passing:

| Problem in the first version | Change | Result |
|---|---|---|
| SHAKE wrote and read the state with variable indexes (`st[64*widx]`, `st[8*pad_byte]`), which became wide multiplexers and held the critical path | Lane shifting: input is always XORed into lane 0 and output is always read from lane 0; the rate lanes rotate by one per word and are back in order after a full block; padding is added word by word | 6 308 &rarr; 3 166 LUT, slack 0.35 &rarr; 2.77 ns |
| The SoC RAM used a byte-enable write inside the bus `case` statement, so Vivado built about 2 000 LUTs of distributed RAM | Separate `soc_ram` module in the block RAM template style; the bus takes the read data from it one cycle later, as before | RAM in 4 RAMB36 tiles |
| Polynomial unit: RAM output &rarr; `sub_mod` (compare, subtract, mux) &rarr; DSP input was the critical path | The INTT operand is `a + q - b` (range 1 to 2q - 1) without the compare; the reduction after the multiplier was widened from 46 to 47 bits and removes the extra q. The Python reference checks the wider range on 200 000 extra pairs | Slack 0.10 &rarr; 0.79 ns, no extra cycle |
| Whole SoC | | 10 851 &rarr; 5 346 LUT (52 % &rarr; 26 %), slack 0.31 &rarr; 1.75 ns |

Still open:

- **Data transfer dominates** the firmware-driven product (62 589 cycles vs 15 363 in the accelerator):
  the CPU copies 1 280 coefficients one word at a time. A DMA or keeping vectors in accelerator memory is
  the next step for speed (the sampler already removed the copy of A).
- **NTT throughput**: one butterfly every 6 cycles. A pipelined butterfly with banked coefficient memory
  would reach one butterfly per cycle (about 1 030 cycles per NTT).

## Roadmap

1. ~~ML-DSA-44 Verify on the SoC, checked against NIST test vectors.~~ Done.
2. ~~Hardware sampler for A.~~ Done.
3. ~~Run on the Arty A7-35T with UART and DDR3.~~ Done, 30/30 NIST cases.
4. ~~Sign and KeyGen on the board, signatures checked with OpenSSL 3.5.~~ Done.
5. DMA from memory into SHAKE and the polynomial unit.
6. Key seed from an on-chip entropy source instead of the laptop.

## Running

Requirements: Verilator 5.036 or newer, Python 3 with cocotb 2.x, `riscv64-unknown-elf-gcc`
(Ubuntu: `apt install gcc-riscv64-unknown-elf`).

```
./run_all.sh                 # all tests
verify/get_acvp.sh && python3 verify/acvp_check.py   # Python model vs NIST ACVP (downloads 14 MB)
make -C soc/fw_mldsa && make -C soc FW=mldsa         # KeyGen, Sign, Verify firmware on the SoC
make -C keccak TOP=rej_sampler                       # sampler tests
make -C keccak TOP=shake                             # one test group
vivado -mode batch -source synth_shake.tcl           # from keccak/, out-of-context P&R
```

Board (from `board/`; Vivado 2024.2 on Windows, firmware built with the same RISC-V gcc):

```
make -C fw all sim                                   # boot loader, application, simulation image
powershell -File sim\run_board_sim.ps1               # whole board SoC in xsim, 2 NIST cases
vivado -mode batch -source create_project.tcl        # project and MIG IP
vivado -mode batch -source build_bitstream.tcl       # bitstream, reports in reports/
python3 host/make_cases.py                           # host/cases.bin, 30 NIST cases (needs verify/get_acvp.sh)
powershell -File host\run_board.ps1 -Port COM4       # program, upload, run the NIST cases
powershell -File host\sign.ps1 -File <file>          # KeyGen and sign a file on the board
bash host/check_signature.sh <file>                  # check with the Python model and OpenSSL 3.5
powershell -File host\check_signature.ps1 -File <file>   # the same check from PowerShell
```

The Arty's FTDI chip shows two COM ports: the lower one (channel A) is JTAG, the higher one (channel B)
is the UART. Use the higher one (`-Port`, default COM4); with the JTAG channel open, Vivado cannot
program the board.

## License

MIT for my code. PicoRV32 in `soc/third_party/picorv32` is by YosysHQ under the ISC license.
