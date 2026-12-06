# Check the Python ML-KEM model against NIST ACVP vectors (usnistgov/ACVP-Server, internalProjection.json).
# All three parameter sets: keyGen, encapsulation, decapsulation (valid and modified ciphertexts, which must
# give the implicit-rejection key), and the encapsulation / decapsulation key checks.
import json
import os
import sys

sys.path.insert(0, os.path.dirname(__file__))
import mlkem as m   # noqa: E402

HERE = os.path.join(os.path.dirname(__file__), "acvp")


def load(name):
    with open(os.path.join(HERE, name + ".json")) as f:
        return json.load(f)["testGroups"]


def b(x):
    return bytes.fromhex(x)


fails, counts = 0, {}


def check(name, ok, tc):
    global fails
    counts[name] = counts.get(name, 0) + 1
    if not ok:
        fails += 1
        print("FAIL", name, "tcId", tc)


for g in load("ML-KEM-keyGen-FIPS203"):
    ps = g["parameterSet"]
    for t in g["tests"]:
        ek, dk = m.keygen_internal(ps, b(t["d"]), b(t["z"]))
        check(f"{ps} keyGen", ek == b(t["ek"]) and dk == b(t["dk"]), t["tcId"])

for g in load("ML-KEM-encapDecap-FIPS203"):
    ps, fn = g["parameterSet"], g["function"]
    for t in g["tests"]:
        if fn == "encapsulation":
            key, c = m.encaps_internal(ps, b(t["ek"]), b(t["m"]))
            ok = key == b(t["k"]) and c == b(t["c"])
        elif fn == "decapsulation":
            ok = m.decaps_internal(ps, b(t["dk"]), b(t["c"])) == b(t["k"])
        elif fn == "encapsulationKeyCheck":
            ok = m.check_ek(ps, b(t["ek"])) == t["testPassed"]
        elif fn == "decapsulationKeyCheck":
            ok = m.check_dk(ps, b(t["dk"])) == t["testPassed"]
        else:
            raise ValueError(fn)
        check(f"{ps} {fn}", ok, t["tcId"])

for k, v in counts.items():
    print(f"  {k:40s} {v}")
print("ACVP ML-KEM:", sum(counts.values()), "cases | failures:", fails)
sys.exit(1 if fails else 0)
