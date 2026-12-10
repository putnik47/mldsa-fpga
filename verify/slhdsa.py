# SLH-DSA (FIPS 205, stateless hash-based signatures, formerly SPHINCS+), the SHAKE parameter sets, written
# from the standard: KeyGen, Sign and Verify (Algorithms 18 to 25 and the ones they call). Checked against
# the NIST ACVP vectors by acvp_check_slh.py. Reference for the C Verify of the secure boot ROM
# (soc/fw_slhdsa/slhdsa.c); slow (pure Python), but Verify takes well under a second.
#   import slhdsa as s; s.set_params("SLH-DSA-SHAKE-256s"); pk, sk = s.keygen(); sig = s.sign(sk, M, ctx)
import hashlib
import os

#               n  h  d  h' a  k  lg_w m
PARAMS = {
    "SLH-DSA-SHAKE-128s": (16, 63, 7, 9, 12, 14, 4, 30),
    "SLH-DSA-SHAKE-128f": (16, 66, 22, 3, 6, 33, 4, 34),
    "SLH-DSA-SHAKE-192s": (24, 63, 7, 9, 14, 17, 4, 39),
    "SLH-DSA-SHAKE-192f": (24, 66, 22, 3, 8, 33, 4, 42),
    "SLH-DSA-SHAKE-256s": (32, 64, 8, 8, 14, 22, 4, 47),
    "SLH-DSA-SHAKE-256f": (32, 68, 17, 4, 9, 35, 4, 49),
}
WOTS_HASH, WOTS_PK, TREE, FORS_TREE, FORS_ROOTS, WOTS_PRF, FORS_PRF = range(7)


def set_params(name):
    global NAME, N, H, D, HP, A, K, LG_W, M, W, LEN1, LEN2, LEN
    NAME = name
    N, H, D, HP, A, K, LG_W, M = PARAMS[name]
    W = 1 << LG_W
    LEN1 = 8 * N // LG_W
    LEN2 = ((LEN1 * (W - 1)).bit_length() - 1) // LG_W + 1          # floor(log2(len1 (w - 1)) / lg_w) + 1
    LEN = LEN1 + LEN2


def sizes():
    """public key, secret key, signature in bytes"""
    return 2 * N, 4 * N, (1 + K * (1 + A) + H + D * LEN) * N


# ---------------- ADRS (32 bytes for the SHAKE sets, section 4.2) ----------------
class Adrs:
    def __init__(self, b=None):
        self.b = bytearray(32) if b is None else bytearray(b)

    def copy(self):
        return Adrs(self.b)

    def set(self, off, v, n=4):
        self.b[off:off + n] = v.to_bytes(n, "big")

    def set_layer(self, v): self.set(0, v)
    def set_tree(self, v): self.set(4, v, 12)
    def set_type_and_clear(self, v): self.set(16, v); self.b[20:32] = bytes(12)
    def set_key_pair(self, v): self.set(20, v)
    def key_pair(self): return int.from_bytes(self.b[20:24], "big")
    def set_chain(self, v): self.set(24, v)
    def set_tree_height(self, v): self.set(24, v)
    def set_hash(self, v): self.set(28, v)
    def set_tree_index(self, v): self.set(28, v)
    def tree_index(self): return int.from_bytes(self.b[28:32], "big")


# ---------------- hash functions (section 11.1) ----------------
def shake(data, n):
    return hashlib.shake_256(data).digest(n)


def h_msg(r, pk_seed, pk_root, msg): return shake(r + pk_seed + pk_root + msg, M)
def prf(pk_seed, sk_seed, adrs): return shake(pk_seed + bytes(adrs.b) + sk_seed, N)
def prf_msg(sk_prf, opt_rand, msg): return shake(sk_prf + opt_rand + msg, N)
def f(pk_seed, adrs, m1): return shake(pk_seed + bytes(adrs.b) + m1, N)   # F, H and T_l are the same function
hh = tl = f


