# Python reference for ML-DSA arithmetic (FIPS 204): NTT, inverse NTT, modular reduction.
Q = 8380417          # 2^23 - 2^13 + 1
N = 256
ZETA = 1753          # primitive 512-th root of unity mod Q
M23 = (1 << 23) - 1


def brv8(x):
    return int(f"{x:08b}"[::-1], 2)


ZETAS = [pow(ZETA, brv8(m), Q) for m in range(256)]


def ntt(w):
    """FIPS 204, Algorithm 41."""
    w = list(w)
    m = 0
    length = 128
    while length >= 1:
        start = 0
        while start < 256:
            m += 1
            z = ZETAS[m]
            for j in range(start, start + length):
                t = z * w[j + length] % Q
                w[j + length] = (w[j] - t) % Q
                w[j] = (w[j] + t) % Q
            start += 2 * length
        length //= 2
    return w


def intt(w):
    """FIPS 204, Algorithm 42."""
    w = list(w)
    m = 256
    length = 1
    while length < 256:
        start = 0
        while start < 256:
            m -= 1
            z = -ZETAS[m]
            for j in range(start, start + length):
                t = w[j]
                w[j] = (t + w[j + length]) % Q
                w[j + length] = z * (t - w[j + length]) % Q
            start += 2 * length
        length *= 2
    f = 8347681      # 256^-1 mod Q
    return [f * x % Q for x in w]


def negacyclic_mul(a, b):
    """Schoolbook product in Z_q[X]/(X^256 + 1)."""
    c = [0] * N
    for i in range(N):
        for j in range(N):
            k = i + j
            if k < N:
                c[k] += a[i] * b[j]
            else:
                c[k - N] -= a[i] * b[j]
    return [x % Q for x in c]


def reduce_stage1(x):
    """x < 2^47 -> y < 2^38, y = x mod Q. Uses 2^23 = 2^13 - 1 (mod Q)."""
    a, b = x >> 23, x & M23
    return (a << 13) - a + b


def reduce_stage2(y):
    """y < 2^38 -> result in [0, Q)."""
    for _ in range(2):
        c, d = y >> 23, y & M23
        y = (c << 13) - c + d
    return y - Q if y >= Q else y


def mulmod(a, b):
    """Same steps as the RTL: one product, two reduction stages."""
    return reduce_stage2(reduce_stage1(a * b))


if __name__ == "__main__":
    import random
    assert pow(256, -1, Q) == 8347681
    assert pow(ZETA, 256, Q) == Q - 1                       # zeta^256 = -1
    rng = random.Random(0)
    edge = [0, 1, Q - 1, Q - 2, 1 << 22, M23 % Q]
    pairs = [(a, b) for a in edge for b in edge] + [(rng.randrange(Q), rng.randrange(Q)) for _ in range(200000)]
    for a, b in pairs:
        assert mulmod(a, b) == a * b % Q, (a, b)
    # INTT operand a + Q - b is in [1, 2Q): products up to (Q-1)*(2Q-1) < 2^47 must reduce too
    big = [(Q - 1, 2 * Q - 1), (1, 2 * Q - 1)] + [(rng.randrange(Q), rng.randrange(1, 2 * Q)) for _ in range(200000)]
    for a, b in big:
        assert mulmod(a, b) == a * b % Q, (a, b)
    a = [rng.randrange(Q) for _ in range(N)]
    b = [rng.randrange(Q) for _ in range(N)]
    assert intt(ntt(a)) == a
    prod = intt([x * y % Q for x, y in zip(ntt(a), ntt(b))])
    assert prod == negacyclic_mul(a, b)
    print("reference OK: mulmod, intt(ntt(a)) == a, NTT product == schoolbook negacyclic product")
