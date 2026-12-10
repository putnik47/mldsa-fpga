# ML-DSA (FIPS 204) in plain Python: KeyGen, Sign, Verify for ML-DSA-44, 65 and 87.
# Written from the standard as the reference for the hardware and firmware. The parameter set is module state:
# set_level(44 | 65 | 87), ML-DSA-44 by default.
# Algorithm numbers refer to FIPS 204 (August 2024).
import hashlib
import os
import sys

sys.path.insert(0, os.path.join(os.path.dirname(__file__), "..", "ntt"))
from mldsa_ref import Q, N, ntt, intt   # noqa: E402  (Algorithms 41, 42)

D = 13
# Table 1: (tau, lambda, gamma1, gamma2, k, l, eta, omega)
PARAMS = {
    44: (39, 128, 1 << 17, (Q - 1) // 88, 4, 4, 2, 80),
    65: (49, 192, 1 << 19, (Q - 1) // 32, 6, 5, 4, 55),
    87: (60, 256, 1 << 19, (Q - 1) // 32, 8, 7, 2, 75),
}


def set_level(level):
    """Select ML-DSA-44, 65 or 87 for all functions of this module."""
    global LEVEL, TAU, LAMBDA, GAMMA1, GAMMA2, K, L, ETA, BETA, OMEGA, CT_LEN, W1_MAX, Z_BYTES
    LEVEL = level
    TAU, LAMBDA, GAMMA1, GAMMA2, K, L, ETA, OMEGA = PARAMS[level]
    BETA = TAU * ETA
    CT_LEN = LAMBDA // 4                        # c~ length in bytes
    W1_MAX = (Q - 1) // (2 * GAMMA2) - 1        # 43 or 15
    Z_BYTES = N * (1 + (GAMMA1 - 1).bit_length()) // 8   # 576 or 640


def sizes():
    """(public key, secret key, signature) lengths in bytes for the current level."""
    eb = N * (2 * ETA).bit_length() // 8
    return (32 + K * N * T1_BITS // 8, 128 + (K + L) * eb + K * N * D // 8, CT_LEN + L * Z_BYTES + OMEGA + K)


def H(data, n):                 # SHAKE256
    return hashlib.shake_256(data).digest(n)


class Shake:
    """Incremental XOF reader (hashlib has no streaming squeeze, so re-squeeze larger chunks)."""
    def __init__(self, fn, data):
        self.fn, self.data, self.buf, self.pos = fn, data, b"", 0

    def read(self, n):
        while self.pos + n > len(self.buf):
            self.buf = self.fn(self.data).digest(max(2 * len(self.buf), 1024))
        out = self.buf[self.pos:self.pos + n]
        self.pos += n
        return out


# ---------------- bit packing (Algorithms 16-21) ----------------
def bitlen(x):
    return x.bit_length()


def simple_bit_pack(w, b):
    bits = bitlen(b)
    v = 0
    for i, c in enumerate(w):
        assert 0 <= c <= b
        v |= c << (i * bits)
    return v.to_bytes(N * bits // 8, "little")


def simple_bit_unpack(data, b):
    bits = bitlen(b)
    v = int.from_bytes(data, "little")
    return [(v >> (i * bits)) & ((1 << bits) - 1) for i in range(N)]


def bit_pack(w, a, b):
    return simple_bit_pack([b - c for c in w], a + b)


def bit_unpack(data, a, b):
    return [b - c for c in simple_bit_unpack(data, a + b)]


def hint_bit_pack(h):
    y = bytearray(OMEGA + K)
    idx = 0
    for i in range(K):
        for j in range(N):
            if h[i][j]:
                y[idx] = j
                idx += 1
        y[OMEGA + i] = idx
    return bytes(y)


def hint_bit_unpack(y):
    h = [[0] * N for _ in range(K)]
    idx = 0
    for i in range(K):
        if y[OMEGA + i] < idx or y[OMEGA + i] > OMEGA:
            return None
        first = idx
        while idx < y[OMEGA + i]:
            if idx > first and y[idx - 1] >= y[idx]:
                return None
            h[i][y[idx]] = 1
            idx += 1
    if any(y[i] != 0 for i in range(idx, OMEGA)):
        return None
    return h


# ---------------- key and signature encoding (Algorithms 22-28) ----------------
T1_BITS = bitlen(Q - 1) - D              # 10


def pk_encode(rho, t1):
    return rho + b"".join(simple_bit_pack(p, (1 << T1_BITS) - 1) for p in t1)


def pk_decode(pk):
    rho, rest = pk[:32], pk[32:]
    n = N * T1_BITS // 8
    return rho, [simple_bit_unpack(rest[i * n:(i + 1) * n], (1 << T1_BITS) - 1) for i in range(K)]


def sk_encode(rho, key, tr, s1, s2, t0):
    return (rho + key + tr
            + b"".join(bit_pack(p, ETA, ETA) for p in s1)
            + b"".join(bit_pack(p, ETA, ETA) for p in s2)
            + b"".join(bit_pack(p, (1 << (D - 1)) - 1, 1 << (D - 1)) for p in t0))


def sk_decode(sk):
    rho, key, tr = sk[:32], sk[32:64], sk[64:128]
    off = 128
    ne = N * bitlen(2 * ETA) // 8
    s1 = [bit_unpack(sk[off + i * ne: off + (i + 1) * ne], ETA, ETA) for i in range(L)]
    off += L * ne
    s2 = [bit_unpack(sk[off + i * ne: off + (i + 1) * ne], ETA, ETA) for i in range(K)]
    off += K * ne
    nt = N * D // 8
    t0 = [bit_unpack(sk[off + i * nt: off + (i + 1) * nt], (1 << (D - 1)) - 1, 1 << (D - 1)) for i in range(K)]
    return rho, key, tr, s1, s2, t0


def sig_encode(ct, z, h):
    return ct + b"".join(bit_pack(p, GAMMA1 - 1, GAMMA1) for p in z) + hint_bit_pack(h)


def sig_decode(sig):
    ct = sig[:CT_LEN]
    off = CT_LEN
    z = [bit_unpack(sig[off + i * Z_BYTES: off + (i + 1) * Z_BYTES], GAMMA1 - 1, GAMMA1) for i in range(L)]
    off += L * Z_BYTES
    return ct, z, hint_bit_unpack(sig[off:off + OMEGA + K])


def w1_encode(w1):
    return b"".join(simple_bit_pack(p, W1_MAX) for p in w1)


# ---------------- sampling (Algorithms 29-34) ----------------
def sample_in_ball(rho):
    c = [0] * N
    xof = Shake(hashlib.shake_256, rho)
    s = int.from_bytes(xof.read(8), "little")
    for i in range(N - TAU, N):
        while True:
            j = xof.read(1)[0]
            if j <= i:
                break
        c[i] = c[j]
        c[j] = Q - 1 if (s >> (i + TAU - N)) & 1 else 1
    return c


def rej_ntt_poly(seed):
    xof = Shake(hashlib.shake_128, seed)
    a = []
    while len(a) < N:
        b0, b1, b2 = xof.read(3)
        z = ((b2 & 0x7F) << 16) | (b1 << 8) | b0
        if z < Q:
            a.append(z)
    return a


def rej_bounded_poly(seed):
    xof = Shake(hashlib.shake_256, seed)
    a = []
    while len(a) < N:
        z = xof.read(1)[0]
        for b in (z & 15, z >> 4):
            if len(a) == N:
                break
            if ETA == 2 and b < 15:
                a.append((2 - b % 5) % Q)
            elif ETA == 4 and b < 9:
                a.append((4 - b) % Q)
    return a


def expand_a(rho):
    return [[rej_ntt_poly(rho + bytes([s, r])) for s in range(L)] for r in range(K)]


def expand_s(rho):
    s1 = [rej_bounded_poly(rho + r.to_bytes(2, "little")) for r in range(L)]
    s2 = [rej_bounded_poly(rho + (r + L).to_bytes(2, "little")) for r in range(K)]
    return s1, s2


def expand_mask(rho, mu):
    c = 1 + bitlen(GAMMA1 - 1)
    return [[x % Q for x in bit_unpack(H(rho + (mu + r).to_bytes(2, "little"), 32 * c), GAMMA1 - 1, GAMMA1)]
            for r in range(L)]


# ---------------- rounding and hints (Algorithms 35-40) ----------------
def mod_pm(r, a):
    r %= a
    return r - a if r > a // 2 else r


def power2round(r):
    r %= Q
    r0 = mod_pm(r, 1 << D)
    return (r - r0) >> D, r0


def decompose(r):
    r %= Q
    r0 = mod_pm(r, 2 * GAMMA2)
    if r - r0 == Q - 1:
        return 0, r0 - 1
    return (r - r0) // (2 * GAMMA2), r0


def high_bits(r):
    return decompose(r)[0]


def low_bits(r):
    return decompose(r)[1]


def make_hint(z, r):
    return int(high_bits(r) != high_bits(r + z))


def use_hint(h, r):
    m = (Q - 1) // (2 * GAMMA2)
    r1, r0 = decompose(r)
    if h and r0 > 0:
        return (r1 + 1) % m
    if h and r0 <= 0:
        return (r1 - 1) % m
    return r1


def inf_norm(polys):
    return max(abs(mod_pm(c, Q)) for p in polys for c in p)


# ---------------- polynomial vector helpers ----------------
def padd(a, b):
    return [(x + y) % Q for x, y in zip(a, b)]


def psub(a, b):
    return [(x - y) % Q for x, y in zip(a, b)]


def pmul(a, b):                 # pointwise, NTT domain
    return [x * y % Q for x, y in zip(a, b)]


def mat_vec(a_hat, v_hat):
    out = []
    for r in range(K):
        acc = [0] * N
        for s in range(L):
            acc = padd(acc, pmul(a_hat[r][s], v_hat[s]))
        out.append(acc)
    return out


# ---------------- internal algorithms (6, 7, 8) ----------------
def keygen_internal(xi):
    seed = H(xi + bytes([K, L]), 128)
    rho, rho_p, key = seed[:32], seed[32:96], seed[96:]
    a_hat = expand_a(rho)
    s1, s2 = expand_s(rho_p)
    t = [padd(intt(p), q) for p, q in zip(mat_vec(a_hat, [ntt(p) for p in s1]), s2)]
    t1, t0 = [], []
    for p in t:
        pr = [power2round(c) for c in p]
        t1.append([x for x, _ in pr])
        t0.append([y % Q for _, y in pr])
    pk = pk_encode(rho, t1)
    tr = H(pk, 64)
    sk = sk_encode(rho, key, tr, _centered(s1), _centered(s2), _centered(t0))
    return pk, sk


def _centered(polys):
    return [[mod_pm(c, Q) for c in p] for p in polys]


def sign_internal(sk, msg, rnd):
    rho, key, tr, s1, s2, t0 = sk_decode(sk)
    s1_hat = [ntt([c % Q for c in p]) for p in s1]
    s2_hat = [ntt([c % Q for c in p]) for p in s2]
    t0_hat = [ntt([c % Q for c in p]) for p in t0]
    a_hat = expand_a(rho)
    mu = H(tr + msg, 64)
    rho_pp = H(key + rnd + mu, 64)
    kappa = 0
    while True:
        y = expand_mask(rho_pp, kappa)
        w = [intt(p) for p in mat_vec(a_hat, [ntt(p) for p in y])]
        w1 = [[high_bits(c) for c in p] for p in w]
        ct = H(mu + w1_encode(w1), CT_LEN)
        c_hat = ntt(sample_in_ball(ct))
        cs1 = [intt(pmul(c_hat, p)) for p in s1_hat]
        cs2 = [intt(pmul(c_hat, p)) for p in s2_hat]
        z = [padd(a, b) for a, b in zip(y, cs1)]
        r0 = [[low_bits(c) for c in psub(a, b)] for a, b in zip(w, cs2)]
        kappa += L
        if inf_norm(z) >= GAMMA1 - BETA or max(abs(c) for p in r0 for c in p) >= GAMMA2 - BETA:
            continue
        ct0 = [intt(pmul(c_hat, p)) for p in t0_hat]
        h = [[make_hint((-a) % Q, (b - c + a) % Q) for a, b, c in zip(pa, pw, pc)]
             for pa, pw, pc in zip(ct0, w, cs2)]
        if inf_norm(ct0) >= GAMMA2 or sum(map(sum, h)) > OMEGA:
            continue
        return sig_encode(ct, _centered(z), h)


def verify_internal(pk, msg, sig):
    rho, t1 = pk_decode(pk)
    ct, z, h = sig_decode(sig)
    if h is None:
        return False
    if inf_norm(z) >= GAMMA1 - BETA:
        return False
    a_hat = expand_a(rho)
    tr = H(pk, 64)
    mu = H(tr + msg, 64)
    c_hat = ntt(sample_in_ball(ct))
    az = mat_vec(a_hat, [ntt([c % Q for c in p]) for p in z])
    ct1 = [pmul(c_hat, ntt([(c << D) % Q for c in p])) for p in t1]
    w_approx = [intt(psub(a, b)) for a, b in zip(az, ct1)]
    w1 = [[use_hint(hb, c) for hb, c in zip(ph, pw)] for ph, pw in zip(h, w_approx)]
    return ct == H(mu + w1_encode(w1), CT_LEN)


# ---------------- external interface (Algorithms 1-3, pure ML-DSA) ----------------
def keygen(xi=None):
    return keygen_internal(xi if xi is not None else os.urandom(32))


def _mprime(msg, ctx):
    assert len(ctx) <= 255
    return bytes([0, len(ctx)]) + ctx + msg


def sign(sk, msg, ctx=b"", rnd=None):
    return sign_internal(sk, _mprime(msg, ctx), rnd if rnd is not None else os.urandom(32))


def verify(pk, msg, sig, ctx=b""):
    if len(ctx) > 255 or len(sig) != sizes()[2]:
        return False
    return verify_internal(pk, _mprime(msg, ctx), sig)


set_level(44)

if __name__ == "__main__":
    SIZES = {44: (1312, 2560, 2420), 65: (1952, 4032, 3309), 87: (2592, 4896, 4627)}   # FIPS 204 Table 2
    for lv in (44, 65, 87):
        set_level(lv)
        assert sizes() == SIZES[lv], (lv, sizes())
        pk, sk = keygen(bytes(32))
        sig = sign(sk, b"abc", rnd=bytes(32))
        assert (len(pk), len(sk), len(sig)) == SIZES[lv], (lv, len(pk), len(sk), len(sig))
        assert verify(pk, b"abc", sig)
        assert not verify(pk, b"abd", sig)
        bad = bytearray(sig)
        bad[100] ^= 1
        assert not verify(pk, b"abc", bytes(bad))
        print(f"ML-DSA-{lv} model: keygen/sign/verify round trip OK, sizes", len(pk), len(sk), len(sig))
