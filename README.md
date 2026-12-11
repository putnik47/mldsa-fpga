# ML-DSA and ML-KEM on FPGA

Hardware accelerators for the two NIST post-quantum standards, ML-DSA (FIPS 204, signatures, formerly
CRYSTALS-Dilithium) and ML-KEM (FIPS 203, key encapsulation, formerly CRYSTALS-Kyber), written in
SystemVerilog, verified with cocotb against Python reference models and NIST ACVP vectors, and running on a
Digilent Arty A7-35T (Xilinx Artix-7 XC7A35T) with a RISC-V CPU. SLH-DSA (FIPS 205, hash-based signatures,
formerly SPHINCS+) Verify runs on the same SHAKE core, in a hybrid secure boot with ML-DSA-87.

Status:

- **ML-KEM-768 KeyGen, Encaps and Decaps run on the board and interoperate with OpenSSL 3.5** in both
  directions, including implicit rejection of a modified ciphertext: 0.68 ms, 1.24 ms and 2.11 ms at 100 MHz.
  The same hardware runs ML-KEM-512 and ML-KEM-1024 (a firmware build option); in simulation all three
  parameter sets match the NIST keyGen and encapDecap vectors byte for byte.
- **ML-DSA-44, ML-DSA-65 and ML-DSA-87 KeyGen, Sign and Verify run on the board** (the parameter set is a
  firmware build option, the hardware is the same). Verify passes all 30 NIST ACVP sigVer vectors of each
  parameter set (1.7, 2.6 and 3.7 ms per valid signature on average). A document signed on the board
  (`board/host/demo/`) verifies in OpenSSL 3.5, and the board signature is byte for byte the deterministic
  signature OpenSSL makes from the same key seed, for all three parameter sets.
- **Hybrid secure boot, ML-DSA-87 and SLH-DSA-SHAKE-256s**: the boot ROM in the bitstream starts an
  application only if both signatures are valid (lattice-based and hash-based: a forger has to break
  both), made with the keys whose public halves are in the ROM (signed with OpenSSL 3.5), and if it is not
  older than the minimum version; the hardware write-protects the ROM. On the board it refuses a flipped
  bit, a changed header, another key for either scheme, a rollback and a bad header, and starts the signed
  image after 5.5 ms (ML-DSA-87) and 65 ms (SLH-DSA) of checks. The SLH-DSA model passes all 316 NIST ACVP
  cases of the six SHAKE parameter sets.
- **On-chip entropy source** with the SP 800-90B health tests in hardware and SHA3-256 conditioning: the
  board makes ML-KEM and ML-DSA key pairs from seeds that never leave the chip, and signs with hedged
  ML-DSA (fresh randomness per signature, the FIPS 204 default). Assessed with the NIST SP 800-90B tool
  on 1 000 000 raw samples from the board: 0.75 to 0.79 bits of min-entropy per sample (four collections).
  The rings have a fixed placement and routing, the same in every build (placed freely they assessed
  between 0.52 and 0.85). The first design failed on the board, and its health tests caught it
  ([trng/README.md](trng/README.md)).
- **AES-256 core and GHASH**: AES-256-GCM and a CTR_DRBG (SP 800-90A) seeded by the entropy source, from
  which the board takes every secret. Checked against 15 750 NIST CAVP AES-256-GCM cases and the NIST ACVP
  AES and ctrDRBG cases. On the board: a **secure channel** with OpenSSL, ML-KEM-768 for the key and
  AES-256-GCM for the data, in both directions.
- **Pipelined polynomial units**: one NTT butterfly per cycle in both ML-DSA and ML-KEM (about 1 100
  cycles per NTT instead of 6 100), which made ML-DSA Verify and Sign about 25 % and ML-KEM 30 to 40 %
  faster for 141 more LUTs.
- The CPU is VexRiscv (5-stage pipeline, caches). The first version used PicoRV32, which is kept in the
  simulation SoC for comparison: VexRiscv needs about 3x fewer cycles for the same firmware.

```
                 +--------------------------------------------------+
                 |  soc.sv (PicoRV32) or soc_vex.sv (VexRiscv)      |
 firmware.hex -> |  RV32IM CPU --- bus ---+-- RAM                   |
                 |                        +-- console               |
                 |                        +-- mldsa_accel.sv:       |
                 |                             shake        SHAKE128/256, SHA3-256/512 (both standards)
                 |                             poly_arith   ML-DSA: NTT / INTT / pointwise, q = 8380417
                 |                             rej_sampler  ML-DSA: SHAKE128 -> coefficients of A
                 |                             kem_poly     ML-KEM: NTT / INTT / BaseCaseMultiply, q = 3329
                 |                             kem_sampler  ML-KEM: SHAKE128 -> coefficients of A
                 |                             kem_cbd      ML-KEM: SHAKE256 -> noise polynomials (CBD)
                 |                             accel_dma    RAM -> SHAKE, RAM <-> kem_poly, RAM += kem_poly
                 +--------------------------------------------------+
```

All accelerators sit behind one bus slave, `soc/mldsa_accel.sv`, and share the SHAKE core. The same
module is used in the simulation SoCs and in the board SoC (`board/`), which adds a secure boot ROM, a UART and DDR3.
Its DMA engine is a second master on the RAM data port:

```
 VexRiscv --+-- BRAM 128 KB (secure boot ROM 24 KB, write-protected + application)
  RV32IM    +-- UART 115200 ------------------------- laptop: host/*.ps1, OpenSSL 3.5
  I$ / D$   +-- mldsa_accel (shake, poly_arith, rej_sampler, kem_poly, kem_sampler, kem_cbd, accel_dma)
            +-- ddr3_wb_bridge -- ddr3_arbiter -- MIG -- DDR3L 256 MB
```

## Blocks

| Block | File | What it does |
|---|---|---|
| Keccak round | `keccak/keccak_round.sv` | One combinational Keccak-f[1600] round (theta, rho, pi, chi, iota) |
| Keccak-f[1600] | `keccak/keccak_f1600.sv` | Full permutation, one round per clock, 24 cycles |
| SHAKE / SHA3 | `keccak/shake.sv` | SHAKE128 / SHAKE256 (both standards) and SHA3-256 / SHA3-512 (ML-KEM H and G) sponge with 64-bit valid/ready input and output streams, lane-shifting rate |
| NTT | `ntt/ntt.sv` | ML-DSA forward NTT, n = 256, q = 8380417, one Cooley-Tukey butterfly every 6 cycles: the first stand-alone version, not in the SoC |
| ML-DSA polynomial unit | `ntt/poly_arith.sv` | NTT, inverse NTT (Gentleman-Sande, scaled by 256^-1), pointwise multiply and multiply-accumulate into an accumulator RAM, sharing one pipelined multiplier: one butterfly or element per cycle, layers alternating between RAM A and a scratch RAM |
| ML-DSA sampler | `keccak/rej_sampler.sv` | RejNTTPoly (FIPS 204 Algorithm 30): cuts the SHAKE128 stream into 3-byte groups, keeps z < q and writes 256 coefficients straight into the polynomial unit memory |
| ML-KEM polynomial unit | `kem/kem_poly.sv` | NTT (7 layers), inverse NTT (scaled by 128^-1 = 3303) and BaseCaseMultiply (FIPS 203 Algorithms 9 to 12), q = 3329, one pipelined multiplier (one butterfly or product per cycle), Barrett reduction |
| ML-KEM sampler | `kem/kem_sampler.sv` | SampleNTT (FIPS 203 Algorithm 7): the SHAKE128 stream as 12-bit candidates, keeps d < q, writes 256 coefficients into `kem_poly` memory |
| ML-KEM CBD sampler | `kem/kem_cbd.sv` | SamplePolyCBD (FIPS 203 Algorithm 8) for eta = 2 and 3: the SHAKE256 stream PRF(s, b) as 2-eta-bit groups, one coefficient per cycle into `kem_poly` RAM A |
| Entropy source | `trng/trng_src.sv`, `trng/trng_health.sv`, `trng/trng.sv` | 8 ring oscillators of 3 to 17 stages XOR-ed and sampled at 6.25 MHz; SP 800-90B repetition count and adaptive proportion tests on every sample; 32 raw samples per word for the CPU, which conditions them with SHA3-256 ([trng/README.md](trng/README.md)) |
| AES-256 | `aes/aes_core.sv`, `aes/aes_sbox.sv` | AES-256 encryption (FIPS 197), one round per cycle, round keys made on the fly: 15 cycles per block. Encryption only: GCM and CTR_DRBG never use the inverse cipher |
| GHASH | `aes/ghash.sv` | Y = (Y xor X) * H in GF(2^128) for AES-GCM, 8 bits of the multiplier per cycle: 17 cycles per block, overlapped with the AES of the next block |
| DMA engine | `soc/accel_dma.sv` | Master on the RAM data port, used when the CPU leaves it free: memory into the SHAKE input; a polynomial into RAM A or B of `kem_poly` (two coefficients per word) or `poly_arith` (one per word) and back; memory += RAM A mod q to accumulate products |
| Accelerator slave | `soc/mldsa_accel.sv` | All accelerators and their registers as one bus slave; register map in the file header and in `soc/mldsa_regs.h` |
| SoC | `soc/soc.sv`, `soc/soc_vex.sv` | Simulation SoCs: PicoRV32 or VexRiscv, RAM in block RAM, console, `mldsa_accel` |
| Board SoC | `board/rtl/` | Arty A7-35T: VexRiscv, 128 KB BRAM with a write-protected boot ROM, UART, DDR3 through MIG with an arbiter, `mldsa_accel` |
| ML-DSA firmware | `soc/fw_mldsa/` | ML-DSA KeyGen, Sign and Verify (FIPS 204 Algorithms 6, 7, 8) in C on the accelerators (`mldsa.c`, shared by the simulation and the board); parameter set (44, 65, 87) chosen at build time |
| SLH-DSA firmware | `soc/fw_slhdsa/` | SLH-DSA Verify (FIPS 205 Algorithm 20 and below) in C on the SHAKE accelerator (`slhdsa.c`, shared by the simulation and the boot ROM); SHAKE parameter set chosen at build time |
| ML-KEM firmware | `soc/fw_mlkem/` | ML-KEM KeyGen, Encaps and Decaps (FIPS 203 Algorithms 16, 17, 18) and the key checks in C on the accelerators (`mlkem.c`, shared by the simulation and the board); parameter set chosen at build time |
| Board firmware | `board/fw/` | Secure boot ROM (ML-DSA-87 and SLH-DSA-SHAKE-256s signature check of the application); ML-DSA application (KeyGen, sign a file, verify the NIST cases from DDR3); ML-KEM application (KeyGen, Encaps, Decaps over the UART) |
| Self-test firmware | `soc/firmware/` | C code that drives the accelerators and checks the results itself |
| Python models | `verify/mldsa.py`, `verify/slhdsa.py`, `verify/mlkem.py` | ML-DSA and ML-KEM (all three parameter sets each), SLH-DSA (the six SHAKE sets) written from FIPS 204 / 203, checked against NIST ACVP and OpenSSL |

