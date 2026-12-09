# On-chip entropy source on the Arty A7-35T (trng/, soc/trng_io.h), with the ML-KEM application fw/kem.bin.
# Run from board/:  powershell -File host\trng_board.ps1 [-Bytes 125000] [-Port COM4] [-NoProgram]
#   1. 'R': Bytes of raw samples (8 samples per byte, 1 000 000 by default, the minimum of SP 800-90B
#      section 3.1.1) go to ..\trng\data\raw_board.bin for the entropy assessment (trng/assess.sh);
#   2. 'g' twice: KeyGen with a seed from the board's CTR_DRBG, seeded by the entropy source; the seed never leaves the chip. The two keys must
#      differ, and each must work with OpenSSL 3.5: OpenSSL encapsulates to the board key, the board
#      decapsulates to the same shared secret.
param(
    [int]$Bytes      = 125000,
    [string]$Port    = "COM4",
    [string]$BitFile = "build\board_top.bit",
    [string]$AppBin  = "fw\kem.bin",
    [string]$OpenSSL = "C:\Program Files\Git\clangarm64\bin\openssl.exe",
    [switch]$NoProgram
)
$ErrorActionPreference = "Stop"
$vivado = "C:\Xilinx\Vivado\2024.2\bin\vivado.bat"
$EK_LEN = 1184
$dir = Join-Path (Get-Location) "host\kem"
$dataDir = Join-Path (Get-Location) "..\trng\data"
New-Item -ItemType Directory -Force $dir, $dataDir | Out-Null
$latin1 = [System.Text.Encoding]::GetEncoding(28591)      # one char per byte, for the binary raw data

function P([string]$name) { Join-Path $dir $name }
function FromHex([string]$h) {
    $b = New-Object byte[] ($h.Length / 2)
    for ($i = 0; $i -lt $b.Length; $i++) { $b[$i] = [Convert]::ToByte($h.Substring(2 * $i, 2), 16) }
    return ,$b
}
function Same([byte[]]$a, [byte[]]$b) { return [System.Linq.Enumerable]::SequenceEqual($a, $b) }
function Ossl {
    & $OpenSSL @args | Out-Null
    if ($LASTEXITCODE -ne 0) { throw "openssl $($args -join ' ') failed" }
}
function Wait-For($sp, [string]$pattern, [int]$seconds, [ref]$seen) {
    $deadline = (Get-Date).AddSeconds($seconds)
    while ($seen.Value -notmatch $pattern -and (Get-Date) -lt $deadline) {
        $chunk = $sp.ReadExisting()
        if ($chunk) { $seen.Value += $chunk }
        Start-Sleep -Milliseconds 20
    }
    if ($seen.Value -notmatch $pattern) { throw "no '$pattern' from the board within $seconds s" }
}
$script:log = ""
function Board($sp, [byte]$cmd, [byte[]]$data) {
    $seen = ""
    $sp.Write([byte[]]@($cmd), 0, 1)
    if ($data) { $sp.Write($data, 0, $data.Length) }
    Wait-For $sp "READY\r\n" 30 ([ref]$seen)
    $script:log += $seen
    if ($seen -match "ERROR[^\r]*") { throw "board: $($Matches[0])" }
    return $seen
}
function Field([string]$text, [string]$name) { return ,(FromHex ([regex]::Match($text, "$name ([0-9a-f]+)").Groups[1].Value)) }

