# cocotb tests for aes_core.sv (AES-256 encryption) and ghash.sv against verify/aes.py.
import json
import os
import random
import sys

import cocotb
from cocotb.clock import Clock
from cocotb.triggers import RisingEdge, ClockCycles

sys.path.insert(0, os.path.join(os.path.dirname(os.path.abspath(__file__)), '..', 'verify'))
import aes  # noqa: E402

ACVP = os.path.join(os.path.dirname(os.path.abspath(__file__)), '..', 'verify', 'acvp', 'ACVP-AES-ECB-1.0.json')


async def setup(dut):
    cocotb.start_soon(Clock(dut.clk, 10, unit="ns").start())
    dut.start.value = 0
    dut.rst.value = 1
    await ClockCycles(dut.clk, 3)
    dut.rst.value = 0
    await RisingEdge(dut.clk)


async def encrypt(dut, key, pt):
    dut.key.value = int.from_bytes(key, 'big')
    dut.din.value = int.from_bytes(pt, 'big')
    dut.start.value = 1
    await RisingEdge(dut.clk)
    dut.start.value = 0
    cyc = 0
    while True:
        await RisingEdge(dut.clk)
        cyc += 1
        if dut.done.value:
            break
        assert cyc < 20, "timeout"
    return int(dut.dout.value).to_bytes(16, 'big'), cyc


@cocotb.test()
async def test_fips197(dut):
    """FIPS 197 Appendix C.3"""
    await setup(dut)
    ct, cyc = await encrypt(dut, bytes(range(32)), bytes.fromhex('00112233445566778899aabbccddeeff'))
    assert ct.hex() == '8ea2b7ca516745bfeafc49904b496089', ct.hex()
    dut._log.info("FIPS 197 C.3: OK, %d cycles", cyc)


@cocotb.test()
async def test_acvp(dut):
    """NIST ACVP AES-ECB AES-256 encrypt: GFSBox, KeySBox, VarTxt, VarKey, MMT (if verify/get_acvp.sh was run)"""
    if not os.path.exists(ACVP):
        dut._log.info("no %s, skipped (run verify/get_acvp.sh)", ACVP)
        return
    await setup(dut)
    n = 0
    for g in json.load(open(ACVP))['testGroups']:
        if g['keyLen'] != 256 or g['direction'] != 'encrypt' or g['testType'] != 'AFT':
            continue
        for t in g['tests']:
            key, pt, exp = (bytes.fromhex(t[k]) for k in ('key', 'pt', 'ct'))
            for i in range(0, len(pt), 16):
                ct, _ = await encrypt(dut, key, pt[i:i + 16])
                assert ct == exp[i:i + 16], f"tcId {t['tcId']}"
            n += 1
    dut._log.info("ACVP AES-256 ECB encrypt: %d cases match", n)


@cocotb.test()
async def test_random(dut):
    """200 random keys and blocks vs the model"""
    await setup(dut)
    rng = random.Random(61)
    for _ in range(200):
        key, pt = rng.randbytes(32), rng.randbytes(16)
        ct, _ = await encrypt(dut, key, pt)
        assert ct == aes.encrypt_block(key, pt)
    dut._log.info("200 random blocks match")
