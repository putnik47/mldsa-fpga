# cocotb test for kem_poly.sv against the FIPS 203 model (verify/mlkem.py, itself checked against NIST ACVP).
import random

import cocotb
from cocotb.clock import Clock
from cocotb.triggers import RisingEdge, FallingEdge, ClockCycles

import kem_ref  # noqa: F401  (puts verify/ on the path)
import mlkem as m
from kem_ref import Q, N, ntt, intt, multiply_ntts, negacyclic_mul

OP_NTT, OP_INTT, OP_BCM = 0, 1, 2
RAM_A, RAM_B = 0, 1
# pipelined: one multiply per cycle, 6 cycles to drain after each pass; 7 layers + an element pass, or
# 5 element passes over the pairs for BaseCaseMultiply
NTT_CYCLES = INTT_CYCLES = 7 * 134 + 262 + 1
BCM_CYCLES = 5 * 134 + 1


async def setup(dut):
    cocotb.start_soon(Clock(dut.clk, 10, unit="ns").start())
    for s in ("start", "op", "ext_sel", "ext_we", "ext_addr", "ext_wdata"):
        getattr(dut, s).value = 0
    dut.rst.value = 1
    await ClockCycles(dut.clk, 3)
    dut.rst.value = 0
    await RisingEdge(dut.clk)


async def load(dut, ram, poly):
    dut.ext_sel.value = ram
    for i, c in enumerate(poly):
        dut.ext_we.value = 1
        dut.ext_addr.value = i
        dut.ext_wdata.value = c
        await RisingEdge(dut.clk)
    dut.ext_we.value = 0


async def dump(dut, ram=RAM_A):
    dut.ext_sel.value = ram
    out = []
    for i in range(N):
        dut.ext_addr.value = i
        await RisingEdge(dut.clk)
        await FallingEdge(dut.clk)
        out.append(int(dut.ext_rdata.value))
    return out


async def run(dut, op):
    dut.op.value = op
    dut.start.value = 1
    await RisingEdge(dut.clk)
    dut.start.value = 0
    cycles = 0
    while True:
        await FallingEdge(dut.clk)
        cycles += 1
        if not dut.busy.value:
            return cycles
        assert cycles < 20000, "timeout"


def check(name, got, exp):
    bad = [i for i in range(N) if got[i] != exp[i]]
    assert not bad, f"{name}: {len(bad)} wrong, first at {bad[0]}: got {got[bad[0]]}, expected {exp[bad[0]]}"


def polys(rng, count):
    fixed = [[0] * N, [1] + [0] * (N - 1), [Q - 1] * N, [i % Q for i in range(N)]]
    return fixed + [[rng.randrange(Q) for _ in range(N)] for _ in range(count)]


@cocotb.test()
async def test_ntt(dut):
    """NTT (FIPS 203 Algorithm 9) vs the model"""
    await setup(dut)
    guard = [random.Random(31).randrange(Q) for _ in range(N)]
    await load(dut, RAM_B, guard)
    for idx, p in enumerate(polys(random.Random(21), 6)):
        await load(dut, RAM_A, p)
        cyc = await run(dut, OP_NTT)
        check(f"NTT poly {idx}", await dump(dut), ntt(p))
        assert cyc == NTT_CYCLES, f"NTT took {cyc} cycles, expected {NTT_CYCLES}"
    check("RAM B after NTT", await dump(dut, RAM_B), guard)
    dut._log.info("NTT OK, %d cycles", cyc)


@cocotb.test()
async def test_intt(dut):
    """Inverse NTT (Algorithm 10) vs the model"""
    await setup(dut)
    guard = [random.Random(32).randrange(Q) for _ in range(N)]
    await load(dut, RAM_B, guard)
    for idx, p in enumerate(polys(random.Random(22), 6)):
        await load(dut, RAM_A, p)
        cyc = await run(dut, OP_INTT)
        check(f"INTT poly {idx}", await dump(dut), intt(p))
        assert cyc == INTT_CYCLES, f"INTT took {cyc} cycles, expected {INTT_CYCLES}"
    check("RAM B after INTT", await dump(dut, RAM_B), guard)
    dut._log.info("INTT OK, %d cycles", cyc)


