# Make the key pairs of the secure boot ROM (fw/boot.c) with OpenSSL 3.5: ML-DSA-87 and SLH-DSA-SHAKE-256s.
#   python boot_keygen.py [--force]
# Makes only the keys that do not exist yet (--force: both anew), then writes the public keys:
#   host/boot_keys/boot_sk.pem, boot_slh_sk.pem   signing keys; stay on this computer (.gitignore)
#   fw/boot_key.h                                  both public keys for the ROM, built into the bitstream (committed)
#   host/boot_pk.pem, host/boot_slh_pk.pem         the same public keys for OpenSSL (committed)
# A key id is the first 8 bytes of SHAKE256(pk), in hex; the ROM prints both.
# A new key needs a new boot.hex (make -C fw boot.hex) and a new bitstream; images signed with the old key
# are then refused. Without this computer's signing keys nobody can sign for the committed bitstream: a
# clone of the repository makes its own keys and builds its own bitstream.
import argparse
import hashlib
import os
import subprocess
import sys

HERE = os.path.dirname(os.path.abspath(__file__))
FW = os.path.join(HERE, "..", "fw")
KEYS = os.path.join(HERE, "boot_keys")
# algorithm, signing key, public key file, public key length
ML = ("ML-DSA-87", os.path.join(KEYS, "boot_sk.pem"), os.path.join(HERE, "boot_pk.pem"), 2592)
SLH = ("SLH-DSA-SHAKE-256s", os.path.join(KEYS, "boot_slh_sk.pem"), os.path.join(HERE, "boot_slh_pk.pem"), 64)


def openssl():
    for p in (os.environ.get("OPENSSL", ""), r"C:\Program Files\Git\clangarm64\bin\openssl.exe",
              r"C:\Program Files\Git\mingw64\bin\openssl.exe", "openssl"):
        if p and (p == "openssl" or os.path.exists(p)):
            return p


def public_key(sk_pem, n=2592):
    """raw public key of an OpenSSL key file: the end of its SubjectPublicKeyInfo"""
    der = subprocess.run([openssl(), "pkey", "-in", sk_pem, "-pubout", "-outform", "DER"],
                         check=True, capture_output=True).stdout
    # SEQUENCE { SEQUENCE { OID }, BIT STRING 00 || pk }: the key is the last n bytes after the 00
    if der[-n - 1] != 0 or len(der) > n + 24:
        sys.exit(f"{sk_pem}: not a key with a {n}-byte public key")
    return der[-n:]


def key_id(pk):
    return hashlib.shake_256(pk).hexdigest(8)


def c_array(name, pk):
    rows = ",\n".join("    " + ",".join(f"0x{b:02x}" for b in pk[i:i + 16]) for i in range(0, len(pk), 16))
    return f"static const uint8_t {name}[{len(pk)}] = {{\n{rows}\n}};\n"


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--force", action="store_true", help="replace the existing keys")
    args = ap.parse_args()
    os.makedirs(KEYS, exist_ok=True)
    pks = []
    for alg, sk, pub, n in (ML, SLH):
        if args.force or not os.path.exists(sk):
            subprocess.run([openssl(), "genpkey", "-algorithm", alg, "-out", sk], check=True)
            print(f"new {alg} key: {sk}")
        subprocess.run([openssl(), "pkey", "-in", sk, "-pubout", "-out", pub], check=True)
        pks.append(public_key(sk, n))
    with open(os.path.join(FW, "boot_key.h"), "w", newline="\n") as f:
        f.write("// Public keys of the secure boot ROM (boot.c): ML-DSA-87 and SLH-DSA-SHAKE-256s, made by host/boot_keygen.py.\n"
                "// The signing keys are in host/boot_keys/ on the computer that made them, not in the repository.\n"
                f'#define BOOT_KEY_ID     "{key_id(pks[0])}"      // first 8 bytes of SHAKE256(pk), ML-DSA-87\n'
                f'#define BOOT_SLH_KEY_ID "{key_id(pks[1])}"      // the same for SLH-DSA-SHAKE-256s\n'
                + c_array("boot_pk", pks[0]) + c_array("boot_slh_pk", pks[1]))
    print(f"ML-DSA-87 key id {key_id(pks[0])}, SLH-DSA-SHAKE-256s key id {key_id(pks[1])}: fw/boot_key.h")


if __name__ == "__main__":
    main()
