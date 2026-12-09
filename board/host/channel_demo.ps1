# Secure channel between the Arty A7-35T and the host: ML-KEM-768 to agree on a key, AES-256-GCM with it.
# Run from board/:  powershell -File host\channel_demo.ps1 [-Port COM4] [-NoProgram]
# Needs build/board_top.bit, fw/kem.bin, OpenSSL 3.5 and Python 3 (host side of AES-GCM: host/gcm_tool.py).
#   1. 'g': the board makes its ML-KEM key pair from its CTR_DRBG, seeded by the on-chip entropy source;
#   2. OpenSSL encapsulates to the board's key; the board decapsulates ('X'), and the shared secret becomes
#      the AES-256-GCM key on both sides, without ever crossing the UART;
#   3. the board encrypts messages for the host ('M', fresh IV from its DRBG), the host decrypts and checks
#      the tag; the host encrypts a message for the board ('m'), the board decrypts it;
#   4. a ciphertext with one bit flipped and a message with the wrong direction label must be rejected.
param(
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
New-Item -ItemType Directory -Force $dir | Out-Null
$gcm = Join-Path (Get-Location) "host\gcm_tool.py"
$rng = [System.Security.Cryptography.RandomNumberGenerator]::Create()

function P([string]$name) { Join-Path $dir $name }
function RandomBytes([int]$n) { $b = New-Object byte[] $n; $rng.GetBytes($b); return ,$b }
function ToHex([byte[]]$b) { -join ($b | ForEach-Object { $_.ToString("x2") }) }
function FromHex([string]$h) {
    $b = New-Object byte[] ($h.Length / 2)
    for ($i = 0; $i -lt $b.Length; $i++) { $b[$i] = [Convert]::ToByte($h.Substring(2 * $i, 2), 16) }
    return ,$b
}
function Ossl {
    & $OpenSSL @args | Out-Null
    if ($LASTEXITCODE -ne 0) { throw "openssl $($args -join ' ') failed" }
}
function Invoke-HostGcm {
    $eap = $ErrorActionPreference; $ErrorActionPreference = "Continue"
    $out = & python -I $gcm @args 2>$null
    $ErrorActionPreference = $eap
    return "$out".Trim()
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
# send a command, return what the board printed up to the next READY (errors are returned, not thrown)
function Board($sp, [byte]$cmd, [byte[]]$data) {
    $seen = ""
    $sp.Write([byte[]]@($cmd), 0, 1)
    if ($data) { for ($o = 0; $o -lt $data.Length; $o += 4096) { $sp.Write($data, $o, [Math]::Min(4096, $data.Length - $o)) } }
    Wait-For $sp "READY\r\n" 60 ([ref]$seen)
    $script:log += $seen
    return $seen
}
function Field([string]$text, [string]$name) { return [regex]::Match($text, "$name ([0-9a-f]*)\r").Groups[1].Value }
function U32([int]$n) { return [BitConverter]::GetBytes([uint32]$n) }
$fails = 0
function Check([bool]$ok, [string]$what) {
    Write-Host ("{0,-5} {1}" -f $(if ($ok) { "OK" } else { "FAIL" }), $what)
    if (-not $ok) { $script:fails++ }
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

    Write-Host "=== key agreement: ML-KEM-768 ==="
    $out = Board $sp ([byte][char]'g') $null
    if ($out -match "ERROR[^\r]*") { throw "board: $($Matches[0])" }
    Write-Host ([regex]::Match($out, "SEED cycles[^\r]*").Value)
    Ossl genpkey -algorithm ML-KEM-768 -out (P "tmp.pem")
    Ossl pkey -in (P "tmp.pem") -pubout -outform DER -out (P "tmp.der")
    $tmp = [System.IO.File]::ReadAllBytes((P "tmp.der"))
    $spki = [byte[]]$tmp[0..($tmp.Length - $EK_LEN - 1)]
    [System.IO.File]::WriteAllBytes((P "ekc.der"), [byte[]]($spki + (FromHex (Field $out "EK"))))
    Ossl pkey -pubin -inform DER -in (P "ekc.der") -out (P "ekc.pem")
    Ossl pkeyutl -encap -pubin -inkey (P "ekc.pem") -out (P "ctc.bin") -secret (P "ssc.bin")
    $key = ToHex ([System.IO.File]::ReadAllBytes((P "ssc.bin")))
    $out = Board $sp ([byte][char]'X') ([System.IO.File]::ReadAllBytes((P "ctc.bin")))
    Check ($out -match "CHANNEL") "OpenSSL encapsulated to the board key, the board decapsulated: channel key set on both sides"

    Write-Host "=== board to host ==="
    $text = "Hello from the Arty A7-35T: ML-KEM-768 for the key, AES-256-GCM for the data."
    $m = [System.Text.Encoding]::ASCII.GetBytes($text)
    $o1 = Board $sp ([byte][char]'M') ([byte[]]((U32 $m.Length) + $m))
    $o2 = Board $sp ([byte][char]'M') ([byte[]]((U32 $m.Length) + $m))
    $pt = Invoke-HostGcm dec $key (Field $o1 "IV") "board to host" (Field $o1 "CT") (Field $o1 "TAG")
    Check ($pt -eq (ToHex $m)) ("host decrypts the board message: `"" + [System.Text.Encoding]::ASCII.GetString((FromHex $pt)) + "`"")
    $pt2 = Invoke-HostGcm dec $key (Field $o2 "IV") "board to host" (Field $o2 "CT") (Field $o2 "TAG")
    Check (($pt2 -eq (ToHex $m)) -and (Field $o1 "IV") -ne (Field $o2 "IV") -and (Field $o1 "CT") -ne (Field $o2 "CT")) "the same message again: new IV from the DRBG, different ciphertext, decrypts too"
    $wrong = Invoke-HostGcm dec $key (Field $o1 "IV") "host to board" (Field $o1 "CT") (Field $o1 "TAG")
    Check ($wrong -eq "FAIL") "the board message with the other direction label (AAD) is rejected by the host"
    $big = RandomBytes 4000
    $o3 = Board $sp ([byte][char]'M') ([byte[]]((U32 $big.Length) + $big))
    $pt3 = Invoke-HostGcm dec $key (Field $o3 "IV") "board to host" (Field $o3 "CT") (Field $o3 "TAG")
    Check ($pt3 -eq (ToHex $big)) ("4000 random bytes, board encryption " + [regex]::Match($o3, "GCM cycles (\d+)").Groups[1].Value + " cycles, host decrypts")

    Write-Host "=== host to board ==="
    $m2 = [System.Text.Encoding]::ASCII.GetBytes("Reply from the host, encrypted with the same ML-KEM shared secret.")
    $iv = RandomBytes 12
    $ct, $tg = (Invoke-HostGcm enc $key (ToHex $iv) "host to board" (ToHex $m2)).Split(" ")
    $o4 = Board $sp ([byte][char]'m') ([byte[]]($iv + (U32 $m2.Length) + (FromHex $ct) + (FromHex $tg)))
    Check ((Field $o4 "PT") -eq (ToHex $m2)) ("the board decrypts the host message: `"" + [System.Text.Encoding]::ASCII.GetString((FromHex (Field $o4 "PT"))) + "`"")
    $bad = FromHex $ct; $bad[5] = $bad[5] -bxor 0x10
    $o5 = Board $sp ([byte][char]'m') ([byte[]]($iv + (U32 $m2.Length) + $bad + (FromHex $tg)))
    Check (($o5 -match "ERROR: tag mismatch") -and ($o5 -notmatch "PT ")) "one bit of the ciphertext flipped: the board rejects it and releases no plaintext"
} finally {
    $sp.Close()
    [System.IO.File]::WriteAllText((P "channel_log.txt"), ($script:log -replace "EK [0-9a-f]+", "EK ..."))
}
if ($fails) { Write-Host "RESULT: FAIL ($fails)"; exit 1 }
Write-Host "RESULT: PASS"
