# cocotb test for ntt.sv against the FIPS 204 Python reference (mldsa_ref.py)
import random
import cocotb
from cocotb.clock import Clock
from cocotb.triggers import RisingEdge, FallingEdge, ClockCycles
from mldsa_ref import Q, N, ntt


async def setup(dut):
    cocotb.start_soon(Clock(dut.clk, 10, unit="ns").start())
    dut.start.value = 0
    dut.ext_we.value = 0
    dut.ext_addr.value = 0
    dut.ext_wdata.value = 0
    dut.rst.value = 1
    await ClockCycles(dut.clk, 3)
    dut.rst.value = 0
    await RisingEdge(dut.clk)


async def load(dut, poly):
    for i, c in enumerate(poly):
        dut.ext_we.value = 1
        dut.ext_addr.value = i
        dut.ext_wdata.value = c
        await RisingEdge(dut.clk)
    dut.ext_we.value = 0


async def dump(dut):
    out = []
    for i in range(N):
        dut.ext_addr.value = i
        await RisingEdge(dut.clk)      # RAM registers the read
        await FallingEdge(dut.clk)     # sample in the middle of the cycle
        out.append(int(dut.ext_rdata.value))
    return out


async def run_ntt(dut):
    dut.start.value = 1
    await RisingEdge(dut.clk)
    dut.start.value = 0
    cycles = 0
    while True:
        await FallingEdge(dut.clk)
        cycles += 1
        if not dut.busy.value:
            return cycles
        assert cycles < 10000, "timeout"


@cocotb.test()
async def test_ntt(dut):
    """Forward NTT of special and random polynomials vs the Python reference"""
    await setup(dut)
    rng = random.Random(7)
    delta = [1] + [0] * (N - 1)
    cases = {
        "zero":    [0] * N,
        "delta":   delta,                          # NTT(1) = all ones
        "all q-1": [Q - 1] * N,
        "ramp":    list(range(N)),
    }
    for i in range(10):
        cases[f"random {i}"] = [rng.randrange(Q) for _ in range(N)]
    for name, poly in cases.items():
        await load(dut, poly)
        cycles = await run_ntt(dut)
        got = await dump(dut)
        exp = ntt(poly)
        bad = [i for i in range(N) if got[i] != exp[i]]
        assert not bad, f"{name}: {len(bad)} wrong coefficients, first at {bad[0]}: got {got[bad[0]]}, expected {exp[bad[0]]}"
    dut._log.info("%d polynomials match the FIPS 204 reference, %d cycles per NTT", len(cases), cycles)
