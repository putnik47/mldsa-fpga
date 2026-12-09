"""Reference model: AES (FIPS 197, encryption only), AES-GCM (SP 800-38D) and CTR_DRBG with AES-256
(SP 800-90A Rev. 1, with and without the derivation function). Checked against NIST vectors by
verify/acvp_check_aes.py; the RTL and the firmware are checked against this model and the same vectors.
Only the forward cipher is here because GCM and CTR_DRBG never use the inverse cipher."""


def _xtime(a):
    a <<= 1
    return (a ^ 0x11B) if a & 0x100 else a


def _gmul(a, b):
    r = 0
    while b:
        if b & 1:
            r ^= a
        a, b = _xtime(a), b >> 1
    return r


def _sbox():
    s = [0] * 256
    for x in range(256):
        inv = next((y for y in range(256) if _gmul(x, y) == 1), 0)
        b = inv
        for k in range(1, 5):                           # affine map
            b ^= ((inv << k) | (inv >> (8 - k))) & 0xFF
        s[x] = b ^ 0x63
    return s


SBOX = _sbox()


def key_expansion(key):
    """Round keys as a list of Nr + 1 16-byte blocks."""
    nk = len(key) // 4
    nr = nk + 6
    w = [list(key[4 * i:4 * i + 4]) for i in range(nk)]
    rcon = 1
    for i in range(nk, 4 * (nr + 1)):
        t = list(w[i - 1])
        if i % nk == 0:
            t = [SBOX[b] for b in t[1:] + t[:1]]
            t[0] ^= rcon
            rcon = _xtime(rcon)
        elif nk > 6 and i % nk == 4:
            t = [SBOX[b] for b in t]
        w.append([a ^ b for a, b in zip(w[i - nk], t)])
    return [bytes(sum(w[4 * r:4 * r + 4], [])) for r in range(nr + 1)]


def encrypt_block(key, block, rk=None):
    rk = rk or key_expansion(key)
    s = [a ^ b for a, b in zip(block, rk[0])]           # state, column major: s[4*c + r]
    for rnd in range(1, len(rk)):
        s = [SBOX[b] for b in s]
        s = [s[4 * ((c + r) % 4) + r] for c in range(4) for r in range(4)]  # ShiftRows
        if rnd != len(rk) - 1:                          # MixColumns
            t = []
            for c in range(4):
                a = s[4 * c:4 * c + 4]
                t += [_gmul(a[0], 2) ^ _gmul(a[1], 3) ^ a[2] ^ a[3],
                      a[0] ^ _gmul(a[1], 2) ^ _gmul(a[2], 3) ^ a[3],
                      a[0] ^ a[1] ^ _gmul(a[2], 2) ^ _gmul(a[3], 3),
                      _gmul(a[0], 3) ^ a[1] ^ a[2] ^ _gmul(a[3], 2)]
            s = t
        s = [a ^ b for a, b in zip(s, rk[rnd])]
    return bytes(s)


# ---------------- GCM ----------------
R = 0xE1 << 120


def gf_mul(x, y):
    """Multiplication in GF(2^128) with the bit order of SP 800-38D (bit 0 is the MSB of the integer)."""
    z, v = 0, y
    for i in range(127, -1, -1):
        if (x >> i) & 1:
            z ^= v
        v = (v >> 1) ^ R if v & 1 else v >> 1
    return z


def ghash(h, data):
    """data: a multiple of 16 bytes."""
    y = 0
    for i in range(0, len(data), 16):
        y = gf_mul(y ^ int.from_bytes(data[i:i + 16], 'big'), h)
    return y


def _pad16(b):
    return b + bytes(-len(b) % 16)


def _inc32(cb):
    return cb[:12] + ((int.from_bytes(cb[12:], 'big') + 1) & 0xFFFFFFFF).to_bytes(4, 'big')


def gctr(rk, icb, data):
    out, cb = bytearray(), icb
    for i in range(0, len(data), 16):
        ks = encrypt_block(None, cb, rk)
        out += bytes(a ^ b for a, b in zip(data[i:i + 16], ks))
        cb = _inc32(cb)
    return bytes(out)


def _j0(rk, h, iv):
    if len(iv) == 12:
        return iv + b'\x00\x00\x00\x01'
    return ghash(h, _pad16(iv) + bytes(8) + (8 * len(iv)).to_bytes(8, 'big')).to_bytes(16, 'big')