@cocotb.test()
async def test_bcm(dut):
    """BaseCaseMultiply (Algorithms 11, 12) vs the model; RAM B must stay unchanged"""
    await setup(dut)
    rng = random.Random(23)
    for idx in range(8):
        a = [rng.randrange(Q) for _ in range(N)]
        b = [rng.randrange(Q) for _ in range(N)]
        if idx == 0:
            a, b = [Q - 1] * N, [Q - 1] * N          # largest products and sums
        if idx == 1:
            a, b = [0] * N, [rng.randrange(Q) for _ in range(N)]
        await load(dut, RAM_A, a)
        await load(dut, RAM_B, b)
        cyc = await run(dut, OP_BCM)
        check(f"BCM {idx}", await dump(dut), multiply_ntts(a, b))
        check(f"RAM B {idx}", await dump(dut, RAM_B), b)
        assert cyc == BCM_CYCLES, f"BCM took {cyc} cycles, expected {BCM_CYCLES}"
    dut._log.info("BaseCaseMultiply OK, %d cycles", cyc)


@cocotb.test()
async def test_poly_mul(dut):
    """c = a*b in Z_q[X]/(X^256+1): NTT(b) -> RAM B, NTT(a), BCM, INTT; compare with schoolbook"""
    await setup(dut)
    rng = random.Random(24)
    for idx in range(3):
        a = [rng.randrange(Q) for _ in range(N)]
        b = [rng.randrange(Q) for _ in range(N)]
        await load(dut, RAM_A, b)
        await run(dut, OP_NTT)
        b_hat = await dump(dut)
        await load(dut, RAM_B, b_hat)
        await load(dut, RAM_A, a)
        total = 0
        for op in (OP_NTT, OP_BCM, OP_INTT):
            total += await run(dut, op)
        check(f"poly mul {idx}", await dump(dut), negacyclic_mul(a, b))
    dut._log.info("polynomial multiplication OK, NTT+BCM+INTT = %d cycles", total)


@cocotb.test()
async def test_mlkem768_keygen(dut):
    """ML-KEM-768 K-PKE.KeyGen: every NTT and product of t_hat = A_hat o s_hat + e_hat in hardware,
    sampling and additions in Python; the encoded key must equal the model's ek"""
    await setup(dut)
    k, eta1 = m.PARAMS["ML-KEM-768"][:2]
    seed = bytes(range(64))
    rho, sigma = m.G(seed[:32] + bytes([k]))
    a_hat = m.expand_a(k, rho)
    s = [m.sample_cbd(eta1, m.PRF(eta1, sigma, n)) for n in range(k)]
    e = [m.sample_cbd(eta1, m.PRF(eta1, sigma, k + n)) for n in range(k)]

    async def hw_ntt(p):
        await load(dut, RAM_A, p)
        await run(dut, OP_NTT)
        return await dump(dut)

    s_hat = [await hw_ntt(p) for p in s]
    e_hat = [await hw_ntt(p) for p in e]
    t_hat = []
    for i in range(k):
        acc = e_hat[i]
        for j in range(k):
            await load(dut, RAM_A, a_hat[i][j])
            await load(dut, RAM_B, s_hat[j])
            await run(dut, OP_BCM)
            acc = m.add(acc, await dump(dut))
        t_hat.append(acc)
    ek = b"".join(m.byte_encode(12, p) for p in t_hat) + rho
    ek_ref, _ = m.keygen("ML-KEM-768", seed)
    assert ek == ek_ref, "ML-KEM-768 encapsulation key differs from the model"
    dut._log.info("ML-KEM-768 ek from hardware NTT/BCM equals the model (%d bytes)", len(ek))
