# cocotb: run the firmware on the SoC until it writes the exit register; exit code 0 = all checks passed
import cocotb
from cocotb.clock import Clock
from cocotb.triggers import RisingEdge, ClockCycles, First, Timer

MAX_NS = 20_000_000   # 2M cycles at 100 MHz


@cocotb.test()
async def test_firmware(dut):
    """Firmware on PicoRV32 drives SHAKE and poly_arith and checks results itself"""
    cocotb.start_soon(Clock(dut.clk, 10, unit="ns").start())
    dut.rst.value = 1
    await ClockCycles(dut.clk, 5)
    dut.rst.value = 0
    res = await First(RisingEdge(dut.exit_valid), RisingEdge(dut.trap), Timer(MAX_NS, unit="ns"))
    assert not dut.trap.value, "CPU trap"
    assert dut.exit_valid.value, "timeout: firmware did not finish"
    code = int(dut.exit_code.value)
    dut._log.info("firmware finished at %s, exit code %d", cocotb.utils.get_sim_time("ns"), code)
    assert code == 0, f"firmware reported {code} failed checks"
