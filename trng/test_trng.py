# cocotb test for trng.sv with the simulation model of the source ($urandom, no entropy): words of 32 samples
# become ready, reading one starts the next, and the health tests stay quiet on the model's output.
import cocotb
from cocotb.clock import Clock
from cocotb.triggers import RisingEdge, ClockCycles

DIV = 16


@cocotb.test()
async def test_words(dut):
    """Words appear every 32 x DIV cycles; take starts the next one; no health alarm"""
    cocotb.start_soon(Clock(dut.clk, 10, unit="ns").start())
    dut.en.value = 0
    dut.clear.value = 0
    dut.take.value = 0
    dut.rst.value = 1
    await ClockCycles(dut.clk, 3)
    dut.rst.value = 0
    await ClockCycles(dut.clk, 200)
    assert not dut.ready.value, "word ready with the source off"
    dut.en.value = 1
    words = []
    for _ in range(64):
        cyc = 0
        while not dut.ready.value:
            await RisingEdge(dut.clk)
            cyc += 1
            assert cyc < 32 * DIV + 50, "timeout"
        words.append(int(dut.data.value))
        dut.take.value = 1
        await RisingEdge(dut.clk)
        dut.take.value = 0
        await RisingEdge(dut.clk)
    assert len(set(words)) == len(words), "repeated words"
    ones = sum(bin(w).count("1") for w in words)
    assert 800 < ones < 1250, f"{ones} ones in 2048 samples"
    assert not dut.rct_fail.value and not dut.apt_fail.value
    dut._log.info("64 words, %d ones of 2048, about %d cycles per word", ones, cyc)
