# cocotb test for kem_cbd.sv (SamplePolyCBD_eta after the hash) against verify/mlkem.sample_cbd.
# Streams are PRF_eta(s, b) = SHAKE256(s || b) for random s, for eta = 2 and 3, with and without random gaps
# on the input; plus all-zero and all-one streams (every coefficient 0, as x = y) and a stream where every
# coefficient is -eta or +eta, and a restart in the middle of a polynomial.
import random

import cocotb
from cocotb.clock import Clock
from cocotb.triggers import RisingEdge, ClockCycles

import kem_ref  # noqa: F401  (puts verify/ on the path)
import mlkem as m
from kem_ref import Q, N


async def setup(dut):
    cocotb.start_soon(Clock(dut.clk, 10, unit="ns").start())
    dut.start.value = 0
    dut.eta3.value = 0
    dut.in_valid.value = 0
    dut.in_data.value = 0
    dut.rst.value = 1
    await ClockCycles(dut.clk, 3)
    dut.rst.value = 0
    await RisingEdge(dut.clk)


async def run_one(dut, eta, stream, rng, gap):
    """Feed the stream (64 eta bytes, then extra words) and collect the RAM writes."""
    stream = stream + bytes(64)                   # SHAKE keeps squeezing: extra words must not be taken
    ram, writes, taken = {}, 0, 0
    dut.eta3.value = int(eta == 3)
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
            taken += 1
        if dut.we.value:
            a = int(dut.addr.value)
            assert a not in ram, f"coefficient {a} written twice"
            ram[a] = int(dut.wdata.value)
            writes += 1
        if dut.done.value:
            break
        assert cyc < 5000, "timeout"
    dut.in_valid.value = 0
    assert writes == N, f"{writes} writes, expected {N}"
    assert taken == 8 * eta, f"{taken} input words taken, expected {8 * eta}"
    assert not dut.busy.value
    return [ram[i] for i in range(N)], cyc


@cocotb.test()
async def test_prf_streams(dut):
    """PRF_eta(s, b) for random s: same polynomials as mlkem.sample_cbd, eta = 2 and 3"""
    await setup(dut)
    rng = random.Random(41)
    for n in range(24):
        eta = 2 if n % 2 == 0 else 3
        s, b = rng.randbytes(32), n
        stream = m.PRF(eta, s, b)
        got, cyc = await run_one(dut, eta, stream, rng, 0.0 if n < 4 else 0.3)
        assert got == m.sample_cbd(eta, stream), f"stream {n} (eta {eta}): mismatch"
        if n < 2:
            dut._log.info("eta %d, no input gaps: %d cycles per polynomial", eta, cyc)
    dut._log.info("24 PRF streams match mlkem.sample_cbd")


@cocotb.test()
async def test_edge_values(dut):
    """All zeros, all ones (x = y: every coefficient 0) and the extremes -eta and +eta"""
    await setup(dut)
    rng = random.Random(42)
    for eta in (2, 3):
        n = 64 * eta
        for name, stream in (("zeros", bytes(n)), ("ones", b"\xff" * n)):
            got, _ = await run_one(dut, eta, stream, rng, 0.2)
            assert got == [0] * N, f"eta {eta} {name}"
        # x = eta, y = 0 (+eta) and x = 0, y = eta (-eta = q - eta), alternating
        bits = []
        for i in range(N):
            hi_lo = [1] * eta + [0] * eta if i % 2 == 0 else [0] * eta + [1] * eta
            bits += hi_lo
        stream = int("".join(map(str, reversed(bits))), 2).to_bytes(n, "little")
        got, _ = await run_one(dut, eta, stream, rng, 0.2)
        assert got == m.sample_cbd(eta, stream)
        assert got[:2] == [eta, Q - eta]
    dut._log.info("edge values OK")


@cocotb.test()
async def test_restart(dut):
    """A start in the middle of a polynomial begins a new one (and may change eta)"""
    await setup(dut)
    rng = random.Random(43)
    dut.eta3.value = 1
    dut.start.value = 1
    await RisingEdge(dut.clk)
    dut.start.value = 0
    dut.in_valid.value = 1
    dut.in_data.value = rng.getrandbits(64)
    await ClockCycles(dut.clk, 20)
    dut.in_valid.value = 0
    stream = m.PRF(2, rng.randbytes(32), 7)
    got, _ = await run_one(dut, 2, stream, rng, 0.0)
    assert got == m.sample_cbd(2, stream)
    dut._log.info("restart OK")