def base_2b(x, b, out_len):                       # Algorithm 4
    i = bits = total = 0
    out = []
    for _ in range(out_len):
        while bits < b:
            total = (total << 8) + x[i]
            i += 1
            bits += 8
        bits -= b
        out.append((total >> bits) & ((1 << b) - 1))
    return out


# ---------------- WOTS+ (section 5) ----------------
def chain(x, i, s, pk_seed, adrs):                # Algorithm 5
    for j in range(i, i + s):
        adrs.set_hash(j)
        x = f(pk_seed, adrs, x)
    return x


def wots_digits(msg):
    d = base_2b(msg, LG_W, LEN1)
    csum = sum(W - 1 - x for x in d) << ((8 - (LEN2 * LG_W) % 8) % 8)
    return d + base_2b(csum.to_bytes((LEN2 * LG_W + 7) // 8, "big"), LG_W, LEN2)


def wots_sk(sk_seed, pk_seed, adrs, i):
    sk_adrs = adrs.copy()
    sk_adrs.set_type_and_clear(WOTS_PRF)
    sk_adrs.set_key_pair(adrs.key_pair())
    sk_adrs.set_chain(i)
    return prf(pk_seed, sk_seed, sk_adrs)


def wots_pk_from_chains(tmp, pk_seed, adrs):
    pk_adrs = adrs.copy()
    pk_adrs.set_type_and_clear(WOTS_PK)
    pk_adrs.set_key_pair(adrs.key_pair())
    return tl(pk_seed, pk_adrs, b"".join(tmp))


def wots_pkgen(sk_seed, pk_seed, adrs):           # Algorithm 6
    tmp = []
    for i in range(LEN):
        sk = wots_sk(sk_seed, pk_seed, adrs, i)
        adrs.set_chain(i)
        tmp.append(chain(sk, 0, W - 1, pk_seed, adrs))
    return wots_pk_from_chains(tmp, pk_seed, adrs)


def wots_sign(msg, sk_seed, pk_seed, adrs):       # Algorithm 7
    sig = b""
    for i, d in enumerate(wots_digits(msg)):
        sk = wots_sk(sk_seed, pk_seed, adrs, i)
        adrs.set_chain(i)
        sig += chain(sk, 0, d, pk_seed, adrs)
    return sig


def wots_pk_from_sig(sig, msg, pk_seed, adrs):    # Algorithm 8
    tmp = []
    for i, d in enumerate(wots_digits(msg)):
        adrs.set_chain(i)
        tmp.append(chain(sig[i * N:(i + 1) * N], d, W - 1 - d, pk_seed, adrs))
    return wots_pk_from_chains(tmp, pk_seed, adrs)


# ---------------- XMSS (section 6) ----------------
def xmss_node(sk_seed, i, z, pk_seed, adrs):      # Algorithm 9
    if z == 0:
        adrs.set_type_and_clear(WOTS_HASH)
        adrs.set_key_pair(i)
        return wots_pkgen(sk_seed, pk_seed, adrs)
    l = xmss_node(sk_seed, 2 * i, z - 1, pk_seed, adrs)
    r = xmss_node(sk_seed, 2 * i + 1, z - 1, pk_seed, adrs)
    adrs.set_type_and_clear(TREE)
    adrs.set_tree_height(z)
    adrs.set_tree_index(i)
    return hh(pk_seed, adrs, l + r)


def xmss_sign(msg, sk_seed, idx, pk_seed, adrs):  # Algorithm 10
    auth = b"".join(xmss_node(sk_seed, (idx >> j) ^ 1, j, pk_seed, adrs) for j in range(HP))
    adrs.set_type_and_clear(WOTS_HASH)
    adrs.set_key_pair(idx)
    return wots_sign(msg, sk_seed, pk_seed, adrs) + auth


def auth_path(node, idx, auth, pk_seed, adrs, height0=0):
    """climb from a leaf with the authentication path (Algorithms 11 and 17); tree index set by the caller"""
    for j in range(len(auth) // N):
        adrs.set_tree_height(j + 1)
        a = auth[j * N:(j + 1) * N]
        if (idx >> j) & 1 == 0:
            adrs.set_tree_index(adrs.tree_index() // 2)
            node = hh(pk_seed, adrs, node + a)
        else:
            adrs.set_tree_index((adrs.tree_index() - 1) // 2)
            node = hh(pk_seed, adrs, a + node)
    return node


def xmss_pk_from_sig(idx, sig, msg, pk_seed, adrs):   # Algorithm 11
    adrs.set_type_and_clear(WOTS_HASH)
    adrs.set_key_pair(idx)
    node = wots_pk_from_sig(sig[:LEN * N], msg, pk_seed, adrs)
    adrs.set_type_and_clear(TREE)
    adrs.set_tree_index(idx)
    return auth_path(node, idx, sig[LEN * N:(LEN + HP) * N], pk_seed, adrs)


# ---------------- hypertree (section 7) ----------------
def ht_sign(msg, sk_seed, pk_seed, idx_tree, idx_leaf):   # Algorithm 12
    adrs = Adrs()
    adrs.set_tree(idx_tree)
    sig = xmss_sign(msg, sk_seed, idx_leaf, pk_seed, adrs)
    out = sig
    root = xmss_pk_from_sig(idx_leaf, sig, msg, pk_seed, adrs)
    for j in range(1, D):
        idx_leaf = idx_tree % (1 << HP)
        idx_tree >>= HP
        adrs.set_layer(j)
        adrs.set_tree(idx_tree)
        sig = xmss_sign(root, sk_seed, idx_leaf, pk_seed, adrs)
        out += sig
        if j < D - 1:
            root = xmss_pk_from_sig(idx_leaf, sig, root, pk_seed, adrs)
    return out


def ht_verify(msg, sig, pk_seed, idx_tree, idx_leaf, pk_root):   # Algorithm 13
    adrs = Adrs()
    adrs.set_tree(idx_tree)
    step = (HP + LEN) * N
    node = xmss_pk_from_sig(idx_leaf, sig[:step], msg, pk_seed, adrs)
    for j in range(1, D):
        idx_leaf = idx_tree % (1 << HP)
        idx_tree >>= HP
        adrs.set_layer(j)
        adrs.set_tree(idx_tree)
        node = xmss_pk_from_sig(idx_leaf, sig[j * step:(j + 1) * step], node, pk_seed, adrs)
    return node == pk_root


# ---------------- FORS (section 8) ----------------
def fors_sk(sk_seed, pk_seed, adrs, idx):         # Algorithm 14
    sk_adrs = adrs.copy()
    sk_adrs.set_type_and_clear(FORS_PRF)
    sk_adrs.set_key_pair(adrs.key_pair())
    sk_adrs.set_tree_index(idx)
    return prf(pk_seed, sk_seed, sk_adrs)


def fors_node(sk_seed, i, z, pk_seed, adrs):      # Algorithm 15
    if z == 0:
        sk = fors_sk(sk_seed, pk_seed, adrs, i)
        adrs.set_tree_height(0)
        adrs.set_tree_index(i)
        return f(pk_seed, adrs, sk)
    l = fors_node(sk_seed, 2 * i, z - 1, pk_seed, adrs)
    r = fors_node(sk_seed, 2 * i + 1, z - 1, pk_seed, adrs)
    adrs.set_tree_height(z)
    adrs.set_tree_index(i)
    return hh(pk_seed, adrs, l + r)


def fors_sign(md, sk_seed, pk_seed, adrs):        # Algorithm 16
    out = b""
    for i, x in enumerate(base_2b(md, A, K)):
        out += fors_sk(sk_seed, pk_seed, adrs, (i << A) + x)
        for j in range(A):
            out += fors_node(sk_seed, (i << (A - j)) + ((x >> j) ^ 1), j, pk_seed, adrs)
    return out


def fors_pk_from_sig(sig, md, pk_seed, adrs):     # Algorithm 17
    roots = b""
    for i, x in enumerate(base_2b(md, A, K)):
        part = sig[i * (A + 1) * N:(i + 1) * (A + 1) * N]
        adrs.set_tree_height(0)
        adrs.set_tree_index((i << A) + x)
        node = f(pk_seed, adrs, part[:N])
        roots += auth_path(node, x, part[N:], pk_seed, adrs)
    pk_adrs = adrs.copy()
    pk_adrs.set_type_and_clear(FORS_ROOTS)
    pk_adrs.set_key_pair(adrs.key_pair())
    return tl(pk_seed, pk_adrs, roots)


# ---------------- SLH-DSA (section 9 and 10) ----------------
def keygen_internal(sk_seed, sk_prf, pk_seed):    # Algorithm 18
    adrs = Adrs()
    adrs.set_layer(D - 1)
    pk_root = xmss_node(sk_seed, 0, HP, pk_seed, adrs)
    return pk_seed + pk_root, sk_seed + sk_prf + pk_seed + pk_root


def digest_split(digest):
    ka = (K * A + 7) // 8
    tb = (H - H // D + 7) // 8
    lb = (H // D + 7) // 8
    md = digest[:ka]
    idx_tree = int.from_bytes(digest[ka:ka + tb], "big") % (1 << (H - H // D))
    idx_leaf = int.from_bytes(digest[ka + tb:ka + tb + lb], "big") % (1 << (H // D))
    return md, idx_tree, idx_leaf


def fors_adrs(idx_tree, idx_leaf):
    adrs = Adrs()
    adrs.set_tree(idx_tree)
    adrs.set_type_and_clear(FORS_TREE)
    adrs.set_key_pair(idx_leaf)
    return adrs


def sign_internal(msg, sk, addrnd=None):          # Algorithm 19; addrnd None: deterministic
    sk_seed, sk_prf, pk_seed, pk_root = (sk[i * N:(i + 1) * N] for i in range(4))
    r = prf_msg(sk_prf, pk_seed if addrnd is None else addrnd, msg)
    md, idx_tree, idx_leaf = digest_split(h_msg(r, pk_seed, pk_root, msg))
    adrs = fors_adrs(idx_tree, idx_leaf)
    sig_fors = fors_sign(md, sk_seed, pk_seed, adrs)
    pk_fors = fors_pk_from_sig(sig_fors, md, pk_seed, adrs)
    return r + sig_fors + ht_sign(pk_fors, sk_seed, pk_seed, idx_tree, idx_leaf)


def verify_internal(msg, sig, pk):                # Algorithm 20
    if len(sig) != sizes()[2] or len(pk) != 2 * N:
        return False
    pk_seed, pk_root = pk[:N], pk[N:]
    r, nf = sig[:N], K * (1 + A) * N
    md, idx_tree, idx_leaf = digest_split(h_msg(r, pk_seed, pk_root, msg))
    pk_fors = fors_pk_from_sig(sig[N:N + nf], md, pk_seed, fors_adrs(idx_tree, idx_leaf))
    return ht_verify(pk_fors, sig[N + nf:], pk_seed, idx_tree, idx_leaf, pk_root)


def mprime(msg, ctx):
    assert len(ctx) <= 255
    return bytes([0, len(ctx)]) + ctx + msg


def keygen():                                     # Algorithm 21
    return keygen_internal(os.urandom(N), os.urandom(N), os.urandom(N))


def sign(sk, msg, ctx=b"", addrnd=None):          # Algorithm 22 (pure); addrnd None: deterministic
    return sign_internal(mprime(msg, ctx), sk, addrnd)


def verify(pk, msg, sig, ctx=b""):                # Algorithm 24 (pure)
    return verify_internal(mprime(msg, ctx), sig, pk)


set_params("SLH-DSA-SHAKE-256s")

if __name__ == "__main__":
    import time
    for name in ("SLH-DSA-SHAKE-128f", "SLH-DSA-SHAKE-256s"):
        set_params(name)
        t = time.time()
        pk, sk = keygen()
        sig = sign(sk, b"round trip", b"ctx")
        print(name, sizes(), len(sig), verify(pk, b"round trip", sig, b"ctx"), not verify(pk, b"round trap", sig, b"ctx"),
              f"{time.time() - t:.1f} s")
