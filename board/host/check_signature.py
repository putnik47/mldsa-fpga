# Check a signature made by the board (host/sign.ps1) with the Python model and write the OpenSSL key files.
#   python3 check_signature.py <document> [<keys dir>] [44|65|87]
# Checks: pk = KeyGen(seed); Verify(pk, document, signature) accepts; the deterministic Sign of the
# Python model gives the same signature byte for byte; a document with one bit changed is rejected.
# Writes <keys>/pk.pem (SubjectPublicKeyInfo, id-ml-dsa-44) for OpenSSL, see check_signature.sh; for ML-DSA-65
# and 87 the files are pk_65.bin, <document>.sig65, pk_65.pem (and _87).
import base64
import os
import sys

HERE = os.path.dirname(os.path.realpath(__file__))
sys.path.insert(0, os.path.join(HERE, "..", "..", "verify"))
import mldsa as m   # noqa: E402

doc_path = sys.argv[1]
keys = sys.argv[2] if len(sys.argv) > 2 else os.path.join(HERE, "keys")
level = int(sys.argv[3]) if len(sys.argv) > 3 else 44
m.set_level(level)
sfx = "" if level == 44 else f"_{level}"
doc = open(doc_path, "rb").read()
sig = open(doc_path + (".sig" if level == 44 else f".sig{level}"), "rb").read()
pk = open(os.path.join(keys, f"pk{sfx}.bin"), "rb").read()
seed = open(os.path.join(keys, "seed.bin"), "rb").read()

pk_ref, sk_ref = m.keygen(seed)
bad = bytearray(doc or b"\0")
bad[0] ^= 1
checks = [
    ("public key from the board = Python KeyGen(seed)", pk == pk_ref),
    ("Python Verify accepts the board signature", m.verify(pk, doc, sig)),
    ("board signature = Python deterministic Sign, byte for byte", sig == m.sign(sk_ref, doc, rnd=bytes(32))),
    ("Python Verify rejects the document with one bit changed", not m.verify(pk, bytes(bad), sig)),
]
for text, ok in checks:
    print(("OK    " if ok else "FAIL  ") + text)

# SubjectPublicKeyInfo: SEQUENCE { SEQUENCE { OID 2.16.840.1.101.3.4.3.17 / 18 / 19 }, BIT STRING pk }
alg = bytes.fromhex("300b06096086480165030403") + bytes([{44: 0x11, 65: 0x12, 87: 0x13}[level]])
bits = b"\x03\x82" + (len(pk) + 1).to_bytes(2, "big") + b"\x00" + pk
der = b"\x30\x82" + (len(alg) + len(bits)).to_bytes(2, "big") + alg + bits
if level == 44:
    assert der[:4] == bytes.fromhex("30820532")
pem = "-----BEGIN PUBLIC KEY-----\n" + "\n".join(
    base64.b64encode(der).decode()[i:i + 64] for i in range(0, len(base64.b64encode(der)), 64)) + "\n-----END PUBLIC KEY-----\n"
open(os.path.join(keys, f"pk{sfx}.pem"), "w", newline="\n").write(pem)
open(os.path.join(keys, "seed.hex"), "w", newline="\n").write(seed.hex())
print("wrote", os.path.join(keys, f"pk{sfx}.pem"))
sys.exit(0 if all(ok for _, ok in checks) else 1)
