# Secure boot on the Arty A7-35T: the boot ROM (fw/boot.c) must refuse every image that is not signed with both
# of its keys (ML-DSA-87 and SLH-DSA-SHAKE-256s) or is older than its minimum version, and start the one that is.
# Run from board/:  powershell -File host\secure_boot_demo.ps1 [-Port COM4] [-Short]
# -Short: the summary at the end in short lines (for a photo of the screen); the log is the same.
# Needs build/board_top.bit, fw/app.bin, OpenSSL 3.5, the boot keys (host/boot_keygen.py). Images, in order:
#   1. one bit of the application flipped after signing          -> REJECTED: ML-DSA-87 signature
#   2. version in the header changed from 1 to 5 after signing   -> REJECTED: ML-DSA-87 signature (the header is signed too)
#   3. ML-DSA-87 signature with another key, SLH-DSA correct     -> REJECTED: ML-DSA-87 signature
#   4. ML-DSA-87 correct, SLH-DSA signature with another key     -> REJECTED: SLH-DSA signature (both are needed)
#   5. correctly signed, but version 0                           -> REJECTED: version (rollback)
#   6. wrong magic in the header                                 -> REJECTED: bad header
#   7. correctly signed, version 1                               -> VERIFIED, the application runs
# Then the application tries to overwrite the ROM ('W'): the ROM must stay the same. Log: host/secure_boot_log.txt
param(
    [string]$Port    = "COM4",
    [string]$BitFile = "build\board_top.bit",
    [string]$AppBin  = "fw\app.bin",
    [string]$Log     = "host\secure_boot_log.txt",
    [switch]$Short
)
$ErrorActionPreference = "Stop"
. "$PSScriptRoot\boot_image.ps1"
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
function Sign([string]$out, [string[]]$opts) {
    $r = & python -I (Join-Path $PSScriptRoot "sign_image.py") $AppBin $out @opts 2>&1
    if ($LASTEXITCODE -ne 0) { throw "sign_image.py failed: $r" }
    Write-Host $r
    return , [IO.File]::ReadAllBytes((Resolve-Path $out))
}

# the images
$good = Get-BootImage $AppBin
$flip = $good.Clone(); $flip[16 + 1000] = $flip[16 + 1000] -bxor 0x04
$hdr  = $good.Clone(); $hdr[4] = 5
$otherKey = "host\boot_keys\other_sk.pem"
$otherSlh = "host\boot_keys\other_slh_sk.pem"
foreach ($k in @(@($otherKey, "ML-DSA-87"), @($otherSlh, "SLH-DSA-SHAKE-256s"))) {
    if (-not (Test-Path $k[0])) {
        & "C:\Program Files\Git\clangarm64\bin\openssl.exe" genpkey -algorithm $k[1] -out $k[0]
        if ($LASTEXITCODE -ne 0) { throw "openssl genpkey failed" }
    }
}
$other    = Sign "fw\app_other_key.img" @("--key", $otherKey, "--any-key")
$otherSlh = Sign "fw\app_other_slh_key.img" @("--slh-key", $otherSlh, "--any-key")
$old   = Sign "fw\app_v0.img" @("--version", "0")
$magic = $good.Clone(); $magic[0] = 0x58
$cases = @(
    @("one bit of the application flipped after signing", $flip,  "REJECTED: ML-DSA-87 signature"),
    @("version in the header changed from 1 to 5",        $hdr,   "REJECTED: ML-DSA-87 signature"),
    @("ML-DSA-87 signature with another key",             $other, "REJECTED: ML-DSA-87 signature"),
    @("SLH-DSA signature with another key",               $otherSlh, "REJECTED: SLH-DSA-SHAKE-256s signature"),
    @("correctly signed, version 0 (rollback)",           $old,   "REJECTED: version"),
    @("wrong magic in the header",                        $magic, "REJECTED: bad header"),
    @("correctly signed, version 1",                      $good,  "VERIFIED")
)

