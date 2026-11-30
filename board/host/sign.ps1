# Sign a file with ML-DSA-44 on the Arty A7-35T.
# Run from board/:  powershell -File host\sign.ps1 -File <document> [-Port COM4] [-NoProgram]
#   1. programs the FPGA and sends the application (skip with -NoProgram if the application already runs)
#   2. KeyGen on the board from the seed in host\keys\seed.bin (32 random bytes, made on the first run)
#      -> host\keys\pk.bin
#   3. sends the document, the board signs it (pure ML-DSA, empty context, deterministic)
#      -> <document>.sig (2420 bytes)
# Check the result with host/check_signature.sh (Python model and OpenSSL 3.5).
# The seed is made on the laptop, so in this demo the secret key is not only on the board.
param(
    [Parameter(Mandatory = $true)][string]$File,
    [string]$Port    = "COM4",
    [string]$BitFile = "build\board_top.bit",
    [string]$AppBin  = "fw\app.bin",
    [switch]$NoProgram
)
$ErrorActionPreference = "Stop"
$vivado = "C:\Xilinx\Vivado\2024.2\bin\vivado.bat"
$keys = "host\keys"
New-Item -ItemType Directory -Force $keys | Out-Null

function Wait-For($sp, [string]$pattern, [int]$seconds, [ref]$seen) {
    $deadline = (Get-Date).AddSeconds($seconds)
    while ($seen.Value -notmatch $pattern -and (Get-Date) -lt $deadline) {
        $chunk = $sp.ReadExisting()
        if ($chunk) { $seen.Value += $chunk }
        Start-Sleep -Milliseconds 20
    }
    if ($seen.Value -notmatch $pattern) { throw "no '$pattern' from the board within $seconds s" }
}

$seedFile = "$keys\seed.bin"
if (-not (Test-Path $seedFile)) {
    $seed = New-Object byte[] 32
    [System.Security.Cryptography.RandomNumberGenerator]::Create().GetBytes($seed)
    [System.IO.File]::WriteAllBytes((Join-Path (Get-Location) $seedFile), $seed)
    Write-Host "new key seed: $seedFile"
}
$seed = [System.IO.File]::ReadAllBytes((Join-Path (Get-Location) $seedFile))
$data = [System.IO.File]::ReadAllBytes((Resolve-Path $File))

# Program the FPGA before the serial port is opened: with the port open, Vivado may not find the JTAG
# target of the same FTDI chip. The boot loader prints BOOT and then waits for the application without
# a time limit, so a missed BOOT line does no harm.
if (-not $NoProgram) {
    Write-Host "=== programming the FPGA ==="
    & $vivado -mode batch -source program_fpga.tcl -nolog -nojournal -tclargs $BitFile | Out-Null
    if ($LASTEXITCODE -ne 0) { throw "program_fpga.tcl failed" }
}
$sp = New-Object System.IO.Ports.SerialPort $Port, 115200, ([System.IO.Ports.Parity]::None), 8, ([System.IO.Ports.StopBits]::One)
$sp.ReadTimeout = 1000
$sp.WriteBufferSize = 65536
# right after programming the port can stay busy for a few seconds while Vivado closes the cable
for ($try = 1; ; $try++) {
    try { $sp.Open(); break }
    catch { if ($try -ge 30) { throw }; Start-Sleep -Seconds 1 }
}
try {
    $sp.DiscardInBuffer()
    $seen = ""
    if (-not $NoProgram) {
        Write-Host "=== sending the application ==="
        Start-Sleep -Milliseconds 500
        $app = [System.IO.File]::ReadAllBytes((Join-Path (Get-Location) $AppBin))
        $sp.Write([byte[]]@(($app.Length -band 0xFF), (($app.Length -shr 8) -band 0xFF)), 0, 2)
        $sp.Write($app, 0, $app.Length)
    } else {
        $sp.Write([byte[]]@([byte][char]'?'), 0, 1)                # unknown command: the board answers READY
    }
    Wait-For $sp "READY" 15 ([ref]$seen)

    Write-Host "=== KeyGen on the board ==="
    $seen = ""
    $sp.Write([byte[]]@([byte][char]'K'), 0, 1)
    $sp.Write($seed, 0, 32)
    Wait-For $sp "KEYGEN cycles \d+.*\r\n" 15 ([ref]$seen)
    $pkHex = [regex]::Match($seen, "PK ([0-9a-f]+)").Groups[1].Value
    if ($pkHex.Length -ne 2624) { throw "public key has $($pkHex.Length / 2) bytes" }
    $pk = [byte[]]::new(1312)
    for ($i = 0; $i -lt 1312; $i++) { $pk[$i] = [Convert]::ToByte($pkHex.Substring(2 * $i, 2), 16) }
    [System.IO.File]::WriteAllBytes((Join-Path (Get-Location) "$keys\pk.bin"), $pk)
    Write-Host ([regex]::Match($seen, "KEYGEN[^\r]*").Value)
    Write-Host "public key: $keys\pk.bin"

    Write-Host "=== signing $File ($($data.Length) bytes) on the board ==="
    $seen = ""
    $sp.Write([byte[]]@([byte][char]'S'), 0, 1)
    $sp.Write([BitConverter]::GetBytes([uint32]$data.Length), 0, 4)
    for ($o = 0; $o -lt $data.Length; $o += 4096) { $sp.Write($data, $o, [Math]::Min(4096, $data.Length - $o)) }
    Wait-For $sp "SIGN attempts.*\r\n" 120 ([ref]$seen)
    Write-Host ([regex]::Match($seen, "GOT[^\r]*").Value)
    $sigHex = [regex]::Match($seen, "SIG ([0-9a-f]+)").Groups[1].Value
    if ($sigHex.Length -ne 4840) { throw "signature has $($sigHex.Length / 2) bytes" }
    $sig = [byte[]]::new(2420)
    for ($i = 0; $i -lt 2420; $i++) { $sig[$i] = [Convert]::ToByte($sigHex.Substring(2 * $i, 2), 16) }
    $sigFile = (Resolve-Path $File).Path + ".sig"
    [System.IO.File]::WriteAllBytes($sigFile, $sig)
    Write-Host ([regex]::Match($seen, "SIGN attempts[^\r]*").Value)
    Write-Host "signature: $File.sig"
} finally {
    $sp.Close()
}
