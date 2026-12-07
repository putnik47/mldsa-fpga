# ML-KEM-768 on the Arty A7-35T against OpenSSL 3.5, both directions, with the same key on both sides.
# Run from board/:  powershell -File host\kem_demo.ps1 [-Rounds 3] [-Port COM4] [-NoProgram]
# Needs: build/board_top.bit (build_bitstream.tcl), fw/kem.bin (make -C fw kem.bin), OpenSSL 3.5 or later.
# Every round, with a fresh random 64-byte seed d || z:
#   1. OpenSSL makes the key pair from the seed (genpkey -pkeyopt hexseed), the board runs KeyGen on the
#      same seed: the encapsulation keys must be equal byte for byte;
#   2. OpenSSL encapsulates to the key, the board decapsulates: same shared secret;
#   3. one bit of that ciphertext flipped: the board and OpenSSL must both give the implicit-rejection key
#      J(z || c') (checked with OpenSSL's SHAKE256 too), which differs from the real shared secret;
#   4. the board encapsulates to OpenSSL's key with a random m, OpenSSL decapsulates: same shared secret.
# Files of the last round and the board log go to host\kem\.
param(
    [int]$Rounds     = 3,
    [string]$Port    = "COM4",
    [string]$BitFile = "build\board_top.bit",
    [string]$AppBin  = "fw\kem.bin",
    [string]$OpenSSL = "C:\Program Files\Git\clangarm64\bin\openssl.exe",
    [switch]$NoProgram
)
$ErrorActionPreference = "Stop"
$vivado = "C:\Xilinx\Vivado\2024.2\bin\vivado.bat"
$EK_LEN = 1184; $CT_LEN = 1088
$dir = Join-Path (Get-Location) "host\kem"
New-Item -ItemType Directory -Force $dir | Out-Null
$rng = [System.Security.Cryptography.RandomNumberGenerator]::Create()

function P([string]$name) { Join-Path $dir $name }
function RandomBytes([int]$n) { $b = New-Object byte[] $n; $rng.GetBytes($b); return ,$b }
function ToHex([byte[]]$b) { -join ($b | ForEach-Object { $_.ToString("x2") }) }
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
# send a command and its data, wait for the next READY, return everything the board printed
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
function Cycles([string]$text, [string]$name) { return [long]([regex]::Match($text, "$name cycles (\d+)").Groups[1].Value) }

Write-Host ("OpenSSL: " + (& $OpenSSL version))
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
$times = @{ KEYGEN = @(); ENCAPS = @(); DECAPS = @() }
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
        $sp.Write([byte[]]@([byte][char]'?'), 0, 1)              # unknown command: the board answers READY
    }
    Wait-For $sp "READY\r\n" 15 ([ref]$seen)
    $script:log += $seen
    Write-Host ([regex]::Match($seen, "ML-KEM[^\r]*").Value)

    for ($r = 1; $r -le $Rounds; $r++) {
        Write-Host "=== round $r ==="
        $seed = RandomBytes 64
        Ossl genpkey -algorithm ML-KEM-768 -pkeyopt ("hexseed:" + (ToHex $seed)) -out (P "dk.pem")
        Ossl pkey -in (P "dk.pem") -pubout -out (P "ek.pem")
        Ossl pkey -in (P "dk.pem") -pubout -outform DER -out (P "ek.der")
        $der = [System.IO.File]::ReadAllBytes((P "ek.der"))
        $ekOssl = [byte[]]$der[($der.Length - $EK_LEN)..($der.Length - 1)]

        # 1. KeyGen on the board from the same seed
        $out = Board $sp ([byte][char]'G') $seed
        $ekBoard = Field $out "EK"
        $ok1 = Same $ekBoard $ekOssl
        $times.KEYGEN += Cycles $out "KEYGEN"

        # 2. OpenSSL encapsulates, the board decapsulates
        Ossl pkeyutl -encap -pubin -inkey (P "ek.pem") -out (P "ct1.bin") -secret (P "ss1.bin")
        $ct1 = [System.IO.File]::ReadAllBytes((P "ct1.bin")); $ss1 = [System.IO.File]::ReadAllBytes((P "ss1.bin"))
        $out = Board $sp ([byte][char]'D') $ct1
        $ok2 = Same (Field $out "KEY") $ss1
        $times.DECAPS += Cycles $out "DECAPS"

        # 3. modified ciphertext: implicit rejection on both sides
        $ct3 = [byte[]]$ct1.Clone()
        $pos = Get-Random -Maximum $CT_LEN
        $ct3[$pos] = $ct3[$pos] -bxor (1 -shl (Get-Random -Maximum 8))
        [System.IO.File]::WriteAllBytes((P "ct3.bin"), $ct3)
        $out = Board $sp ([byte][char]'D') $ct3
        $k3 = Field $out "KEY"
        Ossl pkeyutl -decap -inkey (P "dk.pem") -in (P "ct3.bin") -secret (P "ss3.bin")
        $ss3 = [System.IO.File]::ReadAllBytes((P "ss3.bin"))
        [System.IO.File]::WriteAllBytes((P "zc3.bin"), [byte[]]($seed[32..63] + $ct3))
        $j = (& $OpenSSL dgst -shake256 -xoflen 32 (P "zc3.bin")) -replace '.*= *', ''
        $ok3 = (Same $k3 $ss3) -and ((ToHex $k3) -eq $j.Trim()) -and -not (Same $k3 $ss1)

        # 4. the board encapsulates to OpenSSL's key, OpenSSL decapsulates
        $m = RandomBytes 32
        $out = Board $sp ([byte][char]'E') ([byte[]]($ekOssl + $m))
        [System.IO.File]::WriteAllBytes((P "ct4.bin"), (Field $out "CT"))
        $k4 = Field $out "KEY"
        $times.ENCAPS += Cycles $out "ENCAPS"
        Ossl pkeyutl -decap -inkey (P "dk.pem") -in (P "ct4.bin") -secret (P "ss4.bin")
        $ok4 = Same $k4 ([System.IO.File]::ReadAllBytes((P "ss4.bin")))

        foreach ($c in @(@($ok1, "board KeyGen(seed) ek = OpenSSL ek from the same seed"),
                         @($ok2, "OpenSSL encap -> board decap: same shared secret"),
                         @($ok3, "one bit of byte $pos of c flipped: board key = OpenSSL key = J(z || c'), not the real secret"),
                         @($ok4, "board encap -> OpenSSL decap: same shared secret"))) {
            Write-Host (($(if ($c[0]) { "OK    " } else { "FAIL  " })) + $c[1])
            if (-not $c[0]) { $fails++ }
        }
    }
} finally {
    $sp.Close()
    Set-Content -Path (P "kem_log.txt") -Value $script:log -Encoding ascii
}
Write-Host "=== board timing, CPU at 100 MHz (average of $Rounds) ==="
foreach ($op in "KEYGEN", "ENCAPS", "DECAPS") {
    $avg = ($times[$op] | Measure-Object -Average).Average
    Write-Host ("{0,-7} {1,9:N0} cycles = {2:N2} ms" -f $op, $avg, ($avg / 100000))
}
Write-Host $(if ($fails) { "RESULT: FAIL ($fails checks)" } else { "RESULT: PASS ($(4 * $Rounds) checks)" })
Write-Host "board log: host\kem\kem_log.txt"
if ($fails) { exit 1 }
