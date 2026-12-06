# ML-KEM (FIPS 203) in plain Python: KeyGen, Encaps, Decaps and the input checks.
# Written from the standard as the reference for the hardware/firmware. The hardware target is ML-KEM-768;
# the model takes any of the three parameter sets so the NIST vectors for all of them can check it.
# Algorithm numbers refer to FIPS 203 (August 2024).
import hashlib

Q = 3329
N = 256
ZETA = 17                       # primitive 256th root of unity mod q

# Table 2: k, eta1, eta2, du, dv
PARAMS = {
    "ML-KEM-512":  (2, 3, 2, 10, 4),
    "ML-KEM-768":  (3, 2, 2, 10, 4),
    "ML-KEM-1024": (4, 2, 2, 11, 5),
}


# ---------------- hash functions (section 4.1) ----------------
def H(s):
    return hashlib.sha3_256(s).digest()


def J(s):
    return hashlib.shake_256(s).digest(32)


def G(c):
    d = hashlib.sha3_512(c).digest()
    return d[:32], d[32:]


def PRF(eta, s, b):
    return hashlib.shake_256(s + bytes([b])).digest(64 * eta)


# ---------------- conversion and compression (section 4.2.1) ----------------
def compress(d, x):             # round(2^d / q * x) mod 2^d; q is odd, so no ties
    return ((x << (d + 1)) + Q) // (2 * Q) & ((1 << d) - 1)


def decompress(d, y):           # round(q / 2^d * y); ties round up
    return (Q * y + (1 << (d - 1))) >> d


def byte_encode(d, f):          # Algorithm 5
    v = 0
    for i, a in enumerate(f):
        assert 0 <= a < (1 << d if d < 12 else Q)
        v |= a << (i * d)
    return v.to_bytes(32 * d, "little")


def byte_decode(d, b):          # Algorithm 6; for d = 12 the result is reduced mod q
    assert len(b) == 32 * d
    v = int.from_bytes(b, "little")
    m = (1 << d) if d < 12 else Q
    return [((v >> (i * d)) & ((1 << d) - 1)) % m for i in range(N)]


# ---------------- sampling (section 4.2.2) ----------------
def sample_ntt(b):              # Algorithm 7: SHAKE128 stream, 3 bytes -> two 12-bit candidates
    assert len(b) == 34
    x = hashlib.shake_128(b).digest(3 * 280)    # 840 bytes: more than enough except with negligible probability
    a, pos = [], 0
    while len(a) < N:
        if pos + 3 > len(x):
            x = hashlib.shake_128(b).digest(2 * len(x))
        c0, c1, c2 = x[pos], x[pos + 1], x[pos + 2]
        pos += 3
        d1 = c0 + 256 * (c1 % 16)
        d2 = c1 // 16 + 16 * c2
        if d1 < Q:
            a.append(d1)
        if d2 < Q and len(a) < N:
            a.append(d2)
    return a


def sample_cbd(eta, b):         # Algorithm 8
    assert len(b) == 64 * eta
    bits = int.from_bytes(b, "little")
    f = []
    for i in range(N):
        w = bits >> (2 * i * eta)
        x = sum((w >> j) & 1 for j in range(eta))
        y = sum((w >> (eta + j)) & 1 for j in range(eta))
        f.append((x - y) % Q)
    return f


# ---------------- NTT (section 4.3) ----------------
def brv7(i):
    return int(f"{i:07b}"[::-1], 2)


ZETAS = [pow(ZETA, brv7(i), Q) for i in range(128)]               # zeta^BitRev7(i)
GAMMAS = [pow(ZETA, 2 * brv7(i) + 1, Q) for i in range(128)]      # zeta^(2 BitRev7(i) + 1)
INV128 = pow(128, -1, Q)                                         # 3303


def ntt(f):                     # Algorithm 9
    f = list(f)
    i = 1
    length = 128
    while length >= 2:
        for start in range(0, N, 2 * length):
            z = ZETAS[i]
            i += 1
            for j in range(start, start + length):
                t = z * f[j + length] % Q
                f[j + length] = (f[j] - t) % Q
                f[j] = (f[j] + t) % Q
        length //= 2
    return f


