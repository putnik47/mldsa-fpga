# Pick AES-256-GCM cases from the NIST CAVP files and CTR_DRBG cases from the NIST ACVP file (both fetched by
# verify/get_acvp.sh) and write vectors.h for the test firmware. Every case is first run through the Python
# model (verify/aes.py), which must agree with NIST.
#   GCM encrypt: one case of every 5th parameter group (IV 8 / 96 / 1024 bits, plaintext 0 to 408 bits,
#                AAD 0 to 720 bits, tags of 32 to 128 bits)
#   GCM decrypt: the first 2 cases of every 15th group, valid and forged (FAIL) alike
#   CTR_DRBG:    all 30 AES-256 cases without the derivation function (prediction resistance and reseed)
import json
import os
import sys

HERE = os.path.dirname(os.path.abspath(__file__))
VDIR = os.path.join(HERE, "..", "..", "verify")
sys.path.insert(0, VDIR)
import aes  # noqa: E402

NL = "\n"


def b(x):
    return bytes.fromhex(x)


def c_bytes(x):
    return "{" + ",".join(str(v) for v in x) + "}" if x else "{0}"


def groups(path):
    """Groups of a CAVP .rsp file: list of lists of case dicts."""
    out, case, hdr = [], {}, False
    for line in open(path):
        line = line.strip()
        if line.startswith("["):
            if not hdr:
                out.append([])
                hdr = True
            continue
        if not line or line.startswith("#"):
            if case:
                out[-1].append(case)
            case = {}
            continue
        hdr = False
        if line == "FAIL":
            case["fail"] = True
        elif "=" in line:
            k, v = [s.strip() for s in line.split("=", 1)]
            case[k.lower()] = v
    if case:
        out[-1].append(case)
    return out


def gcm_part(lines):
    lines.append("typedef struct { int dec, fail; uint32_t ivlen, alen, n, tlen;" + NL +
                 "                 const uint8_t *key, *iv, *aad, *in, *out, *tag; } gcm_case;" + NL)
    cases = []
    for g in groups(os.path.join(VDIR, "acvp", "gcmEncryptExtIV256.rsp"))[::5]:
        c = g[0]
        ct, tag = aes.gcm_encrypt(b(c["key"]), b(c["iv"]), b(c["pt"]), b(c["aad"]), len(b(c["tag"])))
        assert (ct, tag) == (b(c["ct"]), b(c["tag"]))
        cases.append((0, 0, c["key"], c["iv"], c["aad"], c["pt"], c["ct"], c["tag"]))
    for g in groups(os.path.join(VDIR, "acvp", "gcmDecrypt256.rsp"))[::15]:
        for c in g[:2]:
            pt = aes.gcm_decrypt(b(c["key"]), b(c["iv"]), b(c["ct"]), b(c["aad"]), b(c["tag"]))
            fail = c.get("fail", False)
            assert (pt is None) == fail and (fail or pt == b(c["pt"]))
            cases.append((1, int(fail), c["key"], c["iv"], c["aad"], c["ct"], c.get("pt", ""), c["tag"]))
    for i, (dec, fail, key, iv, aad, inp, out, tag) in enumerate(cases):
        for name, v in (("key", key), ("iv", iv), ("aad", aad), ("in", inp), ("out", out), ("tag", tag)):
            lines.append(f"static const uint8_t g{i}_{name}[] = {c_bytes(b(v))};" + NL)
    lines.append(f"#define NGCM {len(cases)}" + NL + "static const gcm_case GCM[NGCM] = {" + NL)
    for i, (dec, fail, key, iv, aad, inp, out, tag) in enumerate(cases):
        lines.append(f"  {{{dec}, {fail}, {len(b(iv))}, {len(b(aad))}, {len(b(inp))}, {len(b(tag))}, "
                     f"g{i}_key, g{i}_iv, g{i}_aad, g{i}_in, g{i}_out, g{i}_tag}}," + NL)
    lines.append("};" + NL)
    return len(cases)


def drbg_part(lines):
    # use: 0 reseed, 1 generate with additional input, 2 reseed and generate (prediction resistance)
    lines.append("typedef struct { uint32_t use; const uint8_t *ent, *add; } drbg_step;" + NL +
                 "typedef struct { uint32_t tc, nsteps; const uint8_t *ent0, *perso, *ret; drbg_step step[3]; } drbg_case;" + NL)
    dcases = []
    for g in json.load(open(os.path.join(VDIR, "acvp", "ctrDRBG-1.0.json")))["testGroups"]:
        if g["mode"] != "AES-256" or g["derFunc"]:
            continue
        assert g["returnedBitsLen"] == 4096
        for t in g["tests"]:
            d = aes.CtrDrbg(b(t["entropyInput"]), b(t["nonce"]), b(t["persoString"]))
            steps = []
            for o in t["otherInput"]:
                if o["intendedUse"] == "reSeed":
                    d.reseed(b(o["entropyInput"]), b(o["additionalInput"]))
                    steps.append((0, o))
                elif g["predResistance"]:
                    d.reseed(b(o["entropyInput"]), b(o["additionalInput"]))
                    out = d.generate(512)
                    steps.append((2, o))
                else:
                    out = d.generate(512, b(o["additionalInput"]))
                    steps.append((1, o))
            assert out == b(t["returnedBits"])
            dcases.append((t["tcId"], steps, t))
    for tc, steps, t in dcases:
        lines.append(f"static const uint8_t d{tc}_ent0[] = {c_bytes(b(t['entropyInput']))};" + NL)
        lines.append(f"static const uint8_t d{tc}_perso[] = {c_bytes(b(t['persoString']))};" + NL)
        for k, (use, o) in enumerate(steps):
            lines.append(f"static const uint8_t d{tc}_e{k}[] = {c_bytes(b(o['entropyInput']))};" + NL)
            lines.append(f"static const uint8_t d{tc}_a{k}[] = {c_bytes(b(o['additionalInput']))};" + NL)
        lines.append(f"static const uint8_t d{tc}_ret[] = {c_bytes(b(t['returnedBits']))};" + NL)
    lines.append(f"#define NDRBG {len(dcases)}" + NL + "static const drbg_case DRBG[NDRBG] = {" + NL)
    for tc, steps, t in dcases:
        st = ", ".join(f"{{{use}, d{tc}_e{k}, d{tc}_a{k}}}" for k, (use, o) in enumerate(steps))
        lines.append(f"  {{{tc}, {len(steps)}, d{tc}_ent0, d{tc}_perso, d{tc}_ret, {{{st}}}}}," + NL)
    lines.append("};" + NL)
    return len(dcases)


def main():
    lines = ["// generated by gen_vectors.py from NIST CAVP gcmEncryptExtIV256 / gcmDecrypt256 and ACVP ctrDRBG" + NL,
             "#include <stdint.h>" + NL]
    ng = gcm_part(lines)
    nd = drbg_part(lines)
    open(os.path.join(HERE, "vectors.h"), "w", newline=NL).write("".join(lines))
    print(f"vectors.h: {ng} GCM cases, {nd} CTR_DRBG cases")


if __name__ == "__main__":
    main()
