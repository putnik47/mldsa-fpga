# cocotb test for shake.sv: whole sponge in hardware, compared with hashlib.
# Random gaps on the input (in_valid) and random back-pressure on the output (out_ready).
import hashlib, random
import cocotb
from cocotb.clock import Clock
from cocotb.triggers import RisingEdge, ClockCycles

LENGTHS = [0, 1, 7, 8, 9, 135, 136, 137, 167, 168, 169, 336, 500]
OUTLEN = 300   # bytes; more than one rate block, so squeeze also permutes


async def setup(dut):
    cocotb.start_soon(Clock(dut.clk, 10, unit="ns").start())
    for s in ("start", "mode", "in_valid", "in_data", "in_bytes", "in_last", "out_ready"):
        getattr(dut, s).value = 0
    dut.rst.value = 1
    await ClockCycles(dut.clk, 3)
    dut.rst.value = 0
    await RisingEdge(dut.clk)


def to_words(msg):
    """Split into (data, nbytes, last). Empty message -> one empty last word."""
    if not msg:
        return [(0, 0, 1)]
    chunks = [msg[i:i + 8] for i in range(0, len(msg), 8)]
    return [(int.from_bytes(c, "little"), len(c), int(i == len(chunks) - 1)) for i, c in enumerate(chunks)]


async def send(dut, msg, rng):
    for data, n, last in to_words(msg):
        while rng.random() < 0.3:            # idle cycle
            dut.in_valid.value = 0
            await RisingEdge(dut.clk)
        dut.in_valid.value = 1
        dut.in_data.value = data
        dut.in_bytes.value = n
        dut.in_last.value = last
        while True:
            await RisingEdge(dut.clk)
            if dut.in_ready.value:           # value seen by the DUT at this edge
                break
    dut.in_valid.value = 0


async def receive(dut, nwords, rng):
    words = []
    while len(words) < nwords:
        ready = int(rng.random() < 0.7)
        dut.out_ready.value = ready
        await RisingEdge(dut.clk)
        if ready and dut.out_valid.value:
            words.append(int(dut.out_data.value))
    dut.out_ready.value = 0
    return b"".join(w.to_bytes(8, "little") for w in words)


async def run_one(dut, mode, msg, rng):
    dut.mode.value = mode
    dut.start.value = 1
    await RisingEdge(dut.clk)
    dut.start.value = 0
    rx = cocotb.start_soon(receive(dut, (OUTLEN + 7) // 8, rng))
    await send(dut, msg, rng)
    out = (await rx)[:OUTLEN]
    ref = (hashlib.shake_256 if mode else hashlib.shake_128)(msg).digest(OUTLEN)
    assert out == ref, f"SHAKE{256 if mode else 128} mismatch, message length {len(msg)}"


@cocotb.test()
async def test_shake128(dut):
    """SHAKE128, message lengths around the 168-byte rate"""
    await setup(dut)
    rng = random.Random(3)
    for n in LENGTHS:
        await run_one(dut, 0, bytes(rng.getrandbits(8) for _ in range(n)), rng)
    dut._log.info("SHAKE128 matches hashlib for %d lengths", len(LENGTHS))


@cocotb.test()
async def test_shake256(dut):
    """SHAKE256, message lengths around the 136-byte rate"""
    await setup(dut)
    rng = random.Random(4)
    for n in LENGTHS:
        await run_one(dut, 1, bytes(rng.getrandbits(8) for _ in range(n)), rng)
    dut._log.info("SHAKE256 matches hashlib for %d lengths", len(LENGTHS))


@cocotb.test()
async def test_restart(dut):
    """New start in the middle of squeezing; the next hash must still be correct"""
    await setup(dut)
    rng = random.Random(5)
    dut.start.value = 1
    await RisingEdge(dut.clk)
    dut.start.value = 0
    await send(dut, b"abandoned message", rng)
    await ClockCycles(dut.clk, 40)           # now squeezing, nobody reads
    await run_one(dut, 1, b"abc", rng)
    dut._log.info("restart OK")
