# Check the Python ML-DSA-44 model against NIST ACVP vectors (usnistgov/ACVP-Server, internalProjection.json).
# Covered: keyGen, sigGen and sigVer for ML-DSA-44, pure (no pre-hash), external and internal interface.
# Not covered: pre-hash variants and external-mu groups (not implemented in the model).
import json
import os
import sys

sys.path.insert(0, os.path.dirname(__file__))
import mldsa44 as m   # noqa: E402

HERE = os.path.join(os.path.dirname(__file__), "acvp")


def load(name):
    with open(os.path.join(HERE, name + ".json")) as f:
        return json.load(f)


def groups(data, **want):
    for g in data["testGroups"]:
        if g.get("parameterSet") == "ML-DSA-44" and all(g.get(k) == v for k, v in want.items()):
            yield g


def b(x):
    return bytes.fromhex(x)


fails, counts = 0, {}


def check(name, ok, tc):
    global fails
    counts[name] = counts.get(name, 0) + 1
    if not ok:
        fails += 1
        print("FAIL", name, "tcId", tc)


for g in groups(load("ML-DSA-keyGen-FIPS204")):
    for t in g["tests"]:
        pk, sk = m.keygen_internal(b(t["seed"]))
        check("keyGen", pk == b(t["pk"]) and sk == b(t["sk"]), t["tcId"])

for iface in ("external", "internal"):
    g_ph = "pure" if iface == "external" else "none"     # external: pure ML-DSA; internal: no pre-hash field
    for g in groups(load("ML-DSA-sigGen-FIPS204"), signatureInterface=iface, preHash=g_ph, externalMu=False):
        for t in g["tests"]:
            rnd = bytes(32) if g["deterministic"] else b(t["rnd"])
            msg = m._mprime(b(t["message"]), b(t.get("context", ""))) if iface == "external" else b(t["message"])
            sig = m.sign_internal(b(t["sk"]), msg, rnd)
            check(f"sigGen-{iface}", sig == b(t["signature"]), t["tcId"])

    for g in groups(load("ML-DSA-sigVer-FIPS204"), signatureInterface=iface, preHash=g_ph, externalMu=False):
        for t in g["tests"]:
            if iface == "external":
                ok = m.verify(b(t["pk"]), b(t["message"]), b(t["signature"]), b(t.get("context", "")))
            else:
                ok = m.verify_internal(b(t["pk"]), b(t["message"]), b(t["signature"]))
            check(f"sigVer-{iface}", ok == (str(t["testPassed"]) == "True"), t["tcId"])

print("ACVP ML-DSA-44:", ", ".join(f"{k} {v}" for k, v in counts.items()), "| failures:", fails)
sys.exit(1 if fails else 0)
