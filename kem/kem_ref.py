# ML-KEM arithmetic as the RTL does it (kem_poly.sv), checked against the FIPS 203 model in verify/mlkem.py.
#   python kem/kem_ref.py          # self-check; also writes kem_zetas.mem
import os
import sys

HERE = os.path.dirname(os.path.abspath(__file__))
sys.path.insert(0, os.path.join(HERE, "..", "verify"))
from mlkem import Q, N, ZETAS, GAMMAS, INV128, ntt, intt, multiply_ntts   # noqa: E402,F401

BARRETT_M = (1 << 25) // Q          # 10079


def barrett(x):
    """x < 2^25 -> x mod q: estimate, subtract, one conditional subtract (as in kem_poly.sv)."""
    assert 0 <= x < 1 << 25
    t = (x * BARRETT_M) >> 25
    r = x - t * Q
    assert 0 <= r < 2 * Q
    return r - Q if r >= Q else r


def write_rom(path=os.path.join(HERE, "kem_zetas.mem")):
    """256 x 12 bit: [0..127] zeta^BitRev7(i) for the NTT layers, [128..255] gamma_i for BaseCaseMultiply."""
    with open(path, "w", newline="\n") as f:
        for v in ZETAS + GAMMAS:
            f.write(f"{v:03x}\n")


def negacyclic_mul(a, b):
    h = [0] * (2 * N)
    for i, x in enumerate(a):
        for j, y in enumerate(b):
            h[i + j] += x * y
    return [(h[i] - h[i + N]) % Q for i in range(N)]


def selftest():
    import numpy as np
    x = np.arange(1 << 25, dtype=np.int64)          # every input the RTL can see
    r = x - ((x * BARRETT_M) >> 25) * Q
    assert r.min() >= 0 and r.max() < 2 * Q
    r = np.where(r >= Q, r - Q, r)
    assert np.array_equal(r, x % Q)
    assert 2 * (Q - 1) * (Q - 1) < 1 << 25            # largest sum of two products in BaseCaseMultiply
    assert (Q - 1) * (2 * Q - 1) < 1 << 25            # largest INTT product: (q - zeta) * (a + q - b)
    write_rom()
    print(f"kem_ref: Barrett (m = {BARRETT_M}) exact for every x < 2^25, operand bounds ok, kem_zetas.mem written")


if __name__ == "__main__":
    selftest()
