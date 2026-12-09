# Whole board SoC in xsim with the behavioural MIG model: firmware receives 2 NIST cases over the UART
# into DDR3 and verifies them. Run from board/:  powershell -File sim\run_board_sim.ps1
# Needs fw/sim_app.hex (make -C fw sim) and sim/sim_uart.hex (python3 host/make_cases.py --tc 11 9 ...).
$ErrorActionPreference = "Stop"
$env:PATH = "C:\Xilinx\Vivado\2024.2\bin;$env:PATH"
$root = Split-Path -Parent $PSScriptRoot
$work = "$root\sim\xsim_work"
New-Item -ItemType Directory -Force $work | Out-Null
Push-Location $work
try {
    xvlog --nolog -sv "$root\..\soc\third_party\vexriscv\VexRiscv.v" `
        "$root\rtl\simpleuart.v" "$root\rtl\ddr3_arbiter.v" "$root\rtl\ddr3_wb_bridge.v" `
        "$root\rtl\board_core.v" "$root\sim\mig_ui_model.v" "$root\sim\tb_board.v"
    if ($LASTEXITCODE -ne 0) { throw "xvlog (Verilog)" }
    xvlog --nolog -sv "$root\..\keccak\keccak_round.sv" "$root\..\keccak\shake.sv" "$root\..\keccak\rej_sampler.sv" `
        "$root\..\ntt\tdp_ram.sv" "$root\..\ntt\poly_arith.sv" "$root\..\kem\kem_poly.sv" "$root\..\kem\kem_sampler.sv" `
        "$root\..\kem\kem_cbd.sv" "$root\..\trng\trng_src.sv" "$root\..\trng\trng_health.sv" "$root\..\trng\trng.sv" `
        "$root\..\aes\aes_sbox.sv" "$root\..\aes\aes_core.sv" "$root\..\aes\ghash.sv" "$root\..\soc\accel_dma.sv" "$root\..\soc\mldsa_accel.sv"
    if ($LASTEXITCODE -ne 0) { throw "xvlog (SystemVerilog)" }
    xelab --nolog -O3 -timescale 1ps/1ps work.tb_board -s board_sim
    if ($LASTEXITCODE -ne 0) { throw "xelab" }
    $out = xsim --nolog board_sim -R
    $out | Where-Object { $_ -notmatch "^\s*$|^#|xsim|Vivado|Copyright|Time resolution|run -all|exit" }
    if (-not ($out -match "TB PASS")) { exit 1 }
}
finally { Pop-Location }
