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
| `cutoffs.py` | Test cutoffs from the min-entropy per sample: `python trng/cutoffs.py 0.5` |
| `assess.sh` | SP 800-90B assessment of raw samples from the board with the NIST tool |
| `data/` | 1 000 000 raw samples from the board (`raw_board.bin`) and the assessment output (`non_iid.txt`) |
| `board/constraints/gen_trng_xdc.py`, `trng_placement.xdc` | Fixed placement of the rings: Pblocks and one LUT site per stage (see "Fixed placement") |
| `board/constraints/capture_trng_routes.tcl`, `trng_routes.xdc` | Checks the placement in a routed build and captures the routing of the rings, the input mapping of their LUTs and the place of the output logic |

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
fixed design was checked on five freely placed builds and on the fixed placement: several reprogrammings,
and 56 to 86 collections in a row over three to four minutes, on a board that had been running for tens
of minutes at room temperature (not heated, temperature not measured), with no health-test failure.

## Entropy assessment

`board/host/trng_board.ps1` collects 1 000 000 consecutive raw samples on the board (into DDR3 first, so
nothing is lost while the UART sends) and `trng/assess.sh` runs the NIST
[SP800-90B_EntropyAssessment](https://github.com/usnistgov/SP800-90B_EntropyAssessment) tool on them.
The non-IID track (section 6.3) is valid for any source and is the one used here; the IID tests are not
part of the result (their permutation rounds were not run to the end).

Rings of 3 to 17 stages, five builds of the same source RTL placed freely by the tools (builds A to E; they
also differ in the AES core, the polynomial units and the health-test cutoffs), and the fixed placement
(see below):

| Estimator (non-IID track, SP 800-90B 6.3) | Build A | Build B | Build C | Build D | Build E | **Fixed placement** (committed, `data/`) | First design (8 x 3), two builds |
|---|---|---|---|---|---|---|---|
| Ones in the samples | 55.6 % | 52.0 % | 60.2 % | 51.4 % | 51.5 % | 47.2 % | 53.7 % / 52.2 % |
| Most common value | 0.842 | 0.939 | 0.728 | 0.957 | 0.954 | 0.918 | 0.894 / 0.935 |
| Collision | 0.829 | 0.914 | 0.739 | **0.780** | 1.000 | 0.865 | 0.827 / 0.880 |
| Markov | 0.846 | 0.944 | 0.734 | 0.919 | 0.965 | 0.920 | 0.893 / 0.938 |
| Compression | **0.656** | **0.806** | **0.520** | 0.816 | **0.853** | **0.792** | **0.723 / 0.780** |
| t-Tuple | 0.827 | 0.910 | 0.726 | 0.893 | 0.914 | 0.905 | 0.867 / 0.888 |
| Longest repeated substring | 0.965 | 0.977 | 0.898 | 0.989 | 0.988 | 0.992 | 0.988 / 0.993 |
| MultiMCW / Lag / MultiMMC / LZ78Y prediction | 0.844 / 0.964 / 0.842 / 0.842 | 0.945 / 0.988 / 0.939 / 0.939 | 0.729 / 0.930 / 0.728 / 0.728 | 0.965 / 0.952 / 0.930 / 0.952 | 0.962 / 0.980 / 0.954 / 0.954 | 0.924 / 0.981 / 0.918 / 0.918 | |
| **Assessed: minimum** | **0.66** | **0.81** | **0.52** | **0.78** | **0.85** | **0.79** | **0.72 / 0.78** |

Placed freely, the rings came out between 0.52 and 0.85 bits per sample. Each time a build came out
lower than the value the cutoffs were set for, the cutoffs were lowered and the board rebuilt: H = 0.7 for
the first design, 0.6 after build A, 0.5 after build C. With H = 0.52, the lowest assessment so far:

- **Health test cutoffs** are computed for H = 0.5, below every assessment, with a false-alarm
  probability of 2^-20 (`cutoffs.py`): repetition count 41, adaptive proportion 793 of 1024. The board
  data stays far from both: the longest run is 21 samples, the largest count in a window 600 (build C:
  23 and 670). With the placement now fixed and assessed at 0.75 to 0.79, the cutoffs keep a margin.
- **Conditioning**: 1024 samples carry at least 530 bits of min-entropy, more than the 256 + 64 bits that
  SP 800-90B 3.1.5.1.2 asks for a full-entropy 256-bit output. This full-entropy output is what allows
  the CTR_DRBG without a derivation function (SP 800-90A 10.2.1).

## Fixed placement

Placed freely, the tools put the 80 ring LUTs anew in every build: scattered over the crowded lower clock
regions (96 to 99 % of their slices used), next to the DDR3 controller and the CPU, with stages of two
rings sharing one physical LUT6 (its A6 and A5 outputs). The rings are now the same in every build, on
four levels:

1. **Region.** The rings sit in clock region X0Y2, which the rest of the design leaves almost empty, in a
   Pblock with `EXCLUDE_PLACEMENT`: no other logic is placed in their slices. The XOR, the synchroniser
   and the sample counter have a second Pblock just above.
2. **Sites.** Ring r has one SLICEL of its own, in its own CLB column; its stages go in order on the
   6-input LUTs A6, B6, C6, D6, from row 120 up (a 17-stage ring takes five slices). No two rings share a
   slice or a LUT (`gen_trng_xdc.py` writes `trng_placement.xdc`).
3. **Routes.** With the placement fixed, the router still made 2 of the 80 ring nets differently in the
   next build: the outputs of the last stages of rings 2 and 3, which go both back into the ring and to
   the XOR, swapped their branches, and one feedback took a 6-CLB long wire instead of a hop to the
   neighbouring CLB. That changes the ring frequency, so the routes are fixed too (`FIXED_ROUTE`).
4. **LUT inputs.** A fixed route ends on a physical LUT input (A1 to A6); which logical input the tools
   put there is chosen anew in every build. Without `LOCK_PINS` the first build with fixed routes found
   the input taken by another signal and the router could not resolve 8 overlaps. The input mapping of
   the 80 ring LUTs and the 51 LUTs of the output logic is fixed as well.

`capture_trng_routes.tcl` checks levels 1 and 2 in a routed build (every ring LUT fixed on its site, no
foreign cell in the ring slices, the A5 to D5 halves empty) and writes levels 3 and 4 and the place of the
output logic into `trng_routes.xdc`. Checks:

| Build | Rest of the design | Worst slack | Ring routes, LUT inputs, output logic |
|---|---|---|---|
| Reference (captured) | default strategy | 0.64 ns | captured |
| Committed bitstream | default strategy, placed anew | 0.54 ns | identical to the reference, byte for byte |
| Check | `Performance_ExtraTimingOpt` | 0.38 ns | identical to the reference, byte for byte |

The same rings measured four times on the board: 0.77 and 0.75 (reference bitstream, two collections),
0.75 and 0.79 (committed bitstream; the second is in `data/`), against 0.52 to 0.85 for free placement.
The difference between the four is the spread of the measurement itself. The committed bitstream also
passed 58 collections in a row on a board that had been running for tens of minutes (ones between 46.8 %
and 47.4 %) with no health-test failure.

A change in `trng_src.sv`, or in the logic next to the rings, needs a new reference: an empty
`trng_routes.xdc`, a build, `capture_trng_routes.tcl`, and a new assessment.

## Limits

- The placement and routing are fixed for this device and this Vivado version (2024.2); another part or
  tool version needs a new reference and a new assessment.
- One board, room temperature, one supply. The entropy of ring oscillators also depends on the
  environment; a real product assesses several devices and conditions, and the restart tests of
  SP 800-90B 3.1.4 (1000 restarts of 1000 samples) are not done here.
- Nothing protects against an attacker who can lock the rings to an external signal; the health tests
  catch a stuck or strongly biased source (as they did above), not a subtle one.
- This is an assessment with the NIST tool, not a validation.
