# On-chip entropy source

Key generation on the board needs secret randomness that never leaves the chip. This directory has an
entropy source with the continuous health tests of NIST SP 800-90B. The conditioning runs in firmware
(`soc/trng_io.h`), and the source seeds a CTR_DRBG with AES-256 (`soc/aes_io.h`, `soc/rng_io.h`), from which
the board takes every secret: key seeds, the randomness of hedged ML-DSA signatures, AES-GCM IVs.

```
 8 ring oscillators ──XOR──> 2-flop sync ──> sample every 16 cycles ──┬──> 32-bit word ──> CPU ──> SHA3-256 ──> CTR_DRBG
 (3, 5, ..., 17 LUTs, trng_src.sv)                                      └──> health tests (trng_health.sv):
                                                                             repetition count, adaptive proportion
```

| File | What it does |
|---|---|
| `trng_src.sv` | 8 free-running rings of 3, 5, 7, ..., 17 LUTs (a NAND with the enable, then inverters), XOR-ed, synchronised and sampled every 16 cycles (6.25 Msample/s at 100 MHz). In simulation the raw bit is `$urandom`: no entropy, it only exercises the logic around it |
| `trng_health.sv` | SP 800-90B 4.4.1 Repetition Count Test and 4.4.2 Adaptive Proportion Test (window 1024) on every raw sample; a failure stays set until the firmware restarts the tests |
| `trng.sv` | Source, tests, and the word of 32 raw samples for the CPU (registers in `soc/mldsa_accel.sv`) |
| `cutoffs.py` | Test cutoffs from the min-entropy per sample: `python trng/cutoffs.py 0.6` |
| `assess.sh` | SP 800-90B assessment of raw samples from the board with the NIST tool |
| `data/` | 1 000 000 raw samples from the board (`raw_board.bin`) and the assessment output (`non_iid.txt`) |

Firmware (`soc/trng_io.h`): `trng_bytes()` reads 32 raw words (1024 samples) per 32 output bytes and
hashes them with SHA3-256 on the SHAKE accelerator, a vetted conditioning function (SP 800-90B 3.1.5.1.1).
If either health test fails, it returns an error and clears the output; the board then refuses to make a
key. Instantiating the DRBG with 48 bytes from the source takes about 37 K cycles (0.37 ms); after that a
64-byte seed from the DRBG takes about 2.4 K cycles.

## The first design failed, and the health tests caught it

The first version had 8 rings of the same length (3 LUTs each). Two builds worked and assessed at 0.72 and
0.78 bits per sample. In the third build, with the AES core added and everything placed differently, the
source gave about 98 % zeros: the samples were random for about the first 0.5 ms after the source was
enabled and then nearly constant. The rings had locked to each other (coupling through the supply and the
routing), and the XOR of 8 rings in phase is 0. The adaptive proportion test failed on every collection,
and the board refused to make keys: `ERROR: entropy source failed a health test`.

The rings now have different lengths, so they run at clearly different frequencies and do not lock. The
fixed design was checked on two builds: several reprogrammings, and 86 and 65 collections in a row on a
warm board over three to four minutes, with no health-test failure.

## Entropy assessment

`board/host/trng_board.ps1` collects 1 000 000 consecutive raw samples on the board (into DDR3 first, so
nothing is lost while the UART sends) and `trng/assess.sh` runs the NIST
[SP800-90B_EntropyAssessment](https://github.com/usnistgov/SP800-90B_EntropyAssessment) tool on them.
The non-IID track (section 6.3) is valid for any source and is the one used here; the IID tests are not
part of the result (their permutation rounds were not run to the end).

| Estimator (non-IID track, SP 800-90B 6.3) | Rings 3..17, build A | Rings 3..17, build B (committed, `data/`) | First design (8 x 3), two builds |
|---|---|---|---|
| Ones in the samples | 55.6 % | 52.0 % | 53.7 % / 52.2 % |
| Most common value | 0.842 | 0.939 | 0.894 / 0.935 |
| Collision | 0.829 | 0.914 | 0.827 / 0.880 |
| Markov | 0.846 | 0.944 | 0.893 / 0.938 |
| **Compression** | **0.656** | **0.806** | **0.723 / 0.780** |
| t-Tuple | 0.827 | 0.910 | 0.867 / 0.888 |
| Longest repeated substring | 0.965 | 0.977 | 0.988 / 0.993 |
| MultiMCW / Lag / MultiMMC / LZ78Y prediction | 0.844 / 0.964 / 0.842 / 0.842 | 0.945 / 0.988 / 0.939 / 0.939 | |
| **Assessed: minimum** | **0.66** | **0.81** | **0.72 / 0.78** |

Build A and build B have the same source RTL: only the placement differs (build B also has the cutoffs below).
With H = 0.66, the lowest assessment of the current design:

- **Health test cutoffs** are computed for H = 0.6, below every assessment, with a false-alarm
  probability of 2^-20 (`cutoffs.py`): repetition count 35, adaptive proportion 748 of 1024. The board
  data stays far from both: the longest run is 21 samples, the largest count in a window 591.
- **Conditioning**: 1024 samples carry at least 670 bits of min-entropy, more than the 256 + 64 bits that
  SP 800-90B 3.1.5.1.2 asks for a full-entropy 256-bit output. This full-entropy output is what allows
  the CTR_DRBG without a derivation function (SP 800-90A 10.2.1).

## Limits

- One board, room temperature, one supply. The entropy of ring oscillators depends on the placement
  (0.66 and 0.81 bits per sample for the same RTL) and on the environment; a real product assesses
  several devices and conditions, and the restart tests of SP 800-90B 3.1.4 (1000 restarts of 1000
  samples) are not done here.
- Nothing protects against an attacker who can lock the rings to an external signal; the health tests
  catch a stuck or strongly biased source (as they did above), not a subtle one.
- This is an assessment with the NIST tool, not a validation.
