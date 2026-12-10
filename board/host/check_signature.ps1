# Check a signature made by the board with the Python model and with OpenSSL 3.5 (PowerShell version of
# check_signature.sh, no bash needed). Run from board/:  powershell -File host\check_signature.ps1 -File <document> [-Level 44|65|87]
param([Parameter(Mandatory = $true)][string]$File, [ValidateSet(44, 65, 87)][int]$Level = 44)
$ErrorActionPreference = "Stop"
$here = Split-Path -Parent $MyInvocation.MyCommand.Path
$keys = Join-Path $here "keys"
$openssl = (Get-Command openssl -ErrorAction SilentlyContinue).Source
if (-not $openssl) { $openssl = "C:\Program Files\Git\clangarm64\bin\openssl.exe" }
if (-not (Test-Path $openssl)) { $openssl = "C:\Program Files\Git\mingw64\bin\openssl.exe" }

$sfx = $(if ($Level -eq 44) { "" } else { "_$Level" })
& python -I (Join-Path $here "check_signature.py") $File $keys $Level
if ($LASTEXITCODE -ne 0) { exit 1 }

$ver = (& $openssl version).Split(" ")[1]
Write-Host "--- OpenSSL $ver"
$sig = $(if ($Level -eq 44) { "$File.sig" } else { "$File.sig$Level" })
& $openssl pkeyutl -verify -pubin -inkey "$keys\pk$sfx.pem" -rawin -in $File -sigfile $sig | Out-Null
if ($LASTEXITCODE -eq 0) { Write-Host "OK    openssl verifies the board signature with the board public key" }
else { Write-Host "FAIL  openssl rejects the board signature"; exit 1 }

$seedHex = (Get-Content "$keys\seed.hex" -Raw).Trim()
& $openssl genpkey -algorithm "ML-DSA-$Level" -pkeyopt "hexseed:$seedHex" -out "$keys\sk_openssl.pem" 2>$null
& $openssl pkey -in "$keys\sk_openssl.pem" -pubout -outform DER -out "$keys\pk_openssl.der"
& $openssl pkey -pubin -in "$keys\pk$sfx.pem" -outform DER -out "$keys\pk_board.der"
$a = [IO.File]::ReadAllBytes((Resolve-Path "$keys\pk_board.der")); $b = [IO.File]::ReadAllBytes((Resolve-Path "$keys\pk_openssl.der"))
if ([Convert]::ToBase64String($a) -eq [Convert]::ToBase64String($b)) { Write-Host "OK    openssl key from the same seed has the same public key" }
else { Write-Host "FAIL  openssl public key differs"; exit 1 }

& $openssl pkeyutl -sign -inkey "$keys\sk_openssl.pem" -rawin -in $File -pkeyopt deterministic:1 -out "$keys\openssl.sig"
$a = [IO.File]::ReadAllBytes((Resolve-Path $sig)); $b = [IO.File]::ReadAllBytes((Resolve-Path "$keys\openssl.sig"))
if ([Convert]::ToBase64String($a) -eq [Convert]::ToBase64String($b)) { Write-Host "OK    openssl deterministic signature = board signature, byte for byte" }
else { Write-Host "FAIL  openssl signature differs"; exit 1 }
