# cocotb test for poly_arith.sv: NTT, INTT, pointwise product and a full polynomial multiplication
import random
import cocotb
from cocotb.clock import Clock
from cocotb.triggers import RisingEdge, FallingEdge, ClockCycles
from mldsa_ref import Q, N, ntt, intt, negacyclic_mul

OP_NTT, OP_INTT, OP_PWM = 0, 1, 2
RAM_A, RAM_B = 0, 1
# pipelined: one butterfly or element per cycle, 5 cycles to drain the pipeline after each pass
NTT_CYCLES, INTT_CYCLES, PWM_CYCLES = 8 * 133 + 1, 8 * 133 + 261 + 1, 261 + 1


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
    fixed = [[0] * N, [1] + [0] * (N - 1), [Q - 1] * N, list(range(N))]
    return fixed + [[rng.randrange(Q) for _ in range(N)] for _ in range(count)]


@cocotb.test()
async def test_ntt(dut):
    """Forward NTT vs reference"""
    await setup(dut)
    guard = [random.Random(21).randrange(Q) for _ in range(N)]
    await load(dut, RAM_B, guard)
    for idx, p in enumerate(polys(random.Random(11), 6)):
        await load(dut, RAM_A, p)
        cyc = await run(dut, OP_NTT)
        check(f"NTT poly {idx}", await dump(dut), ntt(p))
        assert cyc == NTT_CYCLES, f"NTT took {cyc} cycles, expected {NTT_CYCLES}"
    check("RAM B after NTT", await dump(dut, RAM_B), guard)
    dut._log.info("NTT OK, %d cycles", cyc)


@cocotb.test()
async def test_intt(dut):
    """Inverse NTT vs reference"""
    await setup(dut)
    guard = [random.Random(22).randrange(Q) for _ in range(N)]
    await load(dut, RAM_B, guard)
    for idx, p in enumerate(polys(random.Random(12), 6)):
        await load(dut, RAM_A, p)
        cyc = await run(dut, OP_INTT)
        check(f"INTT poly {idx}", await dump(dut), intt(p))
        assert cyc == INTT_CYCLES, f"INTT took {cyc} cycles, expected {INTT_CYCLES}"
    check("RAM B after INTT", await dump(dut, RAM_B), guard)
    dut._log.info("INTT OK, %d cycles", cyc)


@cocotb.test()
async def test_pwm(dut):
    """Pointwise product vs reference; RAM B must stay unchanged"""
    await setup(dut)
    rng = random.Random(13)
    for idx in range(6):
        a = [rng.randrange(Q) for _ in range(N)]
        b = [rng.randrange(Q) for _ in range(N)]
        if idx == 0:
            a, b = [Q - 1] * N, [Q - 1] * N
        await load(dut, RAM_A, a)
        await load(dut, RAM_B, b)
        cyc = await run(dut, OP_PWM)
        check(f"PWM {idx}", await dump(dut), [x * y % Q for x, y in zip(a, b)])
        check(f"RAM B {idx}", await dump(dut, RAM_B), b)
        assert cyc == PWM_CYCLES, f"PWM took {cyc} cycles, expected {PWM_CYCLES}"
    dut._log.info("PWM OK, %d cycles", cyc)


@cocotb.test()
async def test_poly_mul(dut):
    """c = a*b in Z_q[X]/(X^256+1): NTT(b) -> RAM B, NTT(a), PWM, INTT; compare with schoolbook"""
    await setup(dut)
    rng = random.Random(14)
    for idx in range(3):
        a = [rng.randrange(Q) for _ in range(N)]
        b = [rng.randrange(Q) for _ in range(N)]
        await load(dut, RAM_A, b)
        await run(dut, OP_NTT)
        b_hat = await dump(dut)
        await load(dut, RAM_B, b_hat)
        await load(dut, RAM_A, a)
        total = 0
        for op in (OP_NTT, OP_PWM, OP_INTT):
            total += await run(dut, op)
        check(f"poly mul {idx}", await dump(dut), negacyclic_mul(a, b))
    dut._log.info("polynomial multiplication OK, NTT+PWM+INTT = %d cycles", total)
