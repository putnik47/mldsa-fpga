# SP 800-90B section 4.4 cutoffs for a binary source with min-entropy H per sample, alpha = 2^-20.
#   python trng/cutoffs.py 0.7
import math, sys
H = float(sys.argv[1]) if len(sys.argv) > 1 else 0.7
W, alpha = 1024, 2.0 ** -20
rct = 1 + math.ceil(-math.log2(alpha) / H)
p = 2.0 ** -H
acc = 0.0
for i in range(W + 1):                                   # CRITBINOM(W, p, 1 - alpha)
    acc += math.comb(W, i) * p ** i * (1 - p) ** (W - i)
    if acc >= 1 - alpha:
        break
print(f"H = {H}: RCT_C = {rct}, APT_C = {1 + i} (window {W})")
