# Sign an application for the secure boot ROM (fw/boot.c) with OpenSSL 3.5, with both keys of the ROM, and check
# both signatures with the Python models against the public keys in the ROM (fw/boot_key.h).
#   python sign_image.py fw/app.bin fw/app.img [--version 1] [--key ...] [--slh-key ...] [--any-key]
# Image: header (4 x u32 little-endian: magic "DSB2", version, load address 0x6000, length), the application,
# the ML-DSA-87 signature and the SLH-DSA-SHAKE-256s signature, both of header || application (pure, with
# the context "mldsa-fpga secure boot"). The ROM starts the application only if both are valid.
# --any-key allows keys that are not the ROM's (for the tests that the ROM refuses them).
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
import slhdsa as s                      # noqa: E402
from boot_keygen import openssl, public_key, key_id, ML, SLH   # noqa: E402

MAGIC, LOAD = 0x32425344, 0x6000        # "DSB2"
CTX = b"mldsa-fpga secure boot"


def rom_public_keys():
    text = open(os.path.join(HERE, "..", "fw", "boot_key.h")).read()
    keys = []
    for name in ("boot_pk", "boot_slh_pk"):
        body = re.search(name + r"\[\d+\] = \{(.*?)\};", text, re.S).group(1)
        keys.append(bytes(int(x, 16) for x in re.findall(r"0x([0-9a-f]{2})", body)))
    return keys


def openssl_sign(key, msg):
    with tempfile.TemporaryDirectory() as tmp:
        mf, sf = os.path.join(tmp, "msg.bin"), os.path.join(tmp, "sig.bin")
        open(mf, "wb").write(msg)
        subprocess.run([openssl(), "pkeyutl", "-sign", "-inkey", key, "-rawin", "-in", mf,
                        "-pkeyopt", "context-string:" + CTX.decode(), "-out", sf], check=True)
        return open(sf, "rb").read()


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("app")
    ap.add_argument("out")
    ap.add_argument("--version", type=int, default=1)
    ap.add_argument("--key", default=ML[1], help="ML-DSA-87 signing key")
    ap.add_argument("--slh-key", default=SLH[1], help="SLH-DSA-SHAKE-256s signing key")
    ap.add_argument("--any-key", action="store_true")
    args = ap.parse_args()
    for k in (args.key, args.slh_key):
        if not os.path.exists(k):
            sys.exit(f"no signing key {k}: make the keys with host/boot_keygen.py (then rebuild boot.hex and the bitstream)")
    app = open(args.app, "rb").read()
    msg = struct.pack("<4I", MAGIC, args.version, LOAD, len(app)) + app
    sig_ml, sig_slh = openssl_sign(args.key, msg), openssl_sign(args.slh_key, msg)
    rom_ml, rom_slh = rom_public_keys()
    m.set_level(87)
    s.set_params("SLH-DSA-SHAKE-256s")
    ok_ml, ok_slh = m.verify(rom_ml, msg, sig_ml, CTX), s.verify(rom_slh, msg, sig_slh, CTX)
    kid_ml, kid_slh = key_id(public_key(args.key, 2592)), key_id(public_key(args.slh_key, 64))
    if not (ok_ml and ok_slh) and not args.any_key:
        sys.exit(f"a signature does not verify with the ROM keys (ML-DSA-87: {ok_ml}, SLH-DSA: {ok_slh})")
    open(args.out, "wb").write(msg + sig_ml + sig_slh)
    v = lambda ok: "valid" if ok else "INVALID"
    print(f"{args.out}: version {args.version}, {len(app)} bytes + ML-DSA-87 (key {kid_ml}, {v(ok_ml)}) + "
          f"SLH-DSA-SHAKE-256s (key {kid_slh}, {v(ok_slh)}) signatures, checked with the Python models and the ROM keys")


if __name__ == "__main__":
    main()
