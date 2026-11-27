# cocotb test for keccak_f1600: (1) permutation vs Python model, (2) SHAKE128 vs hashlib
import hashlib, random
import cocotb
from cocotb.clock import Clock
from cocotb.triggers import RisingEdge, ClockCycles

M64 = (1 << 64) - 1

def rotl(v, n):
    return ((v << n) | (v >> (64 - n))) & M64 if n else v

def ref_constants():
    """Rotation offsets and round constants derived from the FIPS 202 algorithms (not copied tables)."""
    rot = [[0] * 5 for _ in range(5)]
    x, y = 1, 0
    for t in range(24):
        rot[x][y] = ((t + 1) * (t + 2) // 2) % 64
        x, y = y, (2 * x + 3 * y) % 5
    def rc_bit(t):
        r = 1
        for _ in range(t % 255):
            r <<= 1
            if r & 0x100:
                r ^= 0x171
        return r & 1
    rcs = []
    for i in range(24):
        rc = 0
        for j in range(7):
            rc |= rc_bit(j + 7 * i) << ((1 << j) - 1)
        rcs.append(rc)
    return rot, rcs

ROT, RC = ref_constants()

def keccak_f(state):
    a = [[(state >> (64 * (x + 5 * y))) & M64 for y in range(5)] for x in range(5)]
    for rnd in range(24):
        c = [a[x][0] ^ a[x][1] ^ a[x][2] ^ a[x][3] ^ a[x][4] for x in range(5)]
        d = [c[(x - 1) % 5] ^ rotl(c[(x + 1) % 5], 1) for x in range(5)]
        b = [[0] * 5 for _ in range(5)]
        for x in range(5):
            for y in range(5):
                b[y][(2 * x + 3 * y) % 5] = rotl(a[x][y] ^ d[x], ROT[x][y])
        a = [[b[x][y] ^ (~b[(x + 1) % 5][y] & b[(x + 2) % 5][y]) for y in range(5)] for x in range(5)]
        a[0][0] ^= RC[rnd]
    return sum(a[x][y] << (64 * (x + 5 * y)) for x in range(5) for y in range(5))

async def setup(dut):
    cocotb.start_soon(Clock(dut.clk, 10, unit="ns").start())
    dut.start.value = 0
    dut.state_in.value = 0
    dut.rst.value = 1
    await ClockCycles(dut.clk, 3)
    dut.rst.value = 0
    await RisingEdge(dut.clk)

async def permute(dut, state):
    dut.state_in.value = state
    dut.start.value = 1
    await RisingEdge(dut.clk)
    dut.start.value = 0
    cycles = 0
    while True:
        await RisingEdge(dut.clk)
        cycles += 1
        if dut.done.value:
            break
        assert cycles < 100, "timeout"
    return int(dut.state_out.value), cycles

@cocotb.test()
async def test_permutation(dut):
    """Zero state and random states vs the Python model"""
    await setup(dut)
    rng = random.Random(1)
    for s in [0] + [rng.getrandbits(1600) for _ in range(20)]:
        got, cycles = await permute(dut, s)
        assert got == keccak_f(s), f"mismatch for input {s:#x}"
    dut._log.info("21 permutations match, %d cycles each", cycles)

@cocotb.test()
async def test_shake128(dut):
    """SHAKE128 sponge in Python, permutation in hardware; compare with hashlib"""
    await setup(dut)
    rate = 168  # bytes for SHAKE128
    rng = random.Random(2)
    for mlen in [0, 1, 3, 167, 168, 169, 500]:
        msg = bytes(rng.getrandbits(8) for _ in range(mlen))
        outlen = 300
        p = bytearray(msg) + b"\x1f"
        p += b"\x00" * (-len(p) % rate)
        p[-1] |= 0x80
        st = 0
        for i in range(0, len(p), rate):
            st ^= int.from_bytes(p[i:i + rate], "little")
            st, _ = await permute(dut, st)
        out = b""
        while True:
            out += st.to_bytes(200, "little")[:rate]
            if len(out) >= outlen:
                break
            st, _ = await permute(dut, st)
        assert out[:outlen] == hashlib.shake_128(msg).digest(outlen), f"SHAKE128 mismatch, len {mlen}"
    dut._log.info("SHAKE128 matches hashlib for 7 message lengths")