if (-not $NoProgram) {
    Write-Host "=== programming the FPGA ==="
    & $vivado -mode batch -source program_fpga.tcl -nolog -nojournal -tclargs $BitFile | Out-Null
    if ($LASTEXITCODE -ne 0) { throw "program_fpga.tcl failed" }
}
$sp = New-Object System.IO.Ports.SerialPort $Port, 115200, ([System.IO.Ports.Parity]::None), 8, ([System.IO.Ports.StopBits]::One)
$sp.ReadTimeout = 1000
$sp.WriteBufferSize = 65536
$sp.ReadBufferSize = 1048576
$sp.Encoding = $latin1
for ($try = 1; ; $try++) {
    try { $sp.Open(); break }
    catch { if ($try -ge 30) { throw }; Start-Sleep -Seconds 1 }
}
$fails = 0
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
        $sp.Write([byte[]]@([byte][char]'?'), 0, 1)
    }
    Wait-For $sp "READY\r\n" 15 ([ref]$seen)
    $script:log += $seen

    # 1. raw samples
    Write-Host "=== $Bytes raw bytes ($($Bytes * 8) samples) from the entropy source ==="
    $len = [byte[]]@(($Bytes -band 0xFF), (($Bytes -shr 8) -band 0xFF), (($Bytes -shr 16) -band 0xFF), (($Bytes -shr 24) -band 0xFF))
    $sp.Write([byte[]]@([byte][char]'R'), 0, 1)
    $sp.Write($len, 0, 4)
    $sb = New-Object System.Text.StringBuilder
    $deadline = (Get-Date).AddSeconds(30 + $Bytes / 8000)
    $hdr = $null
    while ((Get-Date) -lt $deadline) {
        $chunk = $sp.ReadExisting()
        if ($chunk) { [void]$sb.Append($chunk) }
        $s = $sb.ToString()
        if (-not $hdr) { $hdr = [regex]::Match($s, "RAW (\d+) STAT ([0-9a-f]+)\r\n"); if (-not $hdr.Success) { $hdr = $null } }
        if ($hdr -and $s.Length -ge $hdr.Index + $hdr.Length + $Bytes + 7 -and $s.EndsWith("READY`r`n")) { break }
        Start-Sleep -Milliseconds 50
    }
    if (-not $hdr) { throw "no RAW header from the board" }
    $s = $sb.ToString()
    $raw = $latin1.GetBytes($s.Substring($hdr.Index + $hdr.Length, $Bytes))
    $stat = [Convert]::ToInt32($hdr.Groups[2].Value, 16)
    [System.IO.File]::WriteAllBytes((Join-Path $dataDir "raw_board.bin"), $raw)
    $ones = 0; foreach ($b in $raw) { $x = $b; while ($x) { $ones += $x -band 1; $x = $x -shr 1 } }
    $okRaw = ($stat -band 6) -eq 0
    if (-not $okRaw) { $fails++ }
    Write-Host ("{0,-5} health tests during the collection (STAT 0x{1:x2}); ones {2:N4} of the samples; saved to trng\data\raw_board.bin" -f $(if ($okRaw) { "OK" } else { "FAIL" }), $stat, ($ones / (8.0 * $Bytes)))

    # 2. KeyGen from the DRBG seeded by the on-chip entropy source, checked with OpenSSL
    Ossl genpkey -algorithm ML-KEM-768 -out (P "tmp.pem")
    Ossl pkey -in (P "tmp.pem") -pubout -outform DER -out (P "tmp.der")
    $tmp = [System.IO.File]::ReadAllBytes((P "tmp.der"))
    $spkiHdr = [byte[]]$tmp[0..($tmp.Length - $EK_LEN - 1)]   # SubjectPublicKeyInfo prefix for ML-KEM-768
    $eks = @()
    for ($r = 1; $r -le 2; $r++) {
        $out = Board $sp ([byte][char]'g') $null
        $ek = Field $out "EK"
        $eks += ,$ek
        [System.IO.File]::WriteAllBytes((P "ekb.der"), [byte[]]($spkiHdr + $ek))
        Ossl pkey -pubin -inform DER -in (P "ekb.der") -out (P "ekb.pem")
        Ossl pkeyutl -encap -pubin -inkey (P "ekb.pem") -out (P "ctb.bin") -secret (P "ssb.bin")
        $out2 = Board $sp ([byte][char]'D') ([System.IO.File]::ReadAllBytes((P "ctb.bin")))
        $ok = Same (Field $out2 "KEY") ([System.IO.File]::ReadAllBytes((P "ssb.bin")))
        if (-not $ok) { $fails++ }
        $seedCyc = [regex]::Match($out, "SEED cycles (\d+)").Groups[1].Value
        Write-Host ("{0,-5} key {1} from the DRBG (seed {2} cycles): OpenSSL encap -> board decap, same secret" -f $(if ($ok) { "OK" } else { "FAIL" }), $r, $seedCyc)
    }
    $okDiff = -not (Same $eks[0] $eks[1])
    if (-not $okDiff) { $fails++ }
    Write-Host ("{0,-5} the two keys differ" -f $(if ($okDiff) { "OK" } else { "FAIL" }))
} finally {
    $sp.Close()
    [System.IO.File]::WriteAllText((P "trng_log.txt"), ($script:log -replace "EK [0-9a-f]+", "EK ..." -replace "KEY [0-9a-f]+", "KEY ..."))
}
if ($fails) { Write-Host "RESULT: FAIL ($fails)"; exit 1 }
Write-Host "RESULT: PASS"