def intt(f):                    # Algorithm 10
    f = list(f)
    i = 127
    length = 2
    while length <= 128:
        for start in range(0, N, 2 * length):
            z = ZETAS[i]
            i -= 1
            for j in range(start, start + length):
                t = f[j]
                f[j] = (t + f[j + length]) % Q
                f[j + length] = z * (f[j + length] - t) % Q
        length *= 2
    return [a * INV128 % Q for a in f]


def multiply_ntts(f, g):        # Algorithms 11 and 12
    h = [0] * N
    for i in range(128):
        a0, a1, b0, b1 = f[2 * i], f[2 * i + 1], g[2 * i], g[2 * i + 1]
        h[2 * i] = (a0 * b0 + a1 * b1 * GAMMAS[i]) % Q
        h[2 * i + 1] = (a0 * b1 + a1 * b0) % Q
    return h


def add(f, g):
    return [(a + b) % Q for a, b in zip(f, g)]


def sub(f, g):
    return [(a - b) % Q for a, b in zip(f, g)]


def dot(fs, gs):                # sum of NTT-domain products
    acc = [0] * N
    for f, g in zip(fs, gs):
        acc = add(acc, multiply_ntts(f, g))
    return acc


# ---------------- K-PKE (section 5) ----------------
def expand_a(k, rho):           # A_hat[i][j] = SampleNTT(rho || j || i)
    return [[sample_ntt(rho + bytes([j, i])) for j in range(k)] for i in range(k)]


def pke_keygen(ps, d):          # Algorithm 13
    k, eta1, _, _, _ = PARAMS[ps]
    rho, sigma = G(d + bytes([k]))
    a = expand_a(k, rho)
    n = 0
    s, e = [], []
    for _ in range(k):
        s.append(sample_cbd(eta1, PRF(eta1, sigma, n)))
        n += 1
    for _ in range(k):
        e.append(sample_cbd(eta1, PRF(eta1, sigma, n)))
        n += 1
    s_hat = [ntt(p) for p in s]
    e_hat = [ntt(p) for p in e]
    t_hat = [add(dot(a[i], s_hat), e_hat[i]) for i in range(k)]
    ek = b"".join(byte_encode(12, p) for p in t_hat) + rho
    dk = b"".join(byte_encode(12, p) for p in s_hat)
    return ek, dk


def pke_encrypt(ps, ek, m, r):  # Algorithm 14
    k, eta1, eta2, du, dv = PARAMS[ps]
    t_hat = [byte_decode(12, ek[384 * i:384 * (i + 1)]) for i in range(k)]
    rho = ek[384 * k:384 * k + 32]
    a = expand_a(k, rho)
    n = 0
    y, e1 = [], []
    for _ in range(k):
        y.append(sample_cbd(eta1, PRF(eta1, r, n)))
        n += 1
    for _ in range(k):
        e1.append(sample_cbd(eta2, PRF(eta2, r, n)))
        n += 1
    e2 = sample_cbd(eta2, PRF(eta2, r, n))
    y_hat = [ntt(p) for p in y]
    u = [add(intt(dot([a[j][i] for j in range(k)], y_hat)), e1[i]) for i in range(k)]   # A^T
    mu = [decompress(1, b) for b in byte_decode(1, m)]
    v = add(add(intt(dot(t_hat, y_hat)), e2), mu)
    c1 = b"".join(byte_encode(du, [compress(du, x) for x in p]) for p in u)
    c2 = byte_encode(dv, [compress(dv, x) for x in v])
    return c1 + c2


def pke_decrypt(ps, dk, c):     # Algorithm 15
    k, _, _, du, dv = PARAMS[ps]
    c1, c2 = c[:32 * du * k], c[32 * du * k:]
    u = [[decompress(du, x) for x in byte_decode(du, c1[32 * du * i:32 * du * (i + 1)])] for i in range(k)]
    v = [decompress(dv, x) for x in byte_decode(dv, c2)]
    s_hat = [byte_decode(12, dk[384 * i:384 * (i + 1)]) for i in range(k)]
    w = sub(v, intt(dot(s_hat, [ntt(p) for p in u])))
    return byte_encode(1, [compress(1, x) for x in w])


