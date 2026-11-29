#!/bin/bash
# Check a signature made by the board with the Python model and with OpenSSL 3.5 (independent code).
#   host/check_signature.sh <document>          (run from board/, after host/sign.ps1)
# OpenSSL checks:
#   1. openssl verifies <document>.sig with the board public key (pk.pem)
#   2. openssl derives the key from the same seed: its public key must equal the board public key
#   3. openssl signs the document deterministically: its signature must equal the board signature
set -e
doc="$1"
keys="$(dirname "$0")/keys"
py=python; command -v python >/dev/null || py=python3
"$py" -I "$(dirname "$0")/check_signature.py" "$doc" "$keys"

echo "--- OpenSSL $(openssl version | cut -d' ' -f2)"
if openssl pkeyutl -verify -pubin -inkey "$keys/pk.pem" -rawin -in "$doc" -sigfile "$doc.sig" >/dev/null; then
    echo "OK    openssl verifies the board signature with the board public key"
else
    echo "FAIL  openssl rejects the board signature"; exit 1
fi
openssl genpkey -algorithm ML-DSA-44 -pkeyopt hexseed:"$(cat "$keys/seed.hex")" -out "$keys/sk_openssl.pem" 2>/dev/null
openssl pkey -in "$keys/sk_openssl.pem" -pubout -outform DER -out "$keys/pk_openssl.der"
openssl pkey -pubin -in "$keys/pk.pem" -outform DER -out "$keys/pk_board.der"
if cmp -s "$keys/pk_board.der" "$keys/pk_openssl.der"; then
    echo "OK    openssl key from the same seed has the same public key"
else
    echo "FAIL  openssl public key differs"; exit 1
fi
openssl pkeyutl -sign -inkey "$keys/sk_openssl.pem" -rawin -in "$doc" -pkeyopt deterministic:1 -out "$keys/openssl.sig"
if cmp -s "$doc.sig" "$keys/openssl.sig"; then
    echo "OK    openssl deterministic signature = board signature, byte for byte"
else
    echo "FAIL  openssl signature differs"; exit 1
fi
