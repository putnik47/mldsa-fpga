#!/bin/bash
# Download the NIST ACVP ML-DSA and ML-KEM vectors (usnistgov/ACVP-Server, internalProjection.json) into verify/acvp/.
set -e
cd "$(dirname "$0")"; mkdir -p acvp
for n in ML-DSA-keyGen-FIPS204 ML-DSA-sigGen-FIPS204 ML-DSA-sigVer-FIPS204 \
         ML-KEM-keyGen-FIPS203 ML-KEM-encapDecap-FIPS203; do
    curl -sSfL -o "acvp/$n.json" \
        "https://raw.githubusercontent.com/usnistgov/ACVP-Server/master/gen-val/json-files/$n/internalProjection.json"
done
ls -l acvp