Modular reduction: for ML-DSA, q = 2^23 - 2^13 + 1, so 2^23 = 2^13 - 1 (mod q) and a product of up to
47 bits is reduced with shifts and additions in three passes. For ML-KEM, q = 3329 has no such shape, so
`kem_poly` uses Barrett reduction with m = floor(2^25 / q) = 10079 and one conditional subtraction;
`kem/kem_ref.py` checks it for every input below 2^25.

## Verification

Every block is checked against an independent reference:

- `ntt/mldsa_ref.py`: FIPS 204 Algorithms 41 and 42 in Python. It checks itself first: a product computed
  through NTT, pointwise multiply and inverse NTT must equal the schoolbook product in Z_q[X]/(X^256 + 1),
  `intt(ntt(a)) == a`, and the RTL reduction steps must equal `a * b % q` on 200 000 pairs.
- `verify/mlkem.py`: FIPS 203 in Python, self-checked the same way (NTT product = schoolbook, compression
  error bounds), then against NIST ACVP and against OpenSSL 3.5 as an independent implementation.
- Keccak round constants and rotation offsets in the Python model are derived from the FIPS 202 algorithms,
  not copied from the same tables as the RTL. SHAKE and SHA3 results are compared with Python `hashlib`.
- The ML-KEM tests were checked by injecting bugs into the model, the RTL and the firmware (for example
  arithmetic and sampler errors in the RTL, swapped matrix indexes, an inverted implicit-rejection mask):
  every injected bug made a test fail.

