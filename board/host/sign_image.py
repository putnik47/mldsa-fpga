# Sign an application for the secure boot ROM (fw/boot.c) with OpenSSL 3.5 and check the signature with the
# Python model against the public key in the ROM (fw/boot_key.h).
#   python sign_image.py fw/app.bin fw/app.img [--version 1] [--key host/boot_keys/boot_sk.pem] [--any-key]
# Image: header (4 x u32 little-endian: magic "DSB1", version, load address 0x6000, length), the application,
# and the ML-DSA-87 signature of header || application (pure ML-DSA, context "mldsa-fpga secure boot").
# --any-key signs with a key that is not the ROM's (for the test that the ROM refuses it).
import argparse
import os
import re
import struct
import subprocess
import sys
import tempfile

HERE = os.path.dirname(os.path.abspath(__file__))
sys.path.insert(0, os.path.join(HERE, "..", "..", "verify"))
sys.path.insert(0, HERE)
import mldsa as m                       # noqa: E402
from boot_keygen import openssl, public_key, key_id   # noqa: E402

MAGIC, LOAD = 0x31425344, 0x6000
CTX = b"mldsa-fpga secure boot"


def rom_public_key():
    text = open(os.path.join(HERE, "..", "fw", "boot_key.h")).read()
    return bytes(int(x, 16) for x in re.findall(r"0x([0-9a-f]{2})", text.split("{", 1)[1]))


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("app")
    ap.add_argument("out")
    ap.add_argument("--version", type=int, default=1)
    ap.add_argument("--key", default=os.path.join(HERE, "boot_keys", "boot_sk.pem"))
    ap.add_argument("--any-key", action="store_true")
    args = ap.parse_args()
    if not os.path.exists(args.key):
        sys.exit(f"no signing key {args.key}: make one with host/boot_keygen.py (then rebuild boot.hex and the bitstream)")
    app = open(args.app, "rb").read()
    msg = struct.pack("<4I", MAGIC, args.version, LOAD, len(app)) + app
    with tempfile.TemporaryDirectory() as tmp:
        mf, sf = os.path.join(tmp, "msg.bin"), os.path.join(tmp, "sig.bin")
        open(mf, "wb").write(msg)
        subprocess.run([openssl(), "pkeyutl", "-sign", "-inkey", args.key, "-rawin", "-in", mf,
                        "-pkeyopt", "context-string:" + CTX.decode(), "-out", sf], check=True)
        sig = open(sf, "rb").read()
    rom_pk = rom_public_key()
    m.set_level(87)
    ok = m.verify(rom_pk, msg, sig, CTX)
    kid = key_id(public_key(args.key))
    if not ok and not args.any_key:
        sys.exit(f"the signature does not verify with the ROM key {key_id(rom_pk)} (signed with key {kid})")
    open(args.out, "wb").write(msg + sig)
    print(f"{args.out}: version {args.version}, {len(app)} bytes + ML-DSA-87 signature, key {kid}; "
          f"Python model with the ROM key {key_id(rom_pk)}: {'valid' if ok else 'INVALID'}")


if __name__ == "__main__":
    main()
