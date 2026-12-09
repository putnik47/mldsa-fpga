# cocotb test for ghash.sv against verify/aes.py: chains of Y = (Y xor X) * H, edge operands, clear.
import os
import random
import sys

import cocotb
from cocotb.clock import Clock
from cocotb.triggers import RisingEdge, ClockCycles

sys.path.insert(0, os.path.join(os.path.dirname(os.path.abspath(__file__)), '..', 'verify'))
import aes  # noqa: E402


async def setup(dut):
    cocotb.start_soon(Clock(dut.clk, 10, unit="ns").start())
    dut.start.value = 0
    dut.clear.value = 0
    dut.rst.value = 1
    await ClockCycles(dut.clk, 3)
    dut.rst.value = 0
    await RisingEdge(dut.clk)


async def step(dut, x):
    dut.din.value = x
    dut.start.value = 1
    await RisingEdge(dut.clk)
    dut.start.value = 0
    cyc = 0
    while True:
        await RisingEdge(dut.clk)
        cyc += 1
        if not dut.busy.value:
            return cyc
        assert cyc < 200


@cocotb.test()
async def test_chains(dut):
    """Random H, chains of 1 to 20 blocks, including all-zero and all-one operands"""
    await setup(dut)
    rng = random.Random(62)
    edge = [0, (1 << 128) - 1, 1, 1 << 127]
    for c in range(100):
        h = edge[c] if c < 4 else rng.getrandbits(128)
        dut.h.value = h
        dut.clear.value = 1
        await RisingEdge(dut.clk)
        dut.clear.value = 0
        y = 0
        for _ in range(rng.randrange(1, 21)):
            x = rng.choice(edge) if rng.random() < 0.2 else rng.getrandbits(128)
            cyc = await step(dut, x)
            y = aes.gf_mul(y ^ x, h)
            assert int(dut.y.value) == y, f"chain {c}"
    dut._log.info("100 chains match the model, %d cycles per block", cyc)


@cocotb.test()
async def test_gcm_spec(dut):
    """GHASH of the GCM specification test case 2 (AES-128, H = 66e94bd4ef8a2c3b884cfa59ca342b2e)"""
    await setup(dut)
    h = 0x66e94bd4ef8a2c3b884cfa59ca342b2e
    dut.h.value = h
    for x in (0x0388dace60b6a392f328c2b971b2fe78, 0x80):  # C, then len(A) || len(C) = 0 || 128
        await step(dut, x)
    assert int(dut.y.value) == 0xf38cbb1ad69223dcc3457ae5b6b0f885, hex(int(dut.y.value))
    dut._log.info("GCM spec test case 2 GHASH: OK")
