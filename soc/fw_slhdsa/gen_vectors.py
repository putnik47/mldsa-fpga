# Pick SLH-DSA-SHAKE-256s sigVer cases from the NIST ACVP vectors (verify/get_acvp.sh) and write vectors.h for
# the test firmware: 2 valid signatures (external interface with a context, internal), a modified message,
# and one modified R, SIG_FORS and SIG_HT each, the ones with the shortest messages. The cases with a
# signature of the wrong length are left out: the length is checked before Verify (as in boot.c).
# Every case is first checked with the Python model (verify/slhdsa.py), which must give the NIST result.
import json
import os
import sys

HERE = os.path.dirname(os.path.abspath(__file__))
VDIR = os.path.join(HERE, "..", "..", "verify")
sys.path.insert(0, VDIR)
import slhdsa as s   # noqa: E402

SET = "SLH-DSA-SHAKE-256s"
KINDS = [("external", "valid"), ("internal", "valid"), ("internal", "modified message"),
         ("external", "modified signature - R"), ("internal", "modified signature - SIGFORS"),
         ("internal", "modified signature - SIGHT")]

s.set_params(SET)
cases = []
for g in json.load(open(os.path.join(VDIR, "acvp", "SLH-DSA-sigVer-FIPS205.json")))["testGroups"]:
    if g["parameterSet"] == SET and g["preHash"] in ("pure", "none"):
        for t in g["tests"]:
            cases.append((g["signatureInterface"], t))
pick = []
for iface, kind in KINDS:
    pick.append(min((t for i, t in cases if i == iface and t["reason"].startswith(kind)),
                    key=lambda t: len(t["message"])))


def arr(b):
    return "{" + ",".join(str(x) for x in b) + "}"


out = [f"// {SET} sigVer cases from NIST ACVP, made by gen_vectors.py\n"]
for n, t in enumerate(pick):
    msg = bytes.fromhex(t["message"])
    if any(i == "external" and tt is t for i, tt in cases):
        msg = s.mprime(msg, bytes.fromhex(t.get("context", "")))
    pk, sig = bytes.fromhex(t["pk"]), bytes.fromhex(t["signature"])
    assert s.verify_internal(msg, sig, pk) == t["testPassed"], t["tcId"]
    out.append(f"static const uint8_t PK{n}[{len(pk)}] = {arr(pk)};\n")
    out.append(f"static const uint8_t SIG{n}[{len(sig)}] = {arr(sig)};\n")
    out.append(f"static const uint8_t MSG{n}[{max(len(msg), 1)}] = {arr(msg or b'0')};\n")
out.append("static const struct vcase { uint32_t tc, expect, mlen; const uint8_t *pk, *sig, *msg; const char *why; } V[] = {\n")
for n, t in enumerate(pick):
    mlen = len(bytes.fromhex(t["message"]))
    if any(i == "external" and tt is t for i, tt in cases):
        mlen += 2 + len(bytes.fromhex(t.get("context", "")))
    out.append(f'    {{{t["tcId"]}, {int(t["testPassed"])}, {mlen}, PK{n}, SIG{n}, MSG{n}, "{t["reason"]}"}},\n')
out.append("};\n#define NV (sizeof V / sizeof V[0])\n")
open(os.path.join(HERE, "vectors.h"), "w", newline="\n").write("".join(out))
print("vectors.h:", [t["tcId"] for t in pick], "; Python model agrees with NIST on all")
