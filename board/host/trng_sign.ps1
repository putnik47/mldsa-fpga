# ML-DSA-44 with on-chip entropy on the Arty A7-35T (fw/app.bin, commands 'k' and 's').
# Run from board/:  powershell -File host\trng_sign.ps1 [-File host\demo\document.txt] [-Port COM4] [-NoProgram]
#   1. 'k': KeyGen with a seed from the entropy source, which never leaves the chip;
#   2. 's' twice on the same document: hedged signatures (rnd from the entropy source). OpenSSL 3.5 must
#      accept both with the board public key, and they must differ;
#   3. 'S': the deterministic signature with the same key, also accepted by OpenSSL;
#   4. one bit of the document changed: OpenSSL must reject the hedged signature.
# Since the seed stays on the board, OpenSSL cannot rebuild the key: the checks are verifications only.
param(
    [string]$File    = "host\demo\document.txt",
    [string]$Port    = "COM4",
    [string]$BitFile = "build\board_top.bit",
    [string]$AppBin  = "fw\app.bin",
    [string]$OpenSSL = "C:\Program Files\Git\clangarm64\bin\openssl.exe",
    [switch]$NoProgram
)
$ErrorActionPreference = "Stop"
$vivado = "C:\Xilinx\Vivado\2024.2\bin\vivado.bat"
$PK_LEN = 1312
$dir = Join-Path (Get-Location) "host\trng_sign"
New-Item -ItemType Directory -Force $dir | Out-Null
$data = [System.IO.File]::ReadAllBytes((Resolve-Path $File))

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
function Verifies([string]$doc, [string]$sig) {
    $eap = $ErrorActionPreference
    $ErrorActionPreference = "Continue"                  # a rejection prints to stderr; only the exit code counts
    & $OpenSSL pkeyutl -verify -pubin -inkey (P "pk.pem") -rawin -in $doc -sigfile $sig 2>$null | Out-Null
    $ok = $LASTEXITCODE -eq 0
    $ErrorActionPreference = $eap
    return $ok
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
function Board($sp, [byte]$cmd, [byte[]]$payload) {
    $seen = ""
    $sp.Write([byte[]]@($cmd), 0, 1)
    if ($payload) { for ($o = 0; $o -lt $payload.Length; $o += 4096) { $sp.Write($payload, $o, [Math]::Min(4096, $payload.Length - $o)) } }
    Wait-For $sp "READY\r\n" 120 ([ref]$seen)
    $script:log += $seen
    if ($seen -match "ERROR[^\r]*") { throw "board: $($Matches[0])" }
    return $seen
}
function Sign($sp, [char]$cmd, [string]$out) {
    $payload = [byte[]]([BitConverter]::GetBytes([uint32]$data.Length) + $data)
    $text = Board $sp ([byte]$cmd) $payload
    [System.IO.File]::WriteAllBytes((P $out), (FromHex ([regex]::Match($text, "SIG ([0-9a-f]+)").Groups[1].Value)))
    return [regex]::Match($text, "SIGN attempts[^\r]*").Value
}

if (-not $NoProgram) {
    Write-Host "=== programming the FPGA ==="
    & $vivado -mode batch -source program_fpga.tcl -nolog -nojournal -tclargs $BitFile | Out-Null
    if ($LASTEXITCODE -ne 0) { throw "program_fpga.tcl failed" }
}
$sp = New-Object System.IO.Ports.SerialPort $Port, 115200, ([System.IO.Ports.Parity]::None), 8, ([System.IO.Ports.StopBits]::One)
$sp.ReadTimeout = 1000
$sp.WriteBufferSize = 65536
for ($try = 1; ; $try++) {
    try { $sp.Open(); break }
    catch { if ($try -ge 30) { throw }; Start-Sleep -Seconds 1 }
}
$fails = 0
function Check([bool]$ok, [string]$what) {
    Write-Host ("{0,-5} {1}" -f $(if ($ok) { "OK" } else { "FAIL" }), $what)
    if (-not $ok) { $script:fails++ }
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
        $sp.Write([byte[]]@([byte][char]'?'), 0, 1)
    }
    Wait-For $sp "READY\r\n" 15 ([ref]$seen)

    # SubjectPublicKeyInfo prefix for ML-DSA-44, from a throwaway OpenSSL key
    Ossl genpkey -algorithm ML-DSA-44 -out (P "tmp.pem")
    Ossl pkey -in (P "tmp.pem") -pubout -outform DER -out (P "tmp.der")
    $tmp = [System.IO.File]::ReadAllBytes((P "tmp.der"))
    $spkiHdr = [byte[]]$tmp[0..($tmp.Length - $PK_LEN - 1)]

    Write-Host "=== KeyGen from on-chip entropy ==="
    $out = Board $sp ([byte][char]'k') $null
    Write-Host ([regex]::Match($out, "KEYGEN[^\r]*").Value)
    [System.IO.File]::WriteAllBytes((P "pk.der"), [byte[]]($spkiHdr + (FromHex ([regex]::Match($out, "PK ([0-9a-f]+)").Groups[1].Value))))
    Ossl pkey -pubin -inform DER -in (P "pk.der") -out (P "pk.pem")

    Write-Host "=== signing $File ($($data.Length) bytes) ==="
    Write-Host ("hedged 1:      " + (Sign $sp 's' "hedged1.sig"))
    Write-Host ("hedged 2:      " + (Sign $sp 's' "hedged2.sig"))
    Write-Host ("deterministic: " + (Sign $sp 'S' "det.sig"))
    $doc = (Resolve-Path $File).Path
    Check (Verifies $doc (P "hedged1.sig")) "openssl verifies hedged signature 1 with the board public key"
    Check (Verifies $doc (P "hedged2.sig")) "openssl verifies hedged signature 2"
    Check (-not (Same ([System.IO.File]::ReadAllBytes((P "hedged1.sig"))) ([System.IO.File]::ReadAllBytes((P "hedged2.sig"))))) "the two hedged signatures of the same document differ"
    Check (Verifies $doc (P "det.sig")) "openssl verifies the deterministic signature"
    $bad = [byte[]]$data.Clone(); $bad[0] = $bad[0] -bxor 1
    [System.IO.File]::WriteAllBytes((P "document_changed.txt"), $bad)
    Check (-not (Verifies (P "document_changed.txt") (P "hedged1.sig"))) "openssl rejects hedged signature 1 on the document with one bit changed"
} finally {
    $sp.Close()
    [System.IO.File]::WriteAllText((P "log.txt"), ($script:log -replace "PK [0-9a-f]+", "PK ..." -replace "SIG [0-9a-f]+", "SIG ..."))
}
if ($fails) { Write-Host "RESULT: FAIL ($fails)"; exit 1 }
Write-Host "RESULT: PASS"
