# cocotb test for kem_sampler.sv (SampleNTT after the hash) against verify/mlkem.sample_ntt.
# Input words come from hashlib SHAKE128 of real ML-KEM seeds (rho || j || i), and from synthetic streams
# where many candidates are >= q, including the case where the 256th coefficient is d1 of a group and
# d2 (also < q) must be dropped. Random gaps on the input stream.
import hashlib
import random

import cocotb
from cocotb.clock import Clock
from cocotb.triggers import RisingEdge, ClockCycles

import kem_ref  # noqa: F401  (puts verify/ on the path)
import mlkem as m
from kem_ref import Q, N


def ref_sample(stream):
    """Algorithm 7 on a byte stream: (coefficients, number of 3-byte groups used)."""
    out, pos = [], 0
    while len(out) < N:
        c0, c1, c2 = stream[pos:pos + 3]
        pos += 3
        d1, d2 = c0 + 256 * (c1 % 16), c1 // 16 + 16 * c2
        if d1 < Q:
            out.append(d1)
        if d2 < Q and len(out) < N:
            out.append(d2)
    return out, pos // 3


async def setup(dut):
    cocotb.start_soon(Clock(dut.clk, 10, unit="ns").start())
    dut.start.value = 0
    dut.in_valid.value = 0
    dut.in_data.value = 0
    dut.rst.value = 1
    await ClockCycles(dut.clk, 3)
    dut.rst.value = 0
    await RisingEdge(dut.clk)


async def run_one(dut, stream, rng, gap):
    """Feed the stream (bytes, multiple of 8 and long enough) and collect the RAM writes."""
    ram, writes = {}, 0
    dut.start.value = 1
    await RisingEdge(dut.clk)
    dut.start.value = 0
    pos, cyc = 0, 0
    while True:
        valid = int(rng.random() >= gap)
        dut.in_valid.value = valid
        dut.in_data.value = int.from_bytes(stream[pos:pos + 8], "little")
        await RisingEdge(dut.clk)
        cyc += 1
        if valid and dut.in_ready.value:
            pos += 8
        if dut.we.value:
            a = int(dut.addr.value)
            assert a not in ram, f"coefficient {a} written twice"
            ram[a] = int(dut.wdata.value)
            writes += 1
        if dut.done.value:
            break
        assert cyc < 20000, "timeout"
    dut.in_valid.value = 0
    assert writes == N, f"{writes} writes, expected {N}"
    assert not dut.busy.value
    return [ram[i] for i in range(N)], cyc


@cocotb.test()
async def test_mlkem_seeds(dut):
    """SHAKE128(rho || j || i) for random rho: same polynomials as mlkem.sample_ntt"""
    await setup(dut)
    rng = random.Random(31)
    for n in range(24):
        seed = rng.randbytes(32) + bytes([n % 4, n // 4])
        stream = hashlib.shake_128(seed).digest(5 * 168)
        got, cyc = await run_one(dut, stream, rng, 0.0 if n < 4 else 0.3)
        assert got == m.sample_ntt(seed), f"seed {n}: mismatch"
        if n == 0:
            dut._log.info("no input gaps: %d cycles per polynomial", cyc)
    dut._log.info("24 seeds match mlkem.sample_ntt")


def synthetic(rng, ncand, last_pair=False):
    """Candidates with about 40 % rejects; optional ending where coefficient 256 is a d1 and d2 < q follows."""
    cands = []
    kept = 0
    while kept < N - 1 if last_pair else len(cands) < ncand:
        r = rng.random()
        v = (Q if r < 0.15 else rng.randrange(Q, 4096) if r < 0.35 else 4095 if r < 0.4
             else Q - 1 if r < 0.45 else 0 if r < 0.5 else rng.randrange(Q))
        cands.append(v)
        kept += v < Q
    if last_pair:
        if len(cands) % 2:                        # the 256th kept value must start a group
            cands.append(Q)
        cands += [Q - 1, 1234]                    # d1 = 256th coefficient, d2 = 1234 must be dropped
        cands += [rng.randrange(Q) for _ in range(30)]
    if len(cands) % 2:
        cands.append(0)
    stream = b"".join((cands[i] | cands[i + 1] << 12).to_bytes(3, "little") for i in range(0, len(cands), 2))
    return stream + bytes(-len(stream) % 8 + 16)


@cocotb.test()
async def test_many_rejects(dut):
    """Synthetic streams: about 40 % of the candidates are >= q (q, 4095, random), plus q - 1 and 0"""
    await setup(dut)
    rng = random.Random(32)
    for n in range(6):
        stream = synthetic(rng, 520)
        got, _ = await run_one(dut, stream, rng, 0.2)
        assert got == ref_sample(stream)[0], f"stream {n}: mismatch"
    dut._log.info("6 synthetic streams with many rejects match")


@cocotb.test()
async def test_last_coefficient_is_d1(dut):
    """The 256th coefficient is d1 of a group: d2 < q right after it must not be written"""
    await setup(dut)
    rng = random.Random(33)
    for n in range(4):
        stream = synthetic(rng, 0, last_pair=True)
        ref, _ = ref_sample(stream)
        assert ref[-1] == Q - 1
        got, _ = await run_one(dut, stream, rng, 0.1)
        assert got == ref, f"stream {n}: mismatch"
    dut._log.info("256th coefficient as d1: d2 dropped")


@cocotb.test()
async def test_restart(dut):
    """A start in the middle of a polynomial begins a new one"""
    await setup(dut)
    rng = random.Random(34)
    dut.start.value = 1
    await RisingEdge(dut.clk)
    dut.start.value = 0
    dut.in_valid.value = 1
    dut.in_data.value = rng.getrandbits(64)
    await ClockCycles(dut.clk, 20)
    dut.in_valid.value = 0
    seed = rng.randbytes(34)
    got, _ = await run_one(dut, hashlib.shake_128(seed).digest(5 * 168), rng, 0.0)
    assert got == m.sample_ntt(seed)
    dut._log.info("restart OK")
