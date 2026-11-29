# Make the case file for the board firmware (fw/main.c) from the NIST ACVP ML-DSA sigVer vectors:
# all ML-DSA-44 cases without pre-hash and without external mu, internal and external interface
# (for the external interface M' = 0x00 || len(ctx) || ctx || M is built here).
# Every case is first checked with the Python model, which must give the NIST result.
#
#   python3 make_cases.py                      -> cases.bin, all 30 cases (needs verify/get_acvp.sh first)
#   python3 make_cases.py --tc 11 9 --uart-hex sim_uart.hex
#                                              -> only these tcIds, plus the UART byte stream for the
#                                                 simulation test bench (T command, length, file; one byte per line)
import argparse
import json
import os
import struct
import sys

HERE = os.path.dirname(os.path.abspath(__file__))
VDIR = os.path.join(HERE, "..", "..", "verify")
sys.path.insert(0, VDIR)
import mldsa44 as m   # noqa: E402

ap = argparse.ArgumentParser()
ap.add_argument("--tc", type=int, nargs="*", help="tcIds to include (default: all)")
ap.add_argument("--out", default=os.path.join(HERE, "cases.bin"))
ap.add_argument("--uart-hex", help="also write the UART stream for the test bench")
args = ap.parse_args()

data = json.load(open(os.path.join(VDIR, "acvp", "ML-DSA-sigVer-FIPS204.json")))
cases = []
for g in data["testGroups"]:
    if g["parameterSet"] != "ML-DSA-44" or g["externalMu"] or g["preHash"] not in ("pure", "none"):
        continue
    for t in g["tests"]:
        if args.tc and t["tcId"] not in args.tc:
            continue
        pk, sig, msg = (bytes.fromhex(t[k]) for k in ("pk", "signature", "message"))
        if g["signatureInterface"] == "external":
            msg = m._mprime(msg, bytes.fromhex(t.get("context", "")))
        expect = str(t["testPassed"]) == "True"
        assert m.verify_internal(pk, msg, sig) == expect, t["tcId"]
        cases.append((t["tcId"], expect, pk, sig, msg))

blob = struct.pack("<I", len(cases))
for tc, expect, pk, sig, msg in cases:
    blob += struct.pack("<III", tc, int(expect), len(msg)) + pk + sig + msg + bytes(-len(msg) % 4)
open(args.out, "wb").write(blob)
nvalid = sum(c[1] for c in cases)
print(f"{args.out}: {len(cases)} cases ({nvalid} valid, {len(cases) - nvalid} invalid), {len(blob)} bytes,"
      f" word sum 0x{sum(struct.unpack(f'<{len(blob) // 4}I', blob)) & 0xFFFFFFFF:08x}; Python model agrees with NIST")

if args.uart_hex:
    stream = b"T" + struct.pack("<I", len(blob)) + blob          # test command, length, file
    with open(args.uart_hex, "w", newline="\n") as f:
        f.write("".join(f"{b:02x}\n" for b in stream))
    print(f"{args.uart_hex}: {len(stream)} bytes")
