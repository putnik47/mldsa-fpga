#!/bin/bash
# SP 800-90B entropy assessment of raw samples from the board (board/host/trng_board.ps1 writes
# trng/data/raw_board.bin, 8 samples per byte, sample 0 in bit 0 of the first byte).
# Uses the NIST tool https://github.com/usnistgov/SP800-90B_EntropyAssessment, built in $EA (cloned and
# built on the first run; needs g++, make, libbz2-dev, libdivsufsort-dev, libjsoncpp-dev, libmpfr-dev,
# libgmp-dev, libssl-dev).
#   bash trng/assess.sh [raw file]
set -e
cd "$(dirname "$0")"
RAW=${1:-data/raw_board.bin}
EA=${EA:-$HOME/SP800-90B_EntropyAssessment}
if [ ! -x "$EA/cpp/ea_non_iid" ]; then
    [ -d "$EA" ] || git clone --depth 1 https://github.com/usnistgov/SP800-90B_EntropyAssessment "$EA"
    make -C "$EA/cpp" -j2 non_iid iid
fi
# the tool reads one sample per byte
python3 - "$RAW" data/samples.bin <<'EOF'
import sys
raw = open(sys.argv[1], 'rb').read()
open(sys.argv[2], 'wb').write(bytes((b >> i) & 1 for b in raw for i in range(8)))
print(f"{len(raw) * 8} samples, {sum(bin(b).count('1') for b in raw) / (len(raw) * 8):.4f} ones")
EOF
echo "=== non-IID track (SP 800-90B section 6.3) ==="
"$EA/cpp/ea_non_iid" -v data/samples.bin 1 | tee data/non_iid.txt | grep -E "H_original|H_bitstring|min\(|Assessed"
echo "=== IID tests (section 5) ==="
"$EA/cpp/ea_iid" -v data/samples.bin 1 | tee data/iid.txt | grep -E "passed|failed|H_original|Assessed" | head -20