def gcm_encrypt(key, iv, pt, aad, tag_len=16):
    rk = key_expansion(key)
    h = int.from_bytes(encrypt_block(None, bytes(16), rk), 'big')
    j0 = _j0(rk, h, iv)
    ct = gctr(rk, _inc32(j0), pt)
    s = ghash(h, _pad16(aad) + _pad16(ct) + (8 * len(aad)).to_bytes(8, 'big') + (8 * len(ct)).to_bytes(8, 'big'))
    tag = gctr(rk, j0, s.to_bytes(16, 'big'))[:tag_len]
    return ct, tag


def gcm_decrypt(key, iv, ct, aad, tag):
    """Plaintext, or None if the tag does not match."""
    rk = key_expansion(key)
    h = int.from_bytes(encrypt_block(None, bytes(16), rk), 'big')
    j0 = _j0(rk, h, iv)
    s = ghash(h, _pad16(aad) + _pad16(ct) + (8 * len(aad)).to_bytes(8, 'big') + (8 * len(ct)).to_bytes(8, 'big'))
    if gctr(rk, j0, s.to_bytes(16, 'big'))[:len(tag)] != tag:
        return None
    return gctr(rk, _inc32(j0), ct)


# ---------------- CTR_DRBG, AES-256 ----------------
KEYLEN, OUTLEN, SEEDLEN = 32, 16, 48


class CtrDrbg:
    def __init__(self, entropy, nonce=b'', perso=b'', df=False):
        self.df = df
        self.key, self.v = bytes(KEYLEN), bytes(OUTLEN)
        if df:
            seed = self._df(entropy + nonce + perso, SEEDLEN)
        else:
            seed = self._xor_pad(entropy, perso)
        self._update(seed)

    @staticmethod
    def _xor_pad(a, b):
        b = b + bytes(SEEDLEN - len(b))
        return bytes(x ^ y for x, y in zip(a, b))

    def _inc(self):
        self.v = ((int.from_bytes(self.v, 'big') + 1) % (1 << 128)).to_bytes(16, 'big')

    def _update(self, provided):
        rk = key_expansion(self.key)
        temp = b''
        while len(temp) < SEEDLEN:
            self._inc()
            temp += encrypt_block(None, self.v, rk)
        temp = bytes(a ^ b for a, b in zip(temp[:SEEDLEN], provided))
        self.key, self.v = temp[:KEYLEN], temp[KEYLEN:]

    @staticmethod
    def _df(inp, n):
        s = len(inp).to_bytes(4, 'big') + n.to_bytes(4, 'big') + inp + b'\x80'
        s = _pad16(s)
        k = bytes(range(KEYLEN))
        rk = key_expansion(k)
        temp, i = b'', 0
        while len(temp) < KEYLEN + OUTLEN:
            chain = bytes(16)
            for blk in [i.to_bytes(4, 'big') + bytes(12)] + [s[j:j + 16] for j in range(0, len(s), 16)]:
                chain = encrypt_block(None, bytes(a ^ b for a, b in zip(chain, blk)), rk)
            temp += chain
            i += 1
        rk = key_expansion(temp[:KEYLEN])
        x, out = temp[KEYLEN:KEYLEN + OUTLEN], b''
        while len(out) < n:
            x = encrypt_block(None, x, rk)
            out += x
        return out[:n]

    def reseed(self, entropy, additional=b''):
        seed = self._df(entropy + additional, SEEDLEN) if self.df else self._xor_pad(entropy, additional)
        self._update(seed)

    def generate(self, nbytes, additional=b''):
        if additional:
            additional = self._df(additional, SEEDLEN) if self.df else additional + bytes(SEEDLEN - len(additional))
            self._update(additional)
        else:
            additional = bytes(SEEDLEN)
        rk = key_expansion(self.key)
        out = b''
        while len(out) < nbytes:
            self._inc()
            out += encrypt_block(None, self.v, rk)
        self._update(additional)
        return out[:nbytes]


if __name__ == '__main__':
    # FIPS 197 Appendix C.3
    k = bytes(range(32))
    pt = bytes.fromhex('00112233445566778899aabbccddeeff')
    assert encrypt_block(k, pt).hex() == '8ea2b7ca516745bfeafc49904b496089'
    print('FIPS 197 C.3 AES-256 example: OK')
