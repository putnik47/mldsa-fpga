# Make the ML-DSA-87 key pair of the secure boot ROM (fw/boot.c) with OpenSSL 3.5.
#   python boot_keygen.py [--force]
# Writes:
#   host/boot_keys/boot_sk.pem   the signing key; stays on this computer (.gitignore), signs every application
#   fw/boot_key.h                the public key for the ROM, built into the bitstream (committed)
#   host/boot_pk.pem             the same public key for OpenSSL (committed)
# The key id printed by the ROM is the first 8 bytes of SHAKE256(pk), in hex.
# A new key needs a new boot.hex (make -C fw boot.hex) and a new bitstream; images signed with the old key
# are then refused. Without this computer's boot_sk.pem nobody can sign for the committed bitstream: a clone
# of the repository makes its own key and builds its own bitstream.
import argparse
import hashlib
import os
import subprocess
import sys

HERE = os.path.dirname(os.path.abspath(__file__))
FW = os.path.join(HERE, "..", "fw")
KEYS = os.path.join(HERE, "boot_keys")
SPKI_87 = bytes.fromhex("30820a32300b060960864801650304031303820a2100")   # SubjectPublicKeyInfo prefix, ML-DSA-87


def openssl():
    for p in (os.environ.get("OPENSSL", ""), r"C:\Program Files\Git\clangarm64\bin\openssl.exe",
              r"C:\Program Files\Git\mingw64\bin\openssl.exe", "openssl"):
        if p and (p == "openssl" or os.path.exists(p)):
            return p


def public_key(sk_pem):
    der = subprocess.run([openssl(), "pkey", "-in", sk_pem, "-pubout", "-outform", "DER"],
                         check=True, capture_output=True).stdout
    if der[:len(SPKI_87)] != SPKI_87 or len(der) != len(SPKI_87) + 2592:
        sys.exit(f"{sk_pem} is not an ML-DSA-87 key")
    return der[len(SPKI_87):]


def key_id(pk):
    return hashlib.shake_256(pk).hexdigest(8)


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--force", action="store_true", help="replace an existing key")
    args = ap.parse_args()
    sk = os.path.join(KEYS, "boot_sk.pem")
    if os.path.exists(sk) and not args.force:
        sys.exit(f"{sk} exists; --force makes a new one (and every image must then be signed again)")
    os.makedirs(KEYS, exist_ok=True)
    subprocess.run([openssl(), "genpkey", "-algorithm", "ML-DSA-87", "-out", sk], check=True)
    pk = public_key(sk)
    kid = key_id(pk)
    rows = ",\n".join("    " + ",".join(f"0x{b:02x}" for b in pk[i:i + 16]) for i in range(0, len(pk), 16))
    with open(os.path.join(FW, "boot_key.h"), "w", newline="\n") as f:
        f.write("// ML-DSA-87 public key of the secure boot ROM (boot.c), made by host/boot_keygen.py.\n"
                "// The signing key is host/boot_keys/boot_sk.pem on the computer that made it, not in the repository.\n"
                f'#define BOOT_KEY_ID "{kid}"      // first 8 bytes of SHAKE256(pk)\n'
                f"static const uint8_t boot_pk[2592] = {{\n{rows}\n}};\n")
    subprocess.run([openssl(), "pkey", "-in", sk, "-pubout", "-out", os.path.join(HERE, "boot_pk.pem")], check=True)
    print(f"key id {kid}: {sk}, fw/boot_key.h, host/boot_pk.pem")


if __name__ == "__main__":
    main()