# ---------------- ML-KEM (sections 6 and 7) ----------------
def sizes(ps):
    k, _, _, du, dv = PARAMS[ps]
    return 384 * k + 32, 768 * k + 96, 32 * (du * k + dv)     # ek, dk, ciphertext


def keygen_internal(ps, d, z):  # Algorithm 16
    ek, dk_pke = pke_keygen(ps, d)
    return ek, dk_pke + ek + H(ek) + z


def encaps_internal(ps, ek, m):  # Algorithm 17
    key, r = G(m + H(ek))
    return key, pke_encrypt(ps, ek, m, r)


def decaps_internal(ps, dk, c):  # Algorithm 18
    k = PARAMS[ps][0]
    dk_pke = dk[:384 * k]
    ek = dk[384 * k:768 * k + 32]
    h = dk[768 * k + 32:768 * k + 64]
    z = dk[768 * k + 64:768 * k + 96]
    m = pke_decrypt(ps, dk_pke, c)
    key, r = G(m + h)
    key_bar = J(z + c)                       # implicit rejection
    return key if pke_encrypt(ps, ek, m, r) == c else key_bar


def check_ek(ps, ek):           # section 7.2: type and modulus check
    k = PARAMS[ps][0]
    if len(ek) != sizes(ps)[0]:
        return False
    t = ek[:384 * k]
    return b"".join(byte_encode(12, byte_decode(12, t[384 * i:384 * (i + 1)])) for i in range(k)) == t


def check_dk(ps, dk):           # section 7.3: type and hash check
    k = PARAMS[ps][0]
    if len(dk) != sizes(ps)[1]:
        return False
    return H(dk[384 * k:768 * k + 32]) == dk[768 * k + 32:768 * k + 64]


def keygen(ps, rnd=None):       # Algorithm 19 (d || z from a 64-byte seed or os.urandom)
    import os
    seed = rnd if rnd is not None else os.urandom(64)
    return keygen_internal(ps, seed[:32], seed[32:])


def encaps(ps, ek, m=None):     # Algorithm 20
    import os
    assert check_ek(ps, ek)
    return encaps_internal(ps, ek, m if m is not None else os.urandom(32))


def decaps(ps, dk, c):          # Algorithm 21
    assert check_dk(ps, dk) and len(c) == sizes(ps)[2]
    return decaps_internal(ps, dk, c)


# ---------------- self-checks of the arithmetic ----------------
def _schoolbook(f, g):          # product in Z_q[X] / (X^256 + 1)
    h = [0] * (2 * N)
    for i, a in enumerate(f):
        for j, b in enumerate(g):
            h[i + j] += a * b
    return [(h[i] - h[i + N]) % Q for i in range(N)]


def selftest(trials=20):
    import random
    rng = random.Random(1)
    assert INV128 == 3303 and pow(ZETA, 128, Q) == Q - 1
    for _ in range(trials):
        f = [rng.randrange(Q) for _ in range(N)]
        g = [rng.randrange(Q) for _ in range(N)]
        assert intt(ntt(f)) == f
        assert intt(multiply_ntts(ntt(f), ntt(g))) == _schoolbook(f, g)
    for d in (1, 4, 5, 10, 11):         # compression round trip error is at most round(q / 2^(d+1))
        bound = (Q + (1 << (d + 1)) - 1) >> (d + 1)
        for x in range(Q):
            e = abs(decompress(d, compress(d, x)) - x)
            assert min(e, Q - e) <= bound, (d, x)
    for ps in PARAMS:
        ek, dk = keygen(ps, bytes(range(64)))
        key, c = encaps(ps, ek, bytes(32))
        assert (len(ek), len(dk), len(c)) == sizes(ps)
        assert decaps(ps, dk, c) == key
        assert decaps(ps, dk, c[:-1] + bytes([c[-1] ^ 1])) == J(dk[-32:] + c[:-1] + bytes([c[-1] ^ 1]))
    print("ML-KEM model self-check: NTT round trip, NTT product = schoolbook, compression bounds, "
          "KeyGen/Encaps/Decaps round trip for", ", ".join(PARAMS), "- ok")


if __name__ == "__main__":
    selftest()
