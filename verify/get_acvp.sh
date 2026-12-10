#!/bin/bash
# Download the NIST ACVP ML-DSA, SLH-DSA, ML-KEM, AES-ECB, AES-GCM and ctrDRBG vectors (usnistgov/ACVP-Server,
# internalProjection.json) and the CAVP AES-GCM-256 files into verify/acvp/.
set -e
cd "$(dirname "$0")"; mkdir -p acvp
for n in ML-DSA-keyGen-FIPS204 ML-DSA-sigGen-FIPS204 ML-DSA-sigVer-FIPS204 \
         SLH-DSA-keyGen-FIPS205 SLH-DSA-sigGen-FIPS205 SLH-DSA-sigVer-FIPS205 \
         ML-KEM-keyGen-FIPS203 ML-KEM-encapDecap-FIPS203 \
         ACVP-AES-ECB-1.0 ACVP-AES-GCM-1.0 ctrDRBG-1.0; do
    curl -sSfL -o "acvp/$n.json" \
        "https://raw.githubusercontent.com/usnistgov/ACVP-Server/master/gen-val/json-files/$n/internalProjection.json"
done
# the ACVP AES-GCM sample has AES-128 only; the CAVP files have 7875 AES-256-GCM cases each way
curl -sSfL -o acvp/gcm.zip \
    "https://csrc.nist.gov/CSRC/media/Projects/Cryptographic-Algorithm-Validation-Program/documents/mac/gcmtestvectors.zip"
unzip -o -q -d acvp acvp/gcm.zip gcmEncryptExtIV256.rsp gcmDecrypt256.rsp
rm acvp/gcm.zip
ls -l acvp