| Test | Checks | Result |
|---|---|---|
| `keccak/test_keccak.py` | 21 permutations vs Python model; SHAKE128 (sponge in Python, permutation in RTL) vs hashlib | PASS |
| `keccak/test_shake.py` | SHAKE128, SHAKE256, SHA3-256 and SHA3-512 vs hashlib, 19 message lengths including 0 and every rate boundary (71-73, 135-137, 143-145, 167-169 bytes), random input gaps and output back-pressure, restart in the middle of squeezing, 40 hashes with random modes back to back | PASS |
| `ntt/test_ntt.py` | ML-DSA forward NTT: zero, delta, all q-1, ramp and 10 random polynomials | PASS |
| `ntt/test_poly.py` | ML-DSA NTT, INTT, pointwise multiply separately; full product a*b vs schoolbook | PASS |
| `keccak/test_sampler.py` | 24 SHAKE128 seeds vs the Python ExpandA; 6 synthetic streams with about 40 % rejected groups (z = q, z = q - 1, bit 23 set), random input gaps | PASS |
| `kem/test_kem_poly.py` | ML-KEM NTT, INTT, BaseCaseMultiply vs the model; full product vs schoolbook; ML-KEM-768 K-PKE.KeyGen with every NTT and product in hardware gives the model's encapsulation key | PASS |
| `kem/test_kem_sampler.py` | SampleNTT on SHAKE128(rho &#124;&#124; j &#124;&#124; i) for random rho vs the model; synthetic streams with about 40 % rejects; the 256th coefficient as the first half of a group; restart in the middle of a polynomial | PASS |
| `trng/test_trng_health.py` | SP 800-90B health tests exactly at their cutoffs: 40 equal samples in a row pass, 41 fail; 792 of 1024 pass, 793 fail; 200 000 random samples raise no alarm; clear restarts both tests | PASS |
| `soc/test_soc.py` | Self-test firmware on PicoRV32: SHAKE128("abc"), SHAKE256 of 200 bytes, polynomial product; vectors generated by Python | PASS |
| `verify/acvp_check.py` | Python ML-DSA model vs NIST ACVP, per parameter set (44, 65, 87): keyGen 25, sigGen 60 (deterministic and randomised), sigVer 30; 345 cases | 0 failures |
| `verify/acvp_check_slh.py` | Python SLH-DSA model vs NIST ACVP, the six SHAKE parameter sets: keyGen 60, sigVer 168 (external and internal interface), sigGen 88 (deterministic and randomised; the "f" sets and SHAKE-256s) | 0 failures |
| `soc/test_slhdsa.py` | SLH-DSA-SHAKE-256s Verify firmware on PicoRV32 and on VexRiscv: 6 NIST sigVer cases (2 valid, modified message, R, SIG_FORS, SIG_HT) | all match NIST |
| `verify/acvp_check_kem.py` | Python ML-KEM model vs NIST ACVP, all three parameter sets: keyGen, encapsulation, decapsulation of valid and modified ciphertexts, key checks; 240 cases | 0 failures |
| `verify/openssl_check_kem.py` | Python ML-KEM-768 model vs OpenSSL 3.5: same public key from a seed, shared secret in both directions, same implicit-rejection key for a modified ciphertext; 20 keys | 0 failures |
| `soc/test_mldsa.py` | ML-DSA firmware on PicoRV32 and on VexRiscv, ML-DSA-44, 65 and 87: per parameter set 2 NIST keyGen (pk and sk); 3 sigGen (external with context, internal, hedged); sign + verify round trip; 6 or 7 sigVer cases (valid, and modified message, hint, z, commitment) | all match NIST |
| `soc/test_mlkem.py` | ML-KEM firmware on PicoRV32 and on VexRiscv, ML-KEM-512, 768 and 1024: per parameter set 2 NIST keyGen (ek and dk), 2 encapsulation (key and ciphertext), 4 decapsulation (2 valid, 2 modified ciphertexts), 4 key checks, and a round trip where a changed ciphertext must give J(z &#124;&#124; c) | all match NIST |
| `board/sim/tb_board.v` | Whole board SoC (VexRiscv, DDR3 bridge and arbiter) in xsim with a behavioural MIG model: 2 NIST cases sent over the UART into DDR3, checksum read back, verified | PASS |
| `aes/test_aes_core.py` | AES-256: FIPS 197 example, all 415 NIST ACVP AES-256 ECB encryption cases (GFSBox, KeySBox, VarTxt, VarKey, MMT), 200 random blocks vs the model | PASS |
| `aes/test_ghash.py` | 100 chains of GHASH steps with random and edge operands vs the model; GHASH of the GCM specification test case 2 | PASS |
| `verify/acvp_check_aes.py` | Python AES / GCM / CTR_DRBG model vs NIST: ACVP AES-ECB (1069), ACVP AES-GCM (60, AES-128), CAVP AES-256-GCM encrypt and decrypt (15 750, IVs of 8 to 1024 bits, truncated tags, forgeries), ACVP ctrDRBG AES-256 with and without the derivation function (60) | 0 failures |
| `soc/test_aes.py` | AES firmware on PicoRV32 and on VexRiscv: 105 CAVP AES-256-GCM encryptions, 70 decryptions (41 forged tags rejected), 30 ACVP CTR_DRBG cases (no df, prediction resistance and reseed), word path = byte path, in-place decryption | all match NIST |
| Arty A7-35T board | All 30 sigVer cases from NIST ACVP of each parameter set sent over the UART, logs in `board/host/board_log.txt`, `board_log_65.txt`, `board_log_87.txt` | 30/30 as expected, each |
| Arty A7-35T board + OpenSSL 3.5.7 | ML-DSA-44, 65 and 87: KeyGen and Sign of `board/host/demo/document.txt` on the board, checked with the Python model and OpenSSL (`board/host/check_signature.ps1 -Level`) | same key and signature as OpenSSL |
| Arty A7-35T board + OpenSSL 3.5.7 | ML-KEM-768 (`board/host/kem_demo.ps1`), 3 keys: same key from the same seed, OpenSSL encap / board decap, board encap / OpenSSL decap, modified ciphertext; log in `board/host/kem_board_log.txt` | 12/12 checks |
| Arty A7-35T board + OpenSSL 3.5.7 | Secure channel (`board/host/channel_demo.ps1`): ML-KEM-768 key agreement, AES-256-GCM messages both ways, a flipped bit and a wrong direction label rejected | 7/7 checks |
| Arty A7-35T board + OpenSSL 3.5.7 | Hybrid secure boot (`board/host/secure_boot_demo.ps1`): 6 bad images refused (flipped bit, changed header, another ML-DSA-87 key, another SLH-DSA key, rollback, bad header), the signed one started, the ROM unchanged after the application writes into it; log in `board/host/secure_boot_log.txt` | 8/8 checks |
| Arty A7-35T board | Entropy source (`board/host/trng_board.ps1`): 1 000 000 raw samples without a health-test failure, keys from the DRBG work with OpenSSL; 58 collections in a row on a board that had been running for tens of minutes, at room temperature | PASS |

Accelerator cycle counts, from start to done (the unit tests check them exactly):

| Operation | Cycles | First version (not pipelined) |
|---|---|---|
| Keccak-f[1600] | 24 | |
| ML-DSA NTT / inverse NTT / pointwise multiply | 1 065 / 1 326 / 262 | 6 145 / 7 681 / 1 537 |
| ML-DSA polynomial product (NTT + PWM + INTT) | 2 653 | 15 363 |
| ML-DSA multiply-accumulate (MAC: sum += A * B in the accumulator RAM) | 262 | |
| Same product run from PicoRV32 firmware, including data transfer | 44 823 | 62 589 |
| ML-KEM NTT / inverse NTT | 1 201 / 1 201 | 6 273 / 8 065 |
| ML-KEM BaseCaseMultiply | 671 | 2 177 |
| ML-KEM SampleNTT, one polynomial, when SHAKE never stalls | 366 | |

## ML-KEM

`soc/fw_mlkem/mlkem.c` implements FIPS 203 KeyGen_internal, Encaps_internal and Decaps_internal and the
input checks of sections 7.2 and 7.3. The hardware is the same for ML-KEM-512, 768 and 1024: the parameter
sets differ only in how often the firmware calls each block, so `MLKEM_K = 2, 3 or 4` is a build option.

- **In hardware:** every hash (G = SHA3-512, H = SHA3-256, J and PRF = SHAKE256, XOF = SHAKE128),
  SampleNTT, the CBD sampling of every secret and noise polynomial, and every NTT, inverse NTT and
  BaseCaseMultiply.
- **By DMA** (`soc/accel_dma.sv`): long inputs into SHAKE (H(ek), J(z || c)), every polynomial into and
  out of `kem_poly`, and the accumulation of the products and of the noise e1, e2 (memory += RAM A mod q).
- **On the CPU:** Compress / Decompress, ByteEncode / ByteDecode and the message term.
- **Matrix A is never stored.** Products run column by column: the vector polynomial of column j is loaded
  into `kem_poly` RAM B once, then each entry A[i][j] is sampled by `kem_sampler` straight into RAM A,
  multiplied there and added to the accumulator in memory by the DMA.
- **Implicit rejection without a branch:** Decaps compares the re-encrypted ciphertext with the received
  one by OR-ing all byte differences, turns the result into an all-ones or all-zeros mask and selects
  between K' and J(z || c) with it.

Cycles of the same firmware on the two simulation SoCs (128 KB RAM) and time on the board:

| | PicoRV32 | VexRiscv | VexRiscv on the board |
|---|---|---|---|
| ML-KEM-512 KeyGen / Encaps / Decaps | 0.11 M / 0.28 M / 0.53 M | 0.04 M / 0.08 M / 0.15 M | |
| ML-KEM-768 KeyGen / Encaps / Decaps | 0.17 M / 0.40 M / 0.73 M | 0.07 M / 0.12 M / 0.21 M | 0.68 ms / 1.24 ms / 2.11 ms |
| ML-KEM-1024 KeyGen / Encaps / Decaps | 0.25 M / 0.52 M / 0.94 M | 0.10 M / 0.17 M / 0.28 M | |

### Where the time went, and the DMA

A micro-benchmark of each firmware step on VexRiscv showed that the accelerators were mostly waiting: an
NTT takes 6.3 K cycles and a BaseCaseMultiply 2.2 K, but writing a polynomial through the register window
took 1.9 K, reading it back 2.6 K, and reading a product and adding it to the accumulator 6.3 K. Hashing the
1184-byte ek took 35 K cycles because the CPU pushed it into SHAKE one byte at a time. Three steps, each
checked against all NIST vectors on both CPUs:

| ML-KEM-768 on VexRiscv, cycles | KeyGen | Encaps | Decaps |
|---|---|---|---|
| First version | 310 K | 450 K | 610 K |
| Firmware: Compress as a multiply-high instead of a division (the constant is checked for every input), bit-sliced CBD, word-wise SHAKE input and output, 12-bit encode / decode in 3-byte groups | 210 K | 318 K | 456 K |
| DMA (`accel_dma.sv`, about 300 to 380 LUTs) | 138 K | 221 K | 341 K |
| CBD sampler in hardware (`kem_cbd.sv`, 250 LUTs): 273 or 281 cycles per polynomial instead of about 3 K on the CPU after the firmware step, and no copy into `kem_poly` | 110 K | 182 K | 303 K |
| Pipelined polynomial unit (one butterfly or product per cycle, see below) | **71 K** | **123 K** | **211 K** |

The DMA shares the RAM data port with the CPU and only uses cycles the CPU leaves free, so the CPU never
waits for it; the firmware starts a transfer and polls a status bit. VexRiscv has a write-through data cache,
so the DMA always reads current data; after the DMA has written memory the CPU reads, the firmware
invalidates the data cache.

Encaps now spends about 32 K cycles in the polynomial unit (183 K in the first version, 93 K before the
pipelining), about 18 K in the samplers with their hashing, and the rest, about 73 K, is CPU work
(unpacking ek, compression, encoding, G and H).

### On the board, against OpenSSL

`board/fw/kem_main.c` takes three UART commands: `G` + d || z (KeyGen, dk stays in the board BRAM),
`E` + ek + m (Encaps after the modulus check of ek) and `D` + c (Decaps). `board/host/kem_demo.ps1`
runs rounds with a fresh random seed. OpenSSL makes its key pair from the same seed
(`genpkey -pkeyopt hexseed:...`), so both sides hold the same key and every result can be compared:

```
powershell -File host\kem_demo.ps1 -Rounds 3
```

```
ML-KEM-768 on Arty A7-35T, VexRiscv + SHAKE / NTT / sampler accelerators
=== round 1 ===
OK    board KeyGen(seed) ek = OpenSSL ek from the same seed
OK    OpenSSL encap -> board decap: same shared secret
OK    one bit of byte 697 of c flipped: board key = OpenSSL key = J(z || c'), not the real secret
OK    board encap -> OpenSSL decap: same shared secret
...
=== board timing, CPU at 100 MHz (average of 3) ===
KEYGEN     68,486 cycles = 0.68 ms
ENCAPS    123,717 cycles = 1.24 ms
DECAPS    211,086 cycles = 2.11 ms
RESULT: PASS (12 checks)
```

The board cycle counts are within 0.3 % of the simulation SoC. The implicit-rejection key is also checked
against SHAKE256(z || c') computed by OpenSSL.

With `g` instead of `G` the board takes d || z from its CTR_DRBG, seeded by its own entropy source (`trng/`), so the seed never
leaves the chip and OpenSSL cannot rebuild the key; `board/host/trng_board.ps1` checks such keys by
encapsulating to them with OpenSSL, and also collects the raw samples for the entropy assessment:

```
OK    health tests during the collection (STAT 0x00); ones 0.5203 of the samples; saved to trng\data\raw_board.bin
OK    key 1 from the DRBG (seed 39580 cycles): OpenSSL encap -> board decap, same secret
OK    key 2 from the DRBG (seed 2396 cycles): OpenSSL encap -> board decap, same secret
OK    the two keys differ
RESULT: PASS
```

## Pipelined polynomial units

The first polynomial units ran one butterfly at a time: read two coefficients, multiply, reduce, write two,
6 cycles per butterfly for ML-DSA and 7 for ML-KEM. Both now start a butterfly every cycle:

```
cycle  t      t+1           t+2        t+3       t+4         t+5            (ML-KEM: one more reduction stage)
       address  RAM / zeta  operands   multiply  reduce 1    reduce 2, write a + t, a - t
```

A butterfly needs four memory accesses per cycle (two reads, two writes), and a block RAM has two ports.
The layers therefore go back and forth between RAM A and a scratch RAM C: even layers read A and write C,
odd layers read C and write A. Each RAM uses both ports for reads or both for writes, never mixed. Between
layers the pipeline drains (5 or 6 cycles), because the next layer reads what this one wrote. The
interface does not change: the firmware, the DMA and the samplers see the same registers and RAM A and B,
and RAM B is never written, so a vector loaded there once still serves a whole row or column of A.

- **ML-DSA** (`ntt/poly_arith.sv`): eight layers end in A. The element passes (pointwise multiply, the
  256^-1 scaling of the inverse NTT) read A through one port and write it through the other.
- **ML-KEM** (`kem/kem_poly.sv`): seven layers end in C, so a last element pass brings the result back
  to A: the 128^-1 scaling for the inverse NTT, a copy (multiply by 1) for the NTT.
  BaseCaseMultiply becomes five element passes over the 128 pairs, one product per cycle, ordered so
  that no input is overwritten before its last use and the results land in A:

  | Pass | Computes | Writes |
  |---|---|---|
  | 1 | a1 * b1 | C[2k+1] |
  | 2 | C[2k+1] * gamma_k | C[2k+1] |
  | 3 | a0 * b1 | C[2k] |
  | 4 | a1 * b0 + C[2k] = c1 | A[2k+1] |
  | 5 | a0 * b0 + C[2k+1] = c0 | A[2k] |

The unit tests check every result against the Python models, the exact cycle counts, and that RAM B is
unchanged after every operation. In the SoC, with the same firmware and the same NIST cases on VexRiscv:

| VexRiscv, cycles | Before | Pipelined | |
|---|---|---|---|
| ML-DSA-44 KeyGen | 481.7 K | 415.7 K | -14 % |
| ML-DSA-44 Sign, 1 attempt (tcId 110) | 950.7 K | 727.2 K | -24 % |
| ML-DSA-44 Sign, 13 attempts (tcId 182) | 6.01 M | 4.52 M | -25 % |
| ML-DSA-44 Verify | 377.1 K | 280.6 K | -26 % |
| of which A&middot;z products | 51.3 K | 31.0 K | -40 % |
| ML-KEM-512 KeyGen / Encaps / Decaps | 67.6 K / 123.1 K / 207.8 K | 41.4 K / 83.4 K / 148.1 K | -39 % / -32 % / -29 % |
| ML-KEM-768 KeyGen / Encaps / Decaps | 114.5 K / 184.0 K / 298.7 K | 70.5 K / 123.3 K / 211.4 K | -38 % / -33 % / -29 % |
| ML-KEM-1024 KeyGen / Encaps / Decaps | 164.6 K / 250.7 K / 394.7 K | 100.0 K / 166.1 K / 276.9 K | -39 % / -34 % / -30 % |
| ML-KEM-768 Encaps, of which in the polynomial unit | 92.9 K | 32.2 K | -65 % |

The polynomial units themselves are 5 to 6 times faster; the whole operations gain less because the rest
(the CPU work, the hashing, moving the polynomials) did not change. On the board ML-DSA Verify went from
3.80 ms to 2.84 ms per valid signature and ML-KEM-768 Decaps from 2.97 ms to 2.11 ms. In ML-DSA Sign the
CPU work of each rejection-loop attempt is now the largest part: that is the next step.

## AES-256-GCM, CTR_DRBG and a secure channel

`aes/aes_core.sv` encrypts one AES-256 block in 15 cycles (one round per cycle, round keys made on the
fly from a 256-bit window, 20 S-boxes); `aes/ghash.sv` does one GHASH step in 17 cycles. There is no
inverse cipher: AES-GCM decrypts with the forward cipher, and CTR_DRBG never decrypts. `soc/aes_io.h` builds
on them:

- **AES-256-GCM** (SP 800-38D): any IV length, AAD, tags of 4 to 16 bytes, decryption that releases no
  plaintext when the tag is wrong. The CPU moves the data and XORs the key stream; the GHASH of one block
  runs while the next counter block is encrypted. 1 KB takes 16.8 K cycles on VexRiscv (about 6 MB/s),
  45 K on PicoRV32.
- **CTR_DRBG with AES-256** (SP 800-90A), without the derivation function, which the standard allows when
  the seed has full entropy: here it comes from the entropy source through SHA3-256
  ([trng/README.md](trng/README.md)). `soc/rng_io.h` instantiates it with 48 bytes from the source and
  reseeds after 1024 requests; every secret on the board comes from it.

The Python model (`verify/aes.py`) matches all NIST AES-ECB, AES-GCM and ctrDRBG vectors it was given
(16 939 cases, `verify/acvp_check_aes.py`), and the firmware on the simulation SoC matches 175 CAVP
AES-256-GCM cases and the 30 ACVP CTR_DRBG cases without derivation function, on both CPUs.

### A secure channel with OpenSSL

`board/host/channel_demo.ps1` puts the pieces together. The board makes its ML-KEM-768 key pair from its
DRBG, OpenSSL encapsulates to it, the board decapsulates (`X`), and the shared secret, which never crosses
the UART, becomes the AES-256-GCM key on both sides. Then each side encrypts for the other, with a
direction label as AAD and, on the board, a fresh IV from the DRBG for every message. Windows PowerShell
5.1 has no AES-GCM, so the host side uses the Python model (`board/host/gcm_tool.py`).

```
SEED cycles 39580 (64 bytes from CTR_DRBG, including its instantiation from the entropy source)
OK    OpenSSL encapsulated to the board key, the board decapsulated: channel key set on both sides
OK    host decrypts the board message: "Hello from the Arty A7-35T: ML-KEM-768 for the key, AES-256-GCM for the data."
OK    the same message again: new IV from the DRBG, different ciphertext, decrypts too
OK    the board message with the other direction label (AAD) is rejected by the host
OK    4000 random bytes, board encryption 48929 cycles, host decrypts
OK    the board decrypts the host message: "Reply from the host, encrypted with the same ML-KEM shared secret."
OK    one bit of the ciphertext flipped: the board rejects it and releases no plaintext
RESULT: PASS
```

A real protocol would derive separate keys for each direction from the shared secret with a KDF and
authenticate the board's public key; this demo uses the shared secret directly and trusts the UART for
the public key.

## PicoRV32 and VexRiscv

The first SoC used PicoRV32, a small multi-cycle core. The firmware spends most of its time on CPU work
(packing, sampling, register accesses to the accelerators), so the CPU matters: VexRiscv from my
[arty35t-vexriscv](https://github.com/putnik47/arty35t-vexriscv) project (the LiteX "standard" variant:
RV32IM, 5-stage pipeline, 4 KB instruction and data caches, Wishbone buses) runs the same C code with
2x to 3x fewer cycles. Before the DMA the gap was about 3x everywhere; the DMA took the most work off the
slower core, so it narrowed for ML-DSA:

| Simulation SoC | PicoRV32 | VexRiscv | |
|---|---|---|---|
| ML-KEM-768 Decaps | 0.82 M | 0.30 M | 2.8x |
| ML-DSA-44 KeyGen | 1.14 M | 0.48 M | 2.4x |
| ML-DSA-44 Sign, tcId 110 (1 attempt) | 1.96 M | 0.95 M | 2.1x |
| ML-DSA-44 Sign, tcId 182 (13 attempts) | 12.5 M | 6.01 M | 2.1x |
| ML-DSA-44 Verify, tcId 11 | 0.75 M | 0.38 M | 2.0x |

`soc/soc_vex.sv` has the same ports as `soc/soc.sv`, so the cocotb tests run on both
(`make -C soc CPU=vex FW=mlkem`). Two details of this core variant: addresses with bit 31 set are uncached
IO, so the accelerators are at 0x8400_0000 instead of 0x0400_0000; and the `cycle` CSR reads as 0, so the
SoC has a memory-mapped cycle counter. The firmware gets both from `soc/mldsa_regs.h` when built with
`-DCPU_VEX`. The accelerators keep their simple valid/ready slave interface; Wishbone is only between the
core and its memory and IO.

## ML-DSA-44 Verify on the SoC

`soc/fw_mldsa/mldsa.c` implements FIPS 204 Algorithm 8 (and KeyGen and Sign, see below). All hashing runs in the SHAKE accelerator,
the rejection sampling of the matrix A runs in `rej_sampler`, and all NTT, inverse NTT and pointwise
products run in the polynomial unit. The CPU unpacks the key and signature, runs SampleInBall, UseHint,
w1 encoding and the additions. A is never stored: each polynomial A[i][j] is sampled into the polynomial
unit memory and multiplied right away, row by row.

Test vectors come from NIST ACVP (`verify/get_acvp.sh` downloads them). `soc/fw_mldsa/gen_vectors.py`
picks 7 sigVer, 2 keyGen and 3 sigGen cases, checks that the Python model gives the NIST result on each of them and writes
`vectors_44.h` (and `vectors_65.h`, `vectors_87.h`); the generated files are committed, so the firmware builds without
the download.

Cycles on the PicoRV32 simulation SoC (default multiplier and shifter, RAM with one wait state), before and
after the hardware sampler:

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

`mldsa.c` also has KeyGen (Algorithm 6) and Sign (Algorithm 7) on the same accelerators: SHAKE for all
hashing and for ExpandS / ExpandMask, `rej_sampler` for A, the polynomial unit for every NTT and product
(c&middot;s1, c&middot;s2 and c&middot;t0 stay in the accelerator between the product and the inverse NTT).
The CPU unpacks and packs keys and signatures, runs the bounded samplers, Decompose, MakeHint and the norm
checks of the rejection loop. The simulation test compares SHAKE256 of the generated pk, sk and signature
with the NIST values, so the full expected keys do not need to be in the firmware image.
Sign cycles depend mostly on the number of attempts of the rejection loop (see the table above).

### Where Sign spends its time

`mldsa_sign` keeps a cycle count per phase (`prof_sign`, the phases are in `mldsa.h`), and the test
firmware prints it for each sigGen case. The profile of the NIST case with 13 attempts (tcId 182) on
VexRiscv showed that the CPU work on single coefficients, not the polynomial unit, took most of the time:

| Phase, tcId 182 (13 attempts) | Cycles | Share | After the firmware step |
|---|---|---|---|
| HighBits(w) and w1Encode (CPU) | 1 366 K | 30 % | 410 K |
| w = A * NTT(y): ExpandA, products, accumulation, INTT | 827 K | 18 % | 826 K |
| z = y + c*s1, norm check, packing (CPU) | 622 K | 14 % | 359 K |
| ExpandMask: SHAKE256 and the 18-bit unpacking | 561 K | 12 % | 364 K |
| c*s1, c*s2, c*t0: products and INTT | 342 K | 8 % | 224 K |
| r0 = LowBits(w - c*s2), norm check (CPU) | 258 K | 6 % | 178 K |
| MakeHint and hint packing, last attempt only (CPU) | 200 K | 4 % | 67 K |
| NTT(y), SampleInBall and NTT(c), H(mu &#124;&#124; w1), setup | 370 K | 8 % | 362 K |
| **Total** | **4.54 M** | | **2.79 M** |

Decompose (FIPS 204 Algorithm 36) took a remainder and a quotient by 2 gamma2 = 190 464, and VexRiscv
divides in many cycles; HighBits runs on 1024 coefficients per attempt, LowBits on 1024 more, MakeHint
twice on 1024 at the end. The packing went through a bit-by-bit helper. The firmware step:

- **Decompose by a multiply and shifts** instead of `%` and `/` (as in the Dilithium reference code),
  checked against Algorithm 36 for every r in [0, q). Verify uses it too, in UseHint.
- **Packing and unpacking in groups**: four 6-bit values of w1 in three bytes, four 18-bit values of z and
  of ExpandMask in nine bytes.

Every NIST case still matches, on both CPUs and on the board, where the deterministic signature is still
byte for byte the one OpenSSL makes:

| VexRiscv, cycles | Before | Firmware step | |
|---|---|---|---|
| ML-DSA-44 Sign, 1 attempt (tcId 110) | 730 K | 452 K | -38 % |
| ML-DSA-44 Sign, 13 attempts (tcId 182) | 4.54 M | 2.79 M | -39 % |
| ML-DSA-44 Verify | 281 K | 207 K | -26 % |
| On the board: Verify, average of the 30 NIST cases | 2.84 ms | 2.10 ms | |
| On the board: Sign of `document.txt`, 1 attempt | 7.31 ms | 4.55 ms | |

After the firmware step each further attempt cost about 195 K cycles, and the largest part was
w = A * NTT(y) (64 K): for each of the 16 products the DMA read the product out of the polynomial unit,
added it to the row sum in memory and wrote it back, and each finished row went back in for the inverse NTT.

### An accumulator in the polynomial unit

`poly_arith` now has a fourth RAM, the accumulator, and a multiply-accumulate operation (MAC, 262 cycles):
sum = (first ? 0 : sum) + A[i] * B[i] mod q, written back to the accumulator, or with the last product
straight to RAM A, where the inverse NTT takes it. A row of A * y is four MACs and one INTT; only y_hat[j]
goes in (the sampler writes A[i][j] into RAM B as before) and only the finished row comes out. Verify uses
it for w = A * z - c * t1 * 2^d as well: the firmware negates t1 * 2^d before its NTT, so -c * t1 * 2^d is
the first product of the sum. The unit test checks sums of one to four products (also with q - 1 everywhere),
that a new sum does not see the old one, and a full row against the schoolbook product.

| VexRiscv, cycles | Firmware step | Accumulator | |
|---|---|---|---|
| ML-DSA-44 Sign, 1 attempt (tcId 110) | 452 K | 425 K | -6 % |
| ML-DSA-44 Sign, 13 attempts (tcId 182) | 2.79 M | 2.44 M | -13 % |
| w = A * NTT(y), per attempt | 64 K | 37 K | |
| ML-DSA-44 Verify | 207 K | 171 K | -17 % |
| of which A&middot;z products | 30.7 K | 9.7 K | |
| ML-DSA-44 KeyGen | 415 K | 390 K | -6 % |
| On the board: Verify, average of the 30 NIST cases | 2.10 ms | 1.74 ms | |
| On the board: Sign of `document.txt`, 1 attempt | 4.55 ms | 4.28 ms | |

It costs 70 LUTs and half a BRAM tile on the whole board. Each further attempt of Sign now costs about
168 K cycles: w = A * NTT(y) 37 K (18 K of it the sampling of A), HighBits and w1Encode 31 K, ExpandMask
28 K, the z check 28 K. A single-attempt signature also pays 120 K once for unpacking the secret key and
the 12 NTTs of s1, s2 and t0.

## ML-DSA-65 and ML-DSA-87

The three parameter sets of FIPS 204 differ in the matrix size (k x l = 4 x 4, 6 x 5, 8 x 7), the bound of
the secret coefficients (eta = 2, 4, 2), the mask range (gamma1 = 2^17 or 2^19), the rounding (gamma2 =
(q - 1) / 88 or (q - 1) / 32), and the field widths that follow from them. None of it touches the hardware:
the accelerators work on single polynomials, so ML-DSA-65 and 87 are firmware build options
(`-DMLDSA_LEVEL=65`), like the ML-KEM parameter sets. `mldsa.c` got the 20-bit packing of z and y, the
4-bit packing of w1, the eta = 4 sampler, and a Decompose for gamma2 = (q - 1) / 32, checked like the first
one against FIPS 204 Algorithm 36 on all 8 380 417 inputs.

Two problems showed up on the way. KeyGen kept A * s1 (k polynomials) in a buffer sized for y (l
polynomials); with k = l in ML-DSA-44 that never mattered, with k > l it would write past the end, and the
compiler warned as soon as the larger parameter sets were built. And the case file for the board padded
only the message to 4 bytes; the 3309-byte ML-DSA-65 signature shifted every field after it, so every field
is padded now (the ML-DSA-44 file is unchanged).

The NIST ACVP files have been regenerated since `vectors_44.h` was made (the same tcIds now hold other
cases), so `vectors_44.h` is kept as it was, and the ML-DSA-65 and 87 cases are picked by kind from the new
files.

| VexRiscv, cycles (simulation, NIST cases) | ML-DSA-44 | ML-DSA-65 | ML-DSA-87 |
|---|---|---|---|
| KeyGen | 390 K | 418 K | 786 K |
| Sign, 1 attempt | 425 K | 594 K | 825 K |
| Verify, valid signature | 171 K | 254 K | 370 K |
| of which ExpandA | 19 K | 35 K | 65 K |
| On the board: Verify, average of the 30 NIST cases | 1.74 ms | 2.58 ms | 3.73 ms |
| Public key / signature | 1312 / 2420 B | 1952 / 3309 B | 2592 / 4627 B |

The larger parameter sets need more memory: the firmware with its buffers takes 63 KB for ML-DSA-44, 76 KB
for 65 and 92 KB for 87, so the board BRAM went from 64 to 128 KB (16 more BRAM tiles, 42.5 of 50 used).
On the board: `make -C board/fw all` builds `app.bin`, `app_65.bin` and `app_87.bin`, and the host scripts
take `-Level 65` or `-Level 87` (`run_board.ps1`, `sign.ps1`, `check_signature.ps1`; `trng_sign.ps1` and
`check_signature.sh` are ML-DSA-44 only). OpenSSL 3.5.7 makes the same key from the same seed and the same
deterministic signature as the board, for ML-DSA-65 and 87 as for 44.

## Signing a file on the board

The ML-DSA board application takes three commands over the UART: `K` + 32-byte seed (KeyGen, the secret
key stays in the board BRAM, the board sends the public key), `S` + length + file (the file goes to DDR3,
the board signs it as pure ML-DSA with an empty context and sends the signature), and `T` for the NIST
test below.

```
powershell -File host\sign.ps1 -File host\demo\document.txt   # program, KeyGen, sign
bash host/check_signature.sh host/demo/document.txt         # Python model and OpenSSL
powershell -File host\check_signature.ps1 -File host\demo\document.txt   # the same check without bash
```

On VexRiscv:

```
KEYGEN cycles 390784 (ExpandA 17914)
GOT 193 bytes, sum 0xb32712ba, DDR3 read back OK
SIGN attempts 1, cycles 427984 (ExpandA 18034, H(tr||M') 4037)

OK    public key from the board = Python KeyGen(seed)
OK    Python Verify accepts the board signature
OK    board signature = Python deterministic Sign, byte for byte
OK    Python Verify rejects the document with one bit changed
OK    openssl verifies the board signature with the board public key
OK    openssl key from the same seed has the same public key
OK    openssl deterministic signature = board signature, byte for byte
```

KeyGen takes 3.9 ms, and a signature 4.3 ms with one attempt of the rejection loop and about 1.7 ms for
each further attempt (the number of attempts depends on the key and the message). `board/host/demo/` has a document signed on the board (with the earlier
PicoRV32 build), its signature and the public key, so anyone can check it:

```
openssl pkeyutl -verify -pubin -inkey pk.pem -rawin -in document.txt -sigfile document.txt.sig
```

With `k` instead of `K` the seed comes from the on-chip entropy source and never leaves the chip, and `s`
signs hedged: rnd is 32 fresh bytes from the entropy source, so two signatures of the same document differ
(FIPS 204 recommends this over the deterministic variant, which `S` keeps for the byte-for-byte check
above). OpenSSL cannot rebuild such a key, so `host/trng_sign.ps1` checks by verification:

```
KEYGEN cycles 390311 (ExpandA 17914)
hedged 1:      SIGN attempts 3, cycles 734537 (ExpandA 54018, H(tr||M') 4036)
hedged 2:      SIGN attempts 4, cycles 821079 (ExpandA 72010, H(tr||M') 3918)
deterministic: SIGN attempts 2, cycles 560815 (ExpandA 36006, H(tr||M') 3916)
OK    openssl verifies hedged signature 1 with the board public key
OK    openssl verifies hedged signature 2
OK    the two hedged signatures of the same document differ
OK    openssl verifies the deterministic signature
OK    openssl rejects hedged signature 1 on the document with one bit changed
```

These are demos, not a security token: the keys are in plain BRAM, and there is no protection against
side-channel or fault attacks.

## Secure boot

The only program in the bitstream is a boot ROM (`board/fw/boot.c`, 24 KB at the start of the BRAM). It
takes an application over the UART and starts it only if the application carries two valid signatures,
ML-DSA-87 (FIPS 204, lattice-based) and SLH-DSA-SHAKE-256s (FIPS 205, hash-based), made with the keys whose
public halves are built into the ROM, and if its version is not below the ROM's minimum:

```
image = header (magic, version, load address 0x6000, length) || application || ML-DSA-87 sig || SLH-DSA sig
both signatures = Sign(sk, header || application, context "mldsa-fpga secure boot")   (OpenSSL 3.5)
```

- **Hybrid.** A forger has to break both schemes. ML-DSA rests on module lattices, which are young as a
  basis for standards; SLH-DSA rests only on the security of SHAKE256, which is well understood, but its
  signatures are large (29 792 bytes) and slow to make. Together they cost one more signature on the wire
  and 65 ms at boot.
- **The ROM is write-protected in hardware** (`board_core.v`): writes to its 24 KB from the CPU and from
  the DMA are dropped at the BRAM write port, so a running application cannot change the code or the
  public keys. The check is on the address the BRAM sees, so aliases above 128 KB are covered too.
- **The image is checked where it runs.** It is received at 0x6000 and verified there, with Verify on
  M' = prefix || application in place (`mldsa_verify_pre`, `slh_verify_pre`), so nothing is copied after
  the check.
- **The header is signed too**, so the version and the load address cannot be changed. A version below
  `MIN_VERSION` is refused even with valid signatures (anti-rollback). A rejected image is erased, and
  the ROM waits for the next one.
- **Signing is standard**: `host/sign_image.py` signs with OpenSSL 3.5 (`pkeyutl -sign -pkeyopt
  context-string:...`, both schemes) and checks both signatures with the Python models against the keys in
  the ROM. The key pairs come from `host/boot_keygen.py`: the public keys go into `fw/boot_key.h` and the
  bitstream, the signing keys stay on the computer that made them (`host/boot_keys/`, not in the
  repository), so a clone makes its own keys and bitstream. The board scripts sign every application on the
  way (`host/boot_image.ps1`).

The ROM holds only the two Verify functions, the SHAKE / NTT / sampler drivers and the public keys: 10.1 KB
of code and constants (2.6 KB of it the keys), 49 KB of variables above the largest image (29 KB of them the
SLH-DSA signature). `host/secure_boot_demo.ps1` on the board:

```
secure boot: ML-DSA-87 key 0feffe06e1bbb9bb and SLH-DSA-SHAKE-256s key 0fba8b7f12ce78f2, minimum version 1
OK    one bit of the application flipped after signing: REJECTED: ML-DSA-87 signature
OK    version in the header changed from 1 to 5: REJECTED: ML-DSA-87 signature
OK    ML-DSA-87 signature with another key: REJECTED: ML-DSA-87 signature
OK    SLH-DSA signature with another key: REJECTED: SLH-DSA-SHAKE-256s signature
OK    correctly signed, version 0 (rollback): REJECTED: version below the minimum (rollback)
OK    wrong magic in the header: REJECTED: bad header
OK    correctly signed, version 1: VERIFIED ML-DSA-87 (546595 cycles) and SLH-DSA-SHAKE-256s (6313076 cycles): version 1, 19064 bytes
OK    application writes 97 words into the ROM: SHAKE256 of the ROM before d35d6392e179d7cd, after d35d6392e179d7cd: ROM unchanged
RESULT: PASS (8 checks)
```

### SLH-DSA Verify on the SHAKE core

`soc/fw_slhdsa/slhdsa.c` is FIPS 205 Verify for the SHAKE parameter sets: H_msg, the FORS trees and the
d = 8 layers of XMSS trees with their WOTS+ chains. Every F, H and T_l is one SHAKE256 run on the
accelerator (PK.seed || ADRS || message, put together in one buffer so the DMA takes it in one go); the CPU
only moves 32-byte values and keeps the addresses. A SHAKE-256s Verify is about 4 400 SHAKE256 runs, most
of them F in the WOTS+ chains (on average half of the 67 x 15 steps per layer):

| SLH-DSA-SHAKE-256s Verify | Cycles | SHAKE256 runs |
|---|---|---|
| VexRiscv simulation, `-O2`, NIST cases | 4.15 M to 4.41 M | 4 349 to 4 649 |
| Board boot ROM, `-Os`, 18 KB image (H_msg hashes it) | 6.4 M to 6.7 M | |

About 950 cycles per hash, of which the Keccak-f permutation itself is a small part: the rest is the CPU
copying the input, starting the SHAKE run and reading the output. A hardware unit that keeps PK.seed and
runs whole chains would make it several times faster; at boot, 65 ms does not matter. The Python model
(`verify/slhdsa.py`) also has KeyGen and Sign and passes all NIST ACVP cases of the six SHAKE sets; the
signatures for the board come from OpenSSL 3.5, and the model accepts them.

Limits: the root of trust is the bitstream, and the bitstream itself is neither encrypted nor
authenticated here: whoever can program the FPGA over JTAG can load another ROM. A product would use the
7-series bitstream encryption and authentication (AES-256 and HMAC, key in eFUSE or battery-backed RAM)
and disable JTAG. The minimum version is fixed in the ROM; a real anti-rollback counter needs one-time
programmable memory. The signing keys belong in an HSM, not on a laptop. CNSA 2.0 names the stateful
hash-based schemes LMS and XMSS for firmware signing; SLH-DSA is the stateless relative, without their
risk of reusing a one-time key, at the price of larger signatures.

## Running on the Arty A7-35T

`board/` holds a board SoC built from two of my earlier projects: the VexRiscv core, its Wishbone bus
structure and the DDR3 bridge from [arty35t-vexriscv](https://github.com/putnik47/arty35t-vexriscv), and the
UART boot loader (since replaced by the secure boot ROM) and DDR3 arbiter from [arty35t-picorv32](https://github.com/putnik47/arty35t-picorv32),
without Ethernet and with `mldsa_accel` added. The core (`board_core.v`) is separate from the clocking and
the MIG IP (`board_top.v`), so the same core runs in xsim with a behavioural MIG model.

The 30 NIST ML-DSA cases (about 250 KB) do not fit in the BRAM, so they go to DDR3:

1. `host/make_cases.py` builds the case file from the ACVP JSON (M' for the external interface is built
   here) and checks every case with the Python model first.
2. `host/run_board.ps1` programs the FPGA, sends the signed application to the boot ROM, then the case file.
3. The firmware stores the file in DDR3, reads it back for a checksum, copies each case to BRAM and
   verifies it, one line per case on the UART.

```
ML-DSA-44 on Arty A7-35T, VexRiscv + SHAKE / NTT / sampler accelerators
GOT 260232 bytes, sum 0xe7e6c9c1, DDR3 read back OK
tcId 9: rejected (expected), cycles 172327 (ExpandA 18602, H(pk)+H(tr||M') 6658, A*z 9781)
...
tcId 120: accepted (expected), cycles 175557 (ExpandA 18602, H(pk)+H(tr||M') 8929, A*z 9781)
valid signatures: average 173709 cycles = 1737 us at 100 MHz
RESULT: PASS 30/30
```

Full log: `board/host/board_log.txt`. With PicoRV32 the same test took 14.8 ms per valid signature
(the ACVP file has since been regenerated by NIST, so the case set is not exactly the same), 7.5 ms on
VexRiscv before the DMA, 3.8 ms before the pipelined polynomial unit, 2.8 ms before the faster
Decompose in the firmware and 2.1 ms before the accumulator.

The DMA halved the verify time. Before it, H(pk) and H(tr || M') took 170 K to 256 K cycles of a
730 K to 816 K verify, because the CPU pushed the 1312-byte key and the message into SHAKE byte by byte;
now `soc/shake_io.h`, shared by both firmwares, sends long blocks in the BRAM by DMA (3 K to 9 K cycles).
The DMA also has an ML-DSA mode for `poly_arith` (one 23-bit coefficient per word, sums mod 8380417), which
halved the A&middot;z products (103 K to 51 K cycles) and sped up KeyGen and Sign; the accumulator in
`poly_arith` later replaced it there (51 K, then 31 K with the pipelined unit, to 10 K). Data in DDR3, like a file
to sign, is not reachable by the DMA and takes the CPU path.

## Implementation results

Vivado 2024.2, out-of-context place and route, XC7A35T speed grade -1L, 100 MHz clock:

| Design | LUT | FF | BRAM | DSP | Worst slack |
|---|---|---|---|---|---|
| Keccak-f[1600] | 2 809 | 1 607 | 0 | 0 | 2.03 ns |
| SHAKE128/256, SHA3-256/512 | 3 331 | 1 619 | 0 | 0 | 1.97 ns |
| ML-DSA NTT | 289 | 114 | 1.5 | 2 | 2.25 ns |
| rej_sampler (inside the SoC) | 124 | 90 | 0 | 0 | |
| kem_sampler | 150 | 86 | 0 | 0 | 4.7 ns |

Arty A7-35T board SoC, full implementation with the MIG IP and the board constraints
(`board/build_bitstream.tcl`, 0 critical warnings; the intended loops of the ring oscillators are reported as info, see the script):

| Design | LUT | FF | BRAM | DSP | Worst slack |
|---|---|---|---|---|---|
| Whole board | 14 862 (71 %) | 9 883 | 42.5 (85 %) | 8 | 0.32 ns |
| of which VexRiscv | 1 916 | 1 278 | 5 | 4 | |
| of which accelerators (ML-DSA, ML-KEM, DMA, TRNG, AES) | 8 286 | 4 067 | 5.5 | 4 | |
| of which SHAKE (shared) | 3 683 | 1 619 | 0 | 0 | |
| of which ML-DSA polynomial unit (poly_arith, pipelined, with the accumulator) | 776 | 216 | 3.5 | 2 | |
| of which ML-KEM only (kem_poly, kem_sampler, kem_cbd) | 1 025 | 290 | 2 | 2 | |
| of which ML-KEM polynomial unit (kem_poly, pipelined) | 605 | 120 | 2 | 2 | |
| of which DMA (accel_dma, ML-KEM and ML-DSA modes) | 591 | 180 | 0 | 0 | |
| of which entropy source with health tests (trng, fixed placement) | 175 | 79 | 0 | 0 | |
| of which AES-256 core (aes_core) | 1 218 | 397 | 0 | 0 | |
| of which GHASH (ghash) | 636 | 518 | 0 | 0 | |
| of which MIG DDR3 controller (with its XADC temperature monitor) | 4 314 | 3 550 | 0 | 0 | |
| Whole board minus the MIG (CPU, 128 KB BRAM, accelerators, DMA, TRNG, AES, UART, DDR3 bridge) | 10 548 | 6 333 | 42.5 | 8 | |

The pipelined polynomial units cost 141 LUTs and 1.5 BRAM tiles (the scratch RAMs) on the whole board
compared with the build before them (14 546 LUTs, 9 805 FFs, 24.5 BRAM, 9 DSP), and the worst slack
went from 0.39 to 0.55 ns. The accumulator added 70 LUTs and half a BRAM tile (14 770 LUTs). The worst
slack of that build, 0.27 ns, was in the Barrett reduction of `kem_poly`, which did not change: its slack
moves with the placement from build to build (0.38 to 0.64 ns in the builds since). The fixed placement of
the ring oscillators added 41 LUTs: the logic next to the rings now sits in its own Pblock and is no
longer merged with the logic around it (the trng row grew from 139 to 174 LUTs). The BRAM for ML-DSA-65
and 87 (64 to 128 KB) took 16 BRAM tiles and almost no logic; the worst slack went from 0.54 to 0.34 ns, and
the ring oscillators came out byte for byte the same as the reference again. The secure boot ROM lives in
the same BRAM, and its write protection left the board at 14 838 LUTs (worst slack 0.69 ns; the rings
again identical to the reference). The SLH-DSA verifier is firmware only and did not change the hardware.
Reading the die temperature (below) added 24 LUTs and 48 FFs (14 862 LUTs, 9 883 FFs; the numbers above
are from that build, worst slack 0.32 ns, again in the `kem_poly` Barrett reduction; the rings again
identical to the reference).

### Die temperature

The only XADC of the XC7A35T already belongs to the MIG: its temperature monitor reads the die
temperature every few milliseconds to keep the DDR3 read timing calibrated, and puts the 12-bit code on
the `device_temp` port. The board passes that code through two synchronising flops into the CPU clock
domain (it is taken only when two samples in a row agree) and makes it readable at 0x8200_0010; the
firmware converts it with T = code x 503.975 / 4096 - 273.15 (UG480) to tenths of a degree. The ML-DSA and
ML-KEM applications print it at the start, and the raw-sample command of the entropy source (`R`) prints
it before the samples, so an entropy measurement records the temperature it was taken at. On the board
the die sits at 45 to 52 degrees C with the DDR3 running; the board simulation (`board/sim`) drives a
fixed code for 50.0 degrees C and checks the printed value.

Adding ML-KEM to an ML-DSA design costs about 1 000 LUTs (plus the DMA), because the SHAKE core, the largest block, is shared.
The board numbers vary by several hundred LUTs between builds, mostly in SHAKE, whose code did not change:
3 801, 3 143, 3 670, 3 679 and 3 678 LUTs in the last five builds. Compare blocks by their own rows.

### Optimisation pass

The first versions worked but the reports showed three problems. Fixing them halved the SoC, with the
same cycle counts and all tests still passing:

| Problem in the first version | Change | Result |
|---|---|---|
| SHAKE wrote and read the state with variable indexes (`st[64*widx]`, `st[8*pad_byte]`), which became wide multiplexers and held the critical path | Lane shifting: input is always XORed into lane 0 and output is always read from lane 0; the rate lanes rotate by one per word and are back in order after a full block; padding is added word by word | 6 308 &rarr; 3 166 LUT, slack 0.35 &rarr; 2.77 ns |
| The SoC RAM used a byte-enable write inside the bus `case` statement, so Vivado built about 2 000 LUTs of distributed RAM | Separate `soc_ram` module in the block RAM template style; the bus takes the read data from it one cycle later, as before | RAM in 4 RAMB36 tiles |
| ML-DSA polynomial unit: RAM output &rarr; `sub_mod` (compare, subtract, mux) &rarr; DSP input was the critical path | The INTT operand is `a + q - b` (range 1 to 2q - 1) without the compare; the reduction after the multiplier was widened from 46 to 47 bits and removes the extra q. The Python reference checks the wider range on 200 000 extra pairs | Slack 0.10 &rarr; 0.79 ns, no extra cycle |
| Whole SoC (PicoRV32, ML-DSA only, 16 KB RAM) | | 10 851 &rarr; 5 346 LUT (52 % &rarr; 26 %), slack 0.31 &rarr; 1.75 ns |

The ML-KEM polynomial unit uses the same INTT trick (`(q - zeta) * (a + q - b)`), and its gamma ROM output
is registered before the multiplier: without that register the ROM-to-DSP path failed timing by 0.1 ns.

Still open:

- **ML-DSA Sign**: profiled (see "Where Sign spends its time"); after the firmware step and the accumulator
  an attempt is spread over w = A * NTT(y) (37 K, half of it the sampling of A), HighBits and w1Encode,
  ExpandMask and the z check (about 30 K each). ExpandMask in hardware (SHAKE256 straight into the
  polynomial unit, like the CBD sampler of ML-KEM) is the next candidate.
- **The ML-KEM CPU work** (unpacking, compression, encoding, G and H) is now about 60 % of Encaps; the
  polynomial unit is about 26 %.
- **The pipeline drains between NTT layers** (5 or 6 cycles each, about 4 % of an NTT), and the ML-KEM NTT
  needs a copy pass from the scratch RAM back to RAM A (262 cycles); both could go, but the polynomial
  units are no longer the bottleneck.

## Roadmap

1. ~~ML-DSA-44 Verify on the SoC, checked against NIST test vectors.~~ Done.
2. ~~Hardware sampler for A.~~ Done.
3. ~~Run on the Arty A7-35T with UART and DDR3.~~ Done, 30/30 NIST cases.
4. ~~Sign and KeyGen on the board, signatures checked with OpenSSL 3.5.~~ Done.
5. ~~ML-KEM (FIPS 203): all three parameter sets on the same hardware, board demo against OpenSSL 3.5.~~ Done.
6. ~~VexRiscv instead of PicoRV32.~~ Done, about 3x fewer cycles.
7. ~~DMA from memory into SHAKE and the polynomial units.~~ Done for both: ML-KEM about 2x fewer cycles
   (with the firmware changes and the CBD sampler), ML-DSA Verify 2x.
8. ~~Key seeds from an on-chip entropy source instead of the laptop.~~ Done for ML-KEM and ML-DSA (KeyGen
   and hedged signing): ring oscillators, SP 800-90B health tests and assessment, SHA3-256 conditioning.
9. ~~AES-256 core: AES-GCM, and CTR_DRBG (SP 800-90A) seeded by the entropy source.~~ Done, with a
   secure-channel demo (ML-KEM-768 + AES-256-GCM) against OpenSSL.
10. ~~Pipelined NTT, one butterfly per cycle.~~ Done for both polynomial units: ML-DSA Verify and Sign
    about 25 % faster, ML-KEM 30 to 40 %.
11. ~~ML-DSA-65 and ML-DSA-87.~~ Done: same hardware, a firmware build option, 30/30 NIST cases each on
    the board and the same signatures as OpenSSL.
12. ~~Secure boot: the boot ROM checks an ML-DSA-87 signature of the application.~~ Done, with a
    write-protected ROM and anti-rollback.
13. ~~SLH-DSA (FIPS 205) next to ML-DSA-87 in the boot ROM.~~ Done: hybrid secure boot, both signatures
    made by OpenSSL 3.5, SLH-DSA-SHAKE-256s Verify on the SHAKE core.
14. ML-DSA Sign: profile the CPU work (ExpandMask, Decompose, MakeHint, packing) and move the largest parts
    into hardware.

## Running

Requirements: Verilator 5.036 or newer, Python 3 with cocotb 2.x, `riscv64-unknown-elf-gcc`
(Ubuntu: `apt install gcc-riscv64-unknown-elf`).

```
./run_all.sh                 # all tests (both CPUs, all ML-KEM parameter sets)
verify/get_acvp.sh && python3 verify/acvp_check.py   # Python ML-DSA model vs NIST ACVP (downloads about 90 MB)
python3 verify/acvp_check_slh.py                     # Python SLH-DSA model vs NIST ACVP (about 3 min)
python3 verify/acvp_check_kem.py                     # Python ML-KEM model vs NIST ACVP
python3 verify/acvp_check_aes.py                     # Python AES / GCM / CTR_DRBG model vs NIST (about 1 min)
make -C soc/fw_aes && make -C soc FW=aes             # AES-256-GCM and CTR_DRBG firmware on PicoRV32
python3 verify/openssl_check_kem.py                  # Python ML-KEM model vs OpenSSL 3.5
make -C soc/fw_mldsa && make -C soc FW=mldsa         # ML-DSA KeyGen, Sign, Verify firmware on PicoRV32
make -C soc/fw_slhdsa && make -C soc FW=slhdsa       # SLH-DSA-SHAKE-256s Verify on PicoRV32
make -C soc/fw_mlkem && make -C soc FW=mlkem K=3     # ML-KEM-768 (K=2: 512, K=4: 1024) on PicoRV32
make -C soc CPU=vex FW=mlkem K=3                     # the same on VexRiscv
make -C kem TOP=kem_sampler                          # one block's tests
vivado -mode batch -source synth_shake.tcl           # from keccak/, out-of-context P&R
```

Board (from `board/`; Vivado 2024.2 on Windows, firmware built with the same RISC-V gcc):

```
python host/boot_keygen.py                           # once: ML-DSA-87 and SLH-DSA keys of the boot ROM (fw/boot_key.h)
make -C fw all sim                                   # boot ROM, ML-DSA and ML-KEM applications, simulation image
powershell -File sim\run_board_sim.ps1               # whole board SoC in xsim, 2 NIST cases
vivado -mode batch -source create_project.tcl        # project and MIG IP
vivado -mode batch -source build_bitstream.tcl       # bitstream, reports in reports/
python3 host/make_cases.py                           # host/cases.bin, 30 NIST cases (needs verify/get_acvp.sh)
powershell -File host\run_board.ps1 -Port COM4       # program, upload, run the NIST ML-DSA cases
powershell -File host\sign.ps1 -File <file>          # ML-DSA KeyGen and sign a file on the board
bash host/check_signature.sh <file>                  # check with the Python model and OpenSSL 3.5
powershell -File host\check_signature.ps1 -File <file>   # the same check from PowerShell
powershell -File host\kem_demo.ps1 -Rounds 3         # ML-KEM-768 on the board against OpenSSL 3.5
powershell -File host\trng_board.ps1                 # raw entropy samples, ML-KEM keys from on-chip entropy
powershell -File host\trng_sign.ps1                  # ML-DSA key from on-chip entropy, hedged signatures
powershell -File host\channel_demo.ps1               # ML-KEM-768 + AES-256-GCM channel with OpenSSL
powershell -File host\secure_boot_demo.ps1           # secure boot: bad images refused, the signed one runs
                                                     #   (-Short: the summary in short lines, for a photo of the screen)
bash ../trng/assess.sh                               # SP 800-90B assessment of the samples (NIST tool)
```

The Arty's FTDI chip shows two COM ports: the lower one (channel A) is JTAG, the higher one (channel B)
is the UART. Use the higher one (`-Port`, default COM4); with the JTAG channel open, Vivado cannot
program the board.

## License

MIT for my code. PicoRV32 in `soc/third_party/picorv32` is by YosysHQ under the ISC license. VexRiscv in
`soc/third_party/vexriscv` is by SpinalHDL under the MIT license (generated Verilog from LiteX, unmodified;
see `SOURCE.md` there).
