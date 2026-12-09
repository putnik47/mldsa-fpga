# cocotb test for trng_health.sv: the SP 800-90B health tests exactly at their cutoffs.
import random

import cocotb
from cocotb.clock import Clock
from cocotb.triggers import RisingEdge, ClockCycles

RCT_C, APT_C, W = 41, 793, 1024


async def setup(dut):
    cocotb.start_soon(Clock(dut.clk, 10, unit="ns").start())
    dut.valid.value = 0
    dut.bit_in.value = 0
    dut.clear.value = 0
    dut.rst.value = 1
    await ClockCycles(dut.clk, 3)
    dut.rst.value = 0
    await RisingEdge(dut.clk)


async def clear(dut):
    dut.clear.value = 1
    await RisingEdge(dut.clk)
    dut.clear.value = 0
    await RisingEdge(dut.clk)


async def feed(dut, bits):
    for b in bits:
        dut.valid.value = 1
        dut.bit_in.value = b
        await RisingEdge(dut.clk)
    dut.valid.value = 0
    await RisingEdge(dut.clk)
    return int(dut.rct_fail.value), int(dut.apt_fail.value)


def alternating(n, start):
    return [(start + i) % 2 for i in range(n)]


@cocotb.test()
async def test_random_no_alarm(dut):
    """200 000 random samples: no failure"""
    await setup(dut)
    rng = random.Random(51)
    assert await feed(dut, [rng.getrandbits(1) for _ in range(200_000)]) == (0, 0)
    dut._log.info("200 000 random samples, no alarm")


@cocotb.test()
async def test_rct_cutoff(dut):
    """RCT_C - 1 equal samples in a row pass, RCT_C fail; clear restarts"""
    await setup(dut)
    for v in (0, 1):
        await clear(dut)
        assert await feed(dut, [1 - v] + [v] * (RCT_C - 1) + [1 - v]) == (0, 0), f"{RCT_C - 1} x {v} failed"
        await clear(dut)
        assert (await feed(dut, [1 - v] + [v] * RCT_C))[0] == 1, f"{RCT_C} x {v} passed"
    await clear(dut)
    assert await feed(dut, alternating(100, 0)) == (0, 0), "clear did not reset"
    dut._log.info("RCT: %d in a row pass, %d fail", RCT_C - 1, RCT_C)


def apt_window(rng, ref, count):
    """A window of W samples starting with ref, with ref exactly count times, no long runs."""
    # spread the other value evenly (Bresenham), with a random phase, so no run comes near RCT_C
    others, phase = W - count, rng.randrange(W - 1)
    rest = [1 - ref if ((i + 1 + phase) * others) // (W - 1) != ((i + phase) * others) // (W - 1) else ref
            for i in range(W - 1)]
    win = [ref] + rest
    assert win.count(ref) == count, (win.count(ref), count)
    run = 1
    for i in range(1, len(win)):                # check runs
        run = run + 1 if win[i] == win[i - 1] else 1
        assert run < RCT_C
    return win


@cocotb.test()
async def test_apt_cutoff(dut):
    """Reference value APT_C - 1 times in a window passes, APT_C times fails"""
    await setup(dut)
    rng = random.Random(52)
    for ref in (0, 1):
        await clear(dut)
        warm = alternating(W, 0)                # one balanced window first
        assert await feed(dut, warm + apt_window(rng, ref, APT_C - 1) + alternating(W, 1)) == (0, 0)
        await clear(dut)
        assert await feed(dut, warm + apt_window(rng, ref, APT_C)) == (0, 1), f"APT_C x {ref} passed"
    dut._log.info("APT: %d of %d pass, %d fail", APT_C - 1, W, APT_C)
