# cocotb: run the SLH-DSA-SHAKE-256s Verify test firmware; exit code = number of wrong results
import cocotb
from cocotb.clock import Clock
from cocotb.triggers import RisingEdge, ClockCycles, First, Timer

MAX_NS = 4_000_000_000  # 400M cycles at 100 MHz


@cocotb.test()
async def test_slhdsa(dut):
    """SLH-DSA Verify firmware on NIST ACVP sigVer cases: accept or reject as NIST expects"""
    cocotb.start_soon(Clock(dut.clk, 10, unit="ns").start())
    dut.rst.value = 1
    await ClockCycles(dut.clk, 5)
    dut.rst.value = 0
    res = await First(RisingEdge(dut.exit_valid), RisingEdge(dut.trap), Timer(MAX_NS, unit="ns"))
    assert not dut.trap.value, "CPU trap"
    assert dut.exit_valid.value, "timeout: firmware did not finish"
    code = int(dut.exit_code.value)
    dut._log.info("firmware finished at %s, exit code %d", cocotb.utils.get_sim_time("ns"), code)
    assert code == 0, f"{code} wrong results"
