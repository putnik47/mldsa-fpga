# cocotb test for rej_sampler.sv (RejNTTPoly after the hash).
# Input words come from hashlib SHAKE128 (compared with verify/mldsa44.rej_ntt_poly) and from
# a synthetic stream where many 3-byte groups are >= q, so the reject path is exercised a lot.
# Random gaps on the input stream.
import hashlib, os, random, sys
import cocotb
from cocotb.clock import Clock
from cocotb.triggers import RisingEdge, ClockCycles

sys.path.insert(0, os.path.join(os.path.dirname(os.path.abspath(__file__)), "..", "verify"))
import mldsa44 as m   # noqa: E402

Q, N = 8380417, 256


def ref_sample(stream):
    """Kept values and the number of 3-byte groups used."""
    out, i = [], 0
    while len(out) < N:
        z = stream[i] | stream[i + 1] << 8 | (stream[i + 2] & 0x7F) << 16
        i += 3
        if z < Q:
            out.append(z)
    return out, i // 3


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
            ram[int(dut.addr.value)] = int(dut.wdata.value)
            writes += 1
        if dut.done.value:
            break
        assert cyc < 20000, "timeout"
    dut.in_valid.value = 0
    assert writes == N, f"{writes} writes, expected {N}"
    assert not dut.busy.value
    return [ram[i] for i in range(N)], cyc


async def setup(dut):
    cocotb.start_soon(Clock(dut.clk, 10, unit="ns").start())
    dut.start.value = 0
    dut.in_valid.value = 0
    dut.in_data.value = 0
    dut.rst.value = 1
    await ClockCycles(dut.clk, 3)
    dut.rst.value = 0
    await RisingEdge(dut.clk)


@cocotb.test()
async def test_shake_seeds(dut):
    """SHAKE128(rho || s || r) output: same polynomials as the Python model of ExpandA"""
    await setup(dut)
    rng = random.Random(5)
    rejects = 0
    for n in range(24):
        seed = bytes(rng.getrandbits(8) for _ in range(32)) + bytes([n % 4, n // 4])
        stream = hashlib.shake_128(seed).digest(8 * 168)
        gap = 0.0 if n < 4 else 0.3
        got, cyc = await run_one(dut, stream, rng, gap)
        assert got == m.rej_ntt_poly(seed), f"seed {n}: mismatch"
        rejects += ref_sample(stream)[1] - N
        if n == 0:
            dut._log.info("no input gaps: %d cycles per polynomial", cyc)
    dut._log.info("24 seeds match mldsa44.rej_ntt_poly, %d groups rejected in total", rejects)


@cocotb.test()
async def test_many_rejects(dut):
    """Synthetic stream: about 40 % of the groups are >= q (including z = q exactly and bit 23 set)"""
    await setup(dut)
    rng = random.Random(9)
    for n in range(6):
        groups = []
        for _ in range(600):
            r = rng.random()
            if r < 0.15:
                z = Q                                     # smallest rejected value
            elif r < 0.4:
                z = rng.randrange(Q, 1 << 23)
            elif r < 0.45:
                z = Q - 1                                 # largest kept value
            else:
                z = rng.randrange(Q)
            z |= rng.getrandbits(1) << 23                 # bit 23 must be ignored
            groups.append(z.to_bytes(3, "little"))
        stream = b"".join(groups)
        stream += bytes(-len(stream) % 8)
        got, _ = await run_one(dut, stream, rng, 0.2)
        assert got == ref_sample(stream)[0], f"stream {n}: mismatch"
    dut._log.info("6 synthetic streams with many rejects match")
