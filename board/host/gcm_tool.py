"""AES-256-GCM on the host for host/channel_demo.ps1, with the Python model verify/aes.py (checked against
the NIST CAVP and ACVP vectors by verify/acvp_check_aes.py). Windows PowerShell 5.1 has no AES-GCM.
  python gcm_tool.py enc <key hex> <iv hex> <aad text> <plaintext hex>   -> "<ct hex> <tag hex>"
  python gcm_tool.py dec <key hex> <iv hex> <aad text> <ct hex> <tag hex> -> "<pt hex>" or "FAIL" (exit 1)
"""
import os
import sys

sys.path.insert(0, os.path.join(os.path.dirname(os.path.abspath(__file__)), '..', '..', 'verify'))
import aes  # noqa: E402

op, key, iv, aad = sys.argv[1], bytes.fromhex(sys.argv[2]), bytes.fromhex(sys.argv[3]), sys.argv[4].encode()
if op == 'enc':
    ct, tag = aes.gcm_encrypt(key, iv, bytes.fromhex(sys.argv[5]), aad)
    print(ct.hex(), tag.hex())
else:
    pt = aes.gcm_decrypt(key, iv, bytes.fromhex(sys.argv[5]), aad, bytes.fromhex(sys.argv[6]))
    print('FAIL' if pt is None else pt.hex())
    sys.exit(pt is None)
