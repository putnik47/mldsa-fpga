# On-chip entropy source

Key generation on the board needs secret randomness that never leaves the chip. This directory has an
entropy source with the continuous health tests of NIST SP 800-90B; the conditioning runs in firmware
(`soc/trng_io.h`). A deterministic random bit generator (SP 800-90A CTR_DRBG) is planned with the AES core.

```
 8 ring oscillators ──XOR──> 2-flop sync ──> sample every 16 cycles ──┬──> 32-bit word ──> CPU ──> SHA3-256
 (3 LUTs each, trng_src.sv)                                             └──> health tests (trng_health.sv):
                                                                             repetition count, adaptive proportion
```

| File | What it does |
|---|---|
| `trng_src.sv` | 8 free-running rings of 3 LUTs (a NAND with the enable, then two inverters), XOR-ed, synchronised and sampled every 16 cycles (6.25 Msample/s at 100 MHz). In simulation the raw bit is `$urandom`: no entropy, it only exercises the logic around it |
| `trng_health.sv` | SP 800-90B 4.4.1 Repetition Count Test and 4.4.2 Adaptive Proportion Test (window 1024) on every raw sample; a failure stays set until the firmware restarts the tests |
| `trng.sv` | Source, tests, and the word of 32 raw samples for the CPU (registers in `soc/mldsa_accel.sv`) |
| `cutoffs.py` | Test cutoffs from the min-entropy per sample: `python trng/cutoffs.py 0.7` |
| `assess.sh` | SP 800-90B assessment of raw samples from the board with the NIST tool |
| `data/` | 1 000 000 raw samples from the board (`raw_board.bin`) and the assessment output |

Firmware (`soc/trng_io.h`): `trng_bytes()` reads 32 raw words (1024 samples) per 32 output bytes and
hashes them with SHA3-256 on the SHAKE accelerator, a vetted conditioning function (SP 800-90B 3.1.5.1.1).
If either health test fails, it returns an error and clears the output; the board then refuses to make a
key. A 64-byte seed takes about 35 K cycles (0.35 ms).

## Entropy assessment

`board/host/trng_board.ps1` collects 1 000 000 consecutive raw samples on the board (into DDR3 first, so
nothing is lost while the UART sends) and `trng/assess.sh` runs the NIST
[SP800-90B_EntropyAssessment](https://github.com/usnistgov/SP800-90B_EntropyAssessment) tool on them
(`data/non_iid.txt`, `data/iid.txt`):

Two bitstreams, the same RTL: the place and route differs, and so does the source.

| Estimator (non-IID track, SP 800-90B 6.3) | Build 1 | Build 2 (committed, `data/`) |
|---|---|---|
| Ones in the samples | 53.7 % | 52.2 % |
| Most common value | 0.894 | 0.935 |
| Collision | 0.827 | 0.880 |
| Markov | 0.893 | 0.938 |
| **Compression** | **0.723** | **0.780** |
| t-Tuple | 0.867 | 0.888 |
| Longest repeated substring | 0.988 | 0.993 |
| MultiMCW / Lag / MultiMMC / LZ78Y prediction | 0.898 / 0.980 / 0.894 / 0.894 | 0.942 / 0.975 / 0.935 / 0.935 |
| **Assessed: minimum** | **0.72** | **0.78** |

The source is biased, and in both builds the IID track fails its chi-square tests, so the source is
treated as non-IID, which is expected for ring oscillators. With H = 0.72, the lower of the two:

- **Health test cutoffs** are computed for H = 0.7, a little below the assessment, with a false-alarm
  probability of 2^-20 (`cutoffs.py`): repetition count 30, adaptive proportion 705 of 1024. The board
  data stays far from both: the longest run is 21 samples, the largest count in a window 599 (build 2:
  20 and 592).
- **Conditioning**: 1024 samples carry about 737 bits of min-entropy, more than the 256 + 64 bits that
  SP 800-90B 3.1.5.1.2 asks for a full-entropy 256-bit output.

## Limits

- One board, one temperature, one supply; two bitstreams already differ by 0.06 bits per sample. The entropy of ring oscillators depends on the
  placement and the environment; a real product assesses several devices and conditions, and the restart
  tests of SP 800-90B 3.1.4 (1000 restarts of 1000 samples) are not done here.
- Nothing protects against an attacker who can lock the rings to an external signal; the health tests
  catch a stuck or strongly biased source, not a subtle one.
- This is an assessment with the NIST tool, not a validation.
