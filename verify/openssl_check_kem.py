# Cross-check the Python ML-KEM-768 model with OpenSSL 3.5 (an independent implementation).
#   python verify/openssl_check_kem.py [cases]          # OPENSSL=<path> if openssl is not on PATH
# For each random 64-byte seed d || z:
#   - OpenSSL's public key from the seed equals the model's ek;
#   - OpenSSL encapsulates, the model decapsulates: same shared secret;
#   - the model encapsulates, OpenSSL decapsulates: same shared secret;
#   - one byte of the ciphertext flipped: OpenSSL and the model give the same implicit-rejection key.
import os
import random
import shutil
import subprocess
import sys
import tempfile

sys.path.insert(0, os.path.dirname(__file__))
import mlkem as m   # noqa: E402

PS = "ML-KEM-768"
EK_LEN, _, CT_LEN = m.sizes(PS)
OPENSSL = os.environ.get("OPENSSL") or shutil.which("openssl") or r"C:\Program Files\Git\clangarm64\bin\openssl.exe"


def ossl(*args):
    subprocess.run([OPENSSL, *args], check=True, capture_output=True)


def main():
    cases = int(sys.argv[1]) if len(sys.argv) > 1 else 20
    ver = subprocess.run([OPENSSL, "version"], capture_output=True, text=True, check=True).stdout.strip()
    rng = random.Random(2026)
    fails = 0
    with tempfile.TemporaryDirectory() as tmp:
        def p(name):
            return os.path.join(tmp, name)

        def rd(name):
            with open(p(name), "rb") as f:
                return f.read()

        def wr(name, data):
            with open(p(name), "wb") as f:
                f.write(data)

        for n in range(cases):
            seed = rng.randbytes(64)
            ek, dk = m.keygen(PS, seed)
            ossl("genpkey", "-algorithm", PS, "-pkeyopt", "hexseed:" + seed.hex(), "-out", p("k.pem"))
            ossl("pkey", "-in", p("k.pem"), "-pubout", "-out", p("pub.pem"))
            ossl("pkey", "-in", p("k.pem"), "-pubout", "-outform", "DER", "-out", p("pub.der"))
            ok_ek = rd("pub.der")[-EK_LEN:] == ek

            ossl("pkeyutl", "-encap", "-pubin", "-inkey", p("pub.pem"), "-out", p("ct1"), "-secret", p("ss1"))
            ok_dec = m.decaps(PS, dk, rd("ct1")) == rd("ss1")

            key, c = m.encaps(PS, ek, rng.randbytes(32))
            wr("ct2", c)
            ossl("pkeyutl", "-decap", "-inkey", p("k.pem"), "-in", p("ct2"), "-secret", p("ss2"))
            ok_enc = rd("ss2") == key

            bad = bytearray(c)
            bad[rng.randrange(CT_LEN)] ^= 1 << rng.randrange(8)
            wr("ct3", bytes(bad))
            ossl("pkeyutl", "-decap", "-inkey", p("k.pem"), "-in", p("ct3"), "-secret", p("ss3"))
            rej = m.decaps(PS, dk, bytes(bad))
            ok_rej = rd("ss3") == rej and rej == m.J(dk[-32:] + bytes(bad)) and rej != key

            if not (ok_ek and ok_dec and ok_enc and ok_rej):
                fails += 1
                print(f"FAIL case {n}: ek {ok_ek}, OpenSSL encap -> model decap {ok_dec}, "
                      f"model encap -> OpenSSL decap {ok_enc}, implicit rejection {ok_rej}")
    print(f"{PS} vs {ver}: {cases} keys, each: ek, both directions of encap/decap, modified ciphertext "
          f"| failures: {fails}")
    sys.exit(1 if fails else 0)


if __name__ == "__main__":
    main()
