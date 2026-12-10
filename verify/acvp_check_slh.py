# Python SLH-DSA model (slhdsa.py) against the NIST ACVP vectors (verify/get_acvp.sh), SHAKE parameter sets:
#   keyGen: all cases; sigVer: all cases with pure ML-DSA-style external or internal interface (no pre-hash);
#   sigGen: the same interfaces, deterministic and randomised, for the fast "f" sets and SHAKE-256s
#   (signing a "s" set in pure Python takes about a minute per case, so only --all-sig runs all of them).
#   python3 acvp_check_slh.py [--all-sig]
import json
import os
import sys
import time

import slhdsa as s

HERE = os.path.dirname(os.path.abspath(__file__))
ALL_SIG = "--all-sig" in sys.argv


def load(n):
    return json.load(open(os.path.join(HERE, "acvp", f"SLH-DSA-{n}-FIPS205.json")))["testGroups"]


def message(g, t):
    msg = bytes.fromhex(t["message"])
    if g.get("signatureInterface") == "external":
        return s.mprime(msg, bytes.fromhex(t.get("context", "")))
    return msg


fails = total = 0
t0 = time.time()
for g in load("keyGen"):
    if "SHAKE" not in g["parameterSet"]:
        continue
    s.set_params(g["parameterSet"])
    for t in g["tests"]:
        pk, sk = s.keygen_internal(*(bytes.fromhex(t[k]) for k in ("skSeed", "skPrf", "pkSeed")))
        ok = pk.hex().upper() == t["pk"].upper() and sk.hex().upper() == t["sk"].upper()
        total += 1
        fails += not ok
print(f"keyGen: {total} cases, {fails} failures ({time.time() - t0:.0f} s)")

nv = fv = 0
for g in load("sigVer"):
    if "SHAKE" not in g["parameterSet"] or g["preHash"] not in ("pure", "none"):
        continue
    s.set_params(g["parameterSet"])
    for t in g["tests"]:
        ok = s.verify_internal(message(g, t), bytes.fromhex(t["signature"]), bytes.fromhex(t["pk"]))
        nv += 1
        fv += ok != t["testPassed"]
print(f"sigVer: {nv} cases, {fv} failures ({time.time() - t0:.0f} s)")

ns = fs = 0
for g in load("sigGen"):
    p = g["parameterSet"]
    if "SHAKE" not in p or g["preHash"] not in ("pure", "none"):
        continue
    if not (ALL_SIG or p.endswith("f") or p == "SLH-DSA-SHAKE-256s"):
        continue
    s.set_params(p)
    tests = g["tests"] if ALL_SIG or p.endswith("f") else g["tests"][:1]
    for t in tests:
        rnd = None if g["deterministic"] else bytes.fromhex(t["additionalRandomness"])
        sig = s.sign_internal(message(g, t), bytes.fromhex(t["sk"]), rnd)
        ns += 1
        fs += sig.hex().upper() != t["signature"].upper()
print(f"sigGen: {ns} cases, {fs} failures ({time.time() - t0:.0f} s)")
sys.exit(1 if fails or fv or fs else 0)
