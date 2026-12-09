"""Python AES / GCM / CTR_DRBG model (verify/aes.py) against NIST vectors (verify/get_acvp.sh):
  ACVP AES-ECB, encryption, all key sizes (the model has the forward cipher only)
  ACVP AES-GCM (AES-128 cases only in the ACVP sample) and CAVP gcmEncryptExtIV256 / gcmDecrypt256
  ACVP ctrDRBG, all AES-256 groups: with and without the derivation function and prediction resistance
"""
import json
import os
import sys

import aes

HERE = os.path.dirname(os.path.abspath(__file__))
D = os.path.join(HERE, 'acvp')


def h(s):
    return bytes.fromhex(s)


def ecb():
    n = bad = 0
    for g in json.load(open(os.path.join(D, 'ACVP-AES-ECB-1.0.json')))['testGroups']:
        if g['direction'] != 'encrypt' or g['testType'] != 'AFT':
            continue
        for t in g['tests']:
            n += 1
            pt, rk = h(t['pt']), aes.key_expansion(h(t['key']))     # MMT cases have several blocks
            ct = b''.join(aes.encrypt_block(None, pt[i:i + 16], rk) for i in range(0, len(pt), 16))
            bad += ct != h(t['ct'])
    return 'ACVP AES-ECB encrypt (128/192/256)', n, bad


def gcm_acvp():
    n = bad = 0
    for g in json.load(open(os.path.join(D, 'ACVP-AES-GCM-1.0.json')))['testGroups']:
        tl = g['tagLen'] // 8
        for t in g['tests']:
            n += 1
            if g['direction'] == 'encrypt':
                ct, tag = aes.gcm_encrypt(h(t['key']), h(t['iv']), h(t['pt']), h(t['aad']), tl)
                bad += (ct, tag) != (h(t['ct']), h(t['tag']))
            else:
                pt = aes.gcm_decrypt(h(t['key']), h(t['iv']), h(t['ct']), h(t['aad']), h(t['tag']))
                bad += (pt is None) != (not t['testPassed']) or (pt is not None and pt != h(t['pt']))
    return 'ACVP AES-GCM (AES-128)', n, bad


def rsp(path):
    """Yield the cases of a CAVP .rsp file as dicts (keys lowercase), with 'FAIL' marked."""
    case = {}
    for line in open(path):
        line = line.strip()
        if line.startswith('[') or line.startswith('#'):
            continue
        if not line:
            if 'key' in case:
                yield case
            case = {}
        elif line == 'FAIL':
            case['fail'] = True
        elif '=' in line:
            k, v = [x.strip() for x in line.split('=', 1)]
            case[k.lower()] = v
    if 'key' in case:
        yield case


def gcm_cavp():
    n = bad = 0
    for c in rsp(os.path.join(D, 'gcmEncryptExtIV256.rsp')):
        n += 1
        ct, tag = aes.gcm_encrypt(h(c['key']), h(c['iv']), h(c['pt']), h(c['aad']), len(h(c['tag'])))
        bad += (ct, tag) != (h(c['ct']), h(c['tag']))
    for c in rsp(os.path.join(D, 'gcmDecrypt256.rsp')):
        n += 1
        pt = aes.gcm_decrypt(h(c['key']), h(c['iv']), h(c['ct']), h(c['aad']), h(c['tag']))
        if c.get('fail'):
            bad += pt is not None
        else:
            bad += pt != h(c['pt'])
    return 'CAVP AES-256-GCM encrypt and decrypt (any IV length, truncated tags, forgeries)', n, bad


def drbg():
    n = bad = 0
    for g in json.load(open(os.path.join(D, 'ctrDRBG-1.0.json')))['testGroups']:
        if g['mode'] != 'AES-256':
            continue
        nb = g['returnedBitsLen'] // 8
        for t in g['tests']:
            n += 1
            d = aes.CtrDrbg(h(t['entropyInput']), h(t['nonce']), h(t['persoString']), g['derFunc'])
            out = None
            for o in t['otherInput']:
                if o['intendedUse'] == 'reSeed':
                    d.reseed(h(o['entropyInput']), h(o['additionalInput']))
                elif g['predResistance']:               # SP 800-90A 9.3.1: reseed, then generate without input
                    d.reseed(h(o['entropyInput']), h(o['additionalInput']))
                    out = d.generate(nb)
                else:
                    out = d.generate(nb, h(o['additionalInput']))
            bad += out != h(t['returnedBits'])
    return 'ACVP ctrDRBG AES-256 (df / no df, prediction resistance / reseed)', n, bad


if __name__ == '__main__':
    fails = 0
    for name, n, bad in (ecb(), gcm_acvp(), gcm_cavp(), drbg()):
        print(f'{name}: {n} cases, {bad} failures')
        fails += bad
    print('RESULT:', 'FAIL' if fails else 'PASS')
    sys.exit(1 if fails else 0)