Write-Host "=== programming the FPGA ==="
& $vivado -mode batch -source program_fpga.tcl -nolog -nojournal -tclargs $BitFile | Out-Null
if ($LASTEXITCODE -ne 0) { throw "program_fpga.tcl failed" }
$sp = New-Object System.IO.Ports.SerialPort $Port, 115200, ([System.IO.Ports.Parity]::None), 8, ([System.IO.Ports.StopBits]::One)
$sp.ReadTimeout = 1000
$sp.WriteBufferSize = 65536
$sp.Open()
$results = @()
$brief = @()
$labels = @("flipped bit", "header changed 1 -> 5", "other ML-DSA-87 key", "other SLH-DSA key",
            "rollback to version 0", "bad magic", "correctly signed")
$all = ""
try {
    # the ROM printed its first BOOT while the port was still closed; it waits for an image without a time limit
    Start-Sleep -Milliseconds 500
    $seen = "BOOT`r`n"
    foreach ($c in $cases) {
        Write-Host "`n=== image: $($c[0]) ==="
        $all += $seen; $seen = ""
        $sp.Write($c[1], 0, $c[1].Length)
        Wait-For $sp "(READY|REJECTED: [^\r]*)\r\n" 30 ([ref]$seen)
        $ok = $seen -match [regex]::Escape($c[2])
        $results += ("{0}  {1}: {2}" -f $(if ($ok) { "OK  " } else { "FAIL" }), $c[0], ([regex]::Match($seen, "(VERIFIED[^\r]*|REJECTED: [^\r]*)").Value))
        $v = [regex]::Match($seen, "VERIFIED ML-DSA-87 \((\d+) cycles\) and SLH-DSA-SHAKE-256s \((\d+) cycles\)")
        $what = if ($v.Success) { "VERIFIED  ML-DSA-87 {0:N1} ms + SLH-DSA {1:N0} ms" -f ($v.Groups[1].Value / 1e5), ($v.Groups[2].Value / 1e5) }
                else { [regex]::Match($seen, "REJECTED: [^\r]*").Value -replace "SLH-DSA-SHAKE-256s", "SLH-DSA" -replace " signature$", "" -replace "below the minimum \(rollback\)", "too old" }
        $brief += ("{0}  {1,-22} {2}" -f $(if ($ok) { "OK  " } else { "FAIL" }), $labels[$brief.Count], $what)
        if ($c[2] -ne "VERIFIED") { Wait-For $sp "BOOT\r\n" 10 ([ref]$seen) }
    }
    $banner = [regex]::Match($all + $seen, "[^\n]* on Arty A7-35T[^\r]*").Value     # the started application, with the die temperature
    Write-Host "`n=== the application writes into the ROM ==="
    $all += $seen; $seen = ""
    $sp.Write([byte[]]@([byte][char]'W'), 0, 1)
    Wait-For $sp "ROM write test[^\r]*\r\n" 10 ([ref]$seen)
    $ok = $seen -match "ROM unchanged"
    $brief += ("{0}  {1,-22} {2}" -f $(if ($ok) { "OK  " } else { "FAIL" }), "app writes into ROM", $(if ($ok) { "ROM unchanged" } else { "ROM CHANGED" }))
    $results += ("{0}  application writes 97 words into the ROM: {1}" -f $(if ($ok) { "OK  " } else { "FAIL" }), ([regex]::Match($seen, "SHAKE256[^\r]*").Value))
    Wait-For $sp "READY" 5 ([ref]$seen)
    $all += $seen
} finally {
    $sp.Close()
}
$pass = -not ($results -match "^FAIL")
$results += "RESULT: $(if ($pass) { 'PASS' } else { 'FAIL' }) ($($results.Count) checks)"
Write-Host ""
$shown = $results
if ($Short) {
    Clear-Host
    $shown = $brief + $results[-1]
    $banner = $banner -replace " on Arty A7-35T, VexRiscv \+ SHAKE / NTT / sampler accelerators,", " app on Arty A7-35T,"
}
if ($banner) { Write-Host "started: $banner" -ForegroundColor Cyan }
$shown | ForEach-Object { Write-Host $_ -ForegroundColor $(if ($_ -match "FAIL") { "Red" } else { "Green" }) }
Set-Content -Path $Log -Value ($all.Substring($all.IndexOf("BOOT")) + "`r`n" + ($results -join "`r`n")) -Encoding ascii
if (-not $pass) { exit 1 }
