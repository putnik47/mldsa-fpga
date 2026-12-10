# Host side of the secure boot ROM (fw/boot.c), dot-sourced by the board scripts:
#   . "$PSScriptRoot\boot_image.ps1";  $img = Get-BootImage "fw\app.bin";  $sp.Write($img, 0, $img.Length)
# Get-BootImage signs the application with host/sign_image.py (OpenSSL 3.5, ML-DSA-87, the key of
# host/boot_keygen.py) and returns the whole image: header, application, signature. Send it after "BOOT".
function Get-BootImage([string]$AppBin, [int]$Version = 1) {
    $img = [IO.Path]::ChangeExtension($AppBin, ".img")
    $out = & python -I (Join-Path $PSScriptRoot "sign_image.py") $AppBin $img --version $Version 2>&1
    if ($LASTEXITCODE -ne 0) { throw "sign_image.py failed: $out" }
    Write-Host $out
    return , [IO.File]::ReadAllBytes((Resolve-Path $img))
}
