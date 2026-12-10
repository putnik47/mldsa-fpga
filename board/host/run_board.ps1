# Run ML-DSA-44 (or -Level 65 / 87) Verify on the Arty A7-35T: program the FPGA (resets the CPU into the boot loader),
# send the application over UART, then the NIST case file, and print / save what the board reports.
# Run from board/:  powershell -File host\run_board.ps1 [-Level 44|65|87] [-Port COM4] [-NoProgram]
# Needs: build/board_top.bit (build_bitstream.tcl), fw/app.bin or app_65.bin / app_87.bin (make -C fw all),
#        host/cases.bin or cases_65.bin / cases_87.bin (python3 host/make_cases.py [--level 65|87]).
param(
    [ValidateSet(44, 65, 87)][int]$Level = 44,
    [string]$Port    = "COM4",
    [string]$BitFile = "build\board_top.bit",
    [string]$AppBin  = $(if ($Level -eq 44) { "fw\app.bin" } else { "fw\app_$Level.bin" }),
    [string]$Cases   = $(if ($Level -eq 44) { "host\cases.bin" } else { "host\cases_$Level.bin" }),
    [string]$Log     = $(if ($Level -eq 44) { "host\board_log.txt" } else { "host\board_log_$Level.txt" }),
    [switch]$NoProgram     # the board has just been reset by hand and printed BOOT in no other terminal
)
$ErrorActionPreference = "Stop"
$vivado = "C:\Xilinx\Vivado\2024.2\bin\vivado.bat"

function Wait-For($sp, [string]$pattern, [int]$seconds, [ref]$seen) {
    $deadline = (Get-Date).AddSeconds($seconds)
    while ($seen.Value -notmatch $pattern -and (Get-Date) -lt $deadline) {
        $chunk = $sp.ReadExisting()
        if ($chunk) { Write-Host -NoNewline $chunk; $seen.Value += $chunk }
        Start-Sleep -Milliseconds 20
    }
    if ($seen.Value -notmatch $pattern) { throw "no '$pattern' from the board within $seconds s" }
}

$app  = [System.IO.File]::ReadAllBytes($AppBin)
$data = [System.IO.File]::ReadAllBytes($Cases)
if ($app.Length -gt 0xFFFF) { throw "application is too large for the 16-bit length of the boot loader: $($app.Length) bytes" }

$sp = New-Object System.IO.Ports.SerialPort $Port, 115200, ([System.IO.Ports.Parity]::None), 8, ([System.IO.Ports.StopBits]::One)
$sp.ReadTimeout = 1000
$sp.WriteBufferSize = 65536
$sp.Open()
try {
    $sp.DiscardInBuffer()
    if (-not $NoProgram) {
        Write-Host "=== programming the FPGA (this also resets the CPU) ==="
        & $vivado -mode batch -source program_fpga.tcl -nolog -nojournal -tclargs $BitFile | Out-Null
        if ($LASTEXITCODE -ne 0) { throw "program_fpga.tcl failed" }
    }
    $seen = ""
    Write-Host "=== waiting for the boot loader ==="
    Wait-For $sp "BOOT" 15 ([ref]$seen)

    # the UART receive register has no overrun protection: send only after BOOT / READY has been seen
    $sp.Write([byte[]]@(($app.Length -band 0xFF), (($app.Length -shr 8) -band 0xFF)), 0, 2)
    $sp.Write($app, 0, $app.Length)
    Write-Host "`n=== application sent: $($app.Length) bytes ==="
    Wait-For $sp "READY" 15 ([ref]$seen)

    $len = $data.Length
    $sp.Write([byte[]]@([byte][char]'T'), 0, 1)                  # test command
    $sp.Write([BitConverter]::GetBytes([uint32]$len), 0, 4)
    $t0 = Get-Date
    for ($o = 0; $o -lt $len; $o += 4096) {
        $n = [Math]::Min(4096, $len - $o)
        $sp.Write($data, $o, $n)
        $chunk = $sp.ReadExisting(); if ($chunk) { Write-Host -NoNewline $chunk; $seen += $chunk }
    }
    Write-Host "`n=== case file sent: $len bytes in $([int]((Get-Date) - $t0).TotalSeconds) s ==="
    Wait-For $sp "RESULT: \w+ \d+/\d+" 120 ([ref]$seen)
    Start-Sleep -Milliseconds 200
    $seen += $sp.ReadExisting()
    Write-Host ""
    # from BOOT on: before the FPGA is programmed, the design from the SPI flash may also print on the UART
    Set-Content -Path $Log -Value $seen.Substring($seen.IndexOf("BOOT")) -Encoding ascii
    Write-Host "=== log saved to $Log ==="
} finally {
    $sp.Close()
}
